import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FlashCore
import FlashProviders

enum FlashMode: Equatable {
  case insert
  case normal
}

struct NormalModeTransition: Equatable {
  var pendingInput: PendingInput
  var pending: String
  var action: MappingCommand?
  var repeatCount: Int
  var repeatAnchor: String?

  var command: URLCommand? { action?.command }

  init(
    pending: String,
    pendingInput: PendingInput = .empty,
    action: MappingCommand?,
    repeatCount: Int,
    repeatAnchor: String?
  ) {
    self.pending = pending
    self.pendingInput = pendingInput
    self.action = action
    self.repeatCount = repeatCount
    self.repeatAnchor = repeatAnchor
  }

  static func == (lhs: NormalModeTransition, rhs: NormalModeTransition) -> Bool {
    lhs.pending == rhs.pending
      && lhs.action == rhs.action
      && lhs.repeatCount == rhs.repeatCount
      && lhs.repeatAnchor == rhs.repeatAnchor
  }

  static func action(
    _ action: MappingCommand,
    repeatCount: Int = 1,
    repeatAnchor: String? = nil
  ) -> NormalModeTransition {
    NormalModeTransition(
      pending: "",
      pendingInput: .empty,
      action: action,
      repeatCount: RepeatCount.clamp(repeatCount),
      repeatAnchor: repeatAnchor)
  }

  static func pending(_ pending: String) -> NormalModeTransition {
    NormalModeTransition(
      pending: pending, pendingInput: .empty, action: nil, repeatCount: 1, repeatAnchor: nil)
  }

  static func pending(_ input: PendingInput, in trie: KeyTrie) -> NormalModeTransition {
    NormalModeTransition(
      pending: input.encoded(in: trie),
      pendingInput: input,
      action: nil,
      repeatCount: 1,
      repeatAnchor: nil)
  }

  static let consume = NormalModeTransition(
    pending: "", pendingInput: .empty, action: nil, repeatCount: 1, repeatAnchor: nil)
}

struct PendingNormalModeCommand: Equatable {
  var action: MappingCommand
  var repeatCount: Int
  var repeatAnchor: String?
}

/// A NORMAL count prefix (`3]t`): at least one, at most `max`, everywhere a
/// count is typed, carried or applied.
enum RepeatCount {
  static let max = 999

  static func clamp(_ count: Int) -> Int {
    Swift.min(Swift.max(count, 1), max)
  }
}

enum NormalModeInterpreter {
  private static let maxRepeatCount = RepeatCount.max
  static let sequenceTimeoutMs = 1000
  private static let emptyTrie = KeyTrie()

  /// Distinguishes a mapped digit or quote prefix from a count or register.
  static let mappingPrefixMark: Character = "\u{15}"
  /// Leads a count typed before a `"` register prefix; never typed.
  static let leadingCountMark: Character = "\u{14}"
  /// Leads a pending `q` or `@` waiting for its register name; never typed.
  static let macroPendingMark: Character = "\u{11}"
  /// Leads a pending `m`, `'` or `` ` `` waiting for its mark; never typed.
  static let markPendingMark: Character = "\u{12}"
  /// Leads a character search (`t`, `T`, a `cursor next_char` mapping)
  /// waiting for its character; never typed. Then the search's letter (`f`
  /// `F` `t` `T`) and the count.
  static let characterPendingMark: Character = "\u{13}"
  /// Leads a pending `r` (`input replace_char` / `selection replace`) waiting
  /// for its replacement character; never typed.
  static let replacePendingMark: Character = "\u{16}"
  /// Leads a pending Vim operator (`d`, `c`, `y`, `>`, `<`, `gu`, `gU`, `g~`)
  /// waiting for a motion, doubled line key, or text object; never typed.
  static let operatorPendingMark: Character = "\u{17}"

  /// The pending state a mapping that waits for a character leaves, or nil
  /// for any other action.
  static func characterPendingInput(for action: MappingCommand, count: Int) -> PendingInput? {
    guard case .flashCommand(let command) = action else { return nil }
    switch command {
    case .cursor(let cursor):
      return cursor.awaitsCharacter.map { .awaitingCharacter(kind: $0, count: count) }
    case .textEdit(.replaceChar(nil), _):
      return .awaitingReplace(inVisual: false, count: count)
    case .selectionReplace(nil):
      return .awaitingReplace(inVisual: true, count: count)
    default:
      return nil
    }
  }

  /// The pending state a bare operator (`d`, `c`, `y`, `>`, `<`, `gu`, `gU`, `g~`)
  /// leaves when mapped without a `--target`.
  static func operatorPendingInput(
    for action: MappingCommand, register: Character?, count: Int?
  ) -> PendingInput? {
    guard case .flashCommand(.textOperator(let request)) = action, request.awaitsTarget else {
      return nil
    }
    let reg = request.op.takesRegister ? (register ?? request.register?.first) : nil
    return .awaitingOperator(op: request.op, register: reg, count: count, stage: .base)
  }

  /// Legacy string projection of `characterPendingInput(for:count:)`.
  static func characterPending(for action: MappingCommand, count: Int) -> String? {
    characterPendingInput(for: action, count: count)?.encoded(in: emptyTrie)
  }

  /// Whether `character` can be searched for: a printing character or a tab,
  /// never Escape, Return or another control key, which cancel the search.
  static func isSearchableCharacter(_ character: Character) -> Bool {
    guard let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1
    else { return true }
    return scalar == "\t" || !(scalar.value < 0x20 || scalar.value == 0x7F)
  }

  /// vim's mark keys while no mapping takes them: `m{x}` saves the focused
  /// window location as mark `x`, `'{x}` and `` `{x} `` bring it back through
  /// the `marks` plugin (`mark set` / `mark jump`), or `''` / ``` `` ``` runs
  /// `movement back` (`ctrl+o`). A mapping always wins: `mf`, `mF` and `ms`
  /// stay the mouse moves, and a `'a` the config binds runs instead of jumping
  /// to mark `a`. Nil for a name that is no mark.
  static func markAction(operation: String, name: Character?) -> MappingCommand? {
    if operation == "'" || operation == "`", name == "'" || name == "`" {
      return .flashCommand(.movementBack)
    }
    guard let name, let text = String(name).utf8.first, String(name).utf8.count == 1 else {
      return nil
    }
    let slot: Character
    switch text {
    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
      slot = Character(UnicodeScalar(text))
    case UInt8(ascii: "A")...UInt8(ascii: "Z"):
      slot = Character(UnicodeScalar(text + 32))
    default:
      return nil
    }
    let subcommand: String
    switch operation {
    case "m": subcommand = "set"
    case "'", "`": subcommand = "jump"
    default: return nil
    }
    return .flashCommand(
      .pluginCommand(command: "mark", subcommand: subcommand, args: ["--letter=\(slot)"]))
  }

  /// What typing `keys` in NORMAL runs, read by `interpret` one character at
  /// a time as the keyboard delivers them, so counts, registers, marks,
  /// macros and `{N}gt` mean what they mean typed (`:normal`). Nil for keys
  /// that are not all plain characters (a chord or a named key reads as a
  /// mapping key instead), that run nothing, or that go on after a command
  /// ran. A sequence still pending at the end runs what its timeout would.
  static func typedKeysAction(
    _ keys: String, mappings: CompiledMappings, recordingMacro: Bool
  ) -> (action: MappingCommand, count: Int)? {
    guard let canonical = canonicalizeMappingKey(keys) else { return nil }
    let atoms = keyAtoms(from: canonical)
    guard !atoms.isEmpty, atoms.allSatisfy({ $0.count == 1 }) else { return nil }
    var pending = PendingInput.empty
    for (index, atom) in atoms.enumerated() {
      let transition = interpret(
        pending: pending, keyCode: syntheticKeyCode,
        modifierFlags: atom.first?.isUppercase == true ? [.shift] : [], characters: atom,
        charactersIgnoringModifiers: atom.lowercased(), mappings: mappings,
        recordingMacro: recordingMacro)
      if let action = transition.action {
        return index == atoms.count - 1 ? (action, transition.repeatCount) : nil
      }
      pending = transition.pendingInput
    }
    guard let command = pendingCommand(pending: pending, mappings: mappings) else { return nil }
    return (command.action, command.repeatCount)
  }

  /// No physical key: a typed character in `typedKeysAction` is read by its
  /// character alone, never as a named key.
  private static let syntheticKeyCode: UInt16 = 0xFFFF

  /// vim's `{count}gt` goes to tab `count` (`countPicking`).
  private static let gtSequence = canonicalizeMappingKey("gt")!

  /// A count that names what a command picks rather than how often it runs:
  /// `{count}gt` is tab `count` (on `gt` itself; `K` repeats), a count
  /// before a `mouse screens` that labels is display `count`, and one before
  /// `.` is the count the repeat runs with (`1.` too).
  static func countPicking(_ action: MappingCommand, count: Int, sequence: String)
    -> MappingCommand?
  {
    if sequence == gtSequence, case .flashCommand(.tabNext) = action {
      return .flashCommand(.tabSelect(index: count))
    }
    // vim's `{count}G` and `{count}gg` go to line `count`, `{count}%` to the
    // line `count` percent of the way through.
    if case .flashCommand(.cursor(.motion(let motion))) = action {
      switch motion {
      case .firstLine, .lastLine: return .flashCommand(.cursor(.line(index: count)))
      case .matchingBracket: return .flashCommand(.cursor(.percent(count)))
      default: break
      }
    }
    if case .flashCommand(.mouseScreens(var request)) = action, request.pick == .labels {
      request.pick = .index(count)
      return .flashCommand(.mouseScreens(request))
    }
    if case .flashCommand(.macro(.repeatLast(count: nil))) = action {
      return .flashCommand(.macro(.repeatLast(count: count)))
    }
    return nil
  }

  /// Legacy string-pending entrypoint, delegating to the typed `PendingInput`
  /// + `KeyTrie` interpreter.
  static func interpret(
    pending: String,
    repeatAnchor: String? = nil,
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    characters: String?,
    charactersIgnoringModifiers: String?,
    mappings: CompiledMappings,
    recordingMacro: Bool = false
  ) -> NormalModeTransition {
    interpret(
      pending: PendingInput.decode(pending, in: mappings.trie),
      repeatAnchor: repeatAnchor,
      keyCode: keyCode,
      modifierFlags: modifierFlags,
      characters: characters,
      charactersIgnoringModifiers: charactersIgnoringModifiers,
      mappings: mappings,
      recordingMacro: recordingMacro)
  }

  /// Hot-path interpreter operating directly on `PendingInput` + `KeyTrie`
  /// with stack-allocated `EventKeyAtoms` (zero sentinel-string encode/decode,
  /// zero prefix splitting, zero dictionary hashing).
  static func interpret(
    pending: PendingInput,
    repeatAnchor: String? = nil,
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    characters: String?,
    charactersIgnoringModifiers: String?,
    mappings: CompiledMappings,
    recordingMacro: Bool = false
  ) -> NormalModeTransition {
    let independent = modifierFlags.intersection(.modifierKeys)
    let ignoredChar = firstCharacter(charactersIgnoringModifiers)?.lowercased().first
    let actualChar = firstCharacter(characters)
    let escape = isEscape(
      keyCode: keyCode, modifierFlags: independent, characters: characters,
      charactersIgnoringModifiers: charactersIgnoringModifiers)
    let trie = mappings.trie
    let atoms = EventKeyAtoms.fromEvent(
      keyCode: keyCode,
      independent: independent,
      ignoredChar: ignoredChar,
      actualChar: actualChar,
      includeEscapeAtom: escape,
      trie: trie)
    // A plain character names a register, a mark or a macro; a chord, a
    // named key or Escape never does.
    let plainName: Character? =
      independent.subtracting(.shift).isEmpty && !escape ? actualChar : nil

    // A repeatable mapping keeps only its completed key sequence as an anchor.
    // Escape cancels the anchor without running `<esc>`'s root mapping; pressing
    // the same final atom dispatches it again; any other key drops the anchor
    // and is interpreted normally from scratch.
    if pending.isEmpty,
      let repeatAnchor,
      let anchorNode = trie.node(forEncodedSequence: repeatAnchor),
      let mapping = anchorNode.mapping,
      mapping.repeatsOnFinalKey
    {
      if escape { return .consume }
      if atoms.contains(anchorNode.lastAtom) {
        return .action(mapping.action, repeatAnchor: repeatAnchor)
      }
    }

    switch pending {
    case .awaitingMacro(let operation, let count):
      guard let name = plainName else { return .consume }
      if operation == "q" {
        guard let register = MacroCommand.recordingRegister(String(name)) else {
          return .consume
        }
        return .action(.flashCommand(.macro(.record(register: register))))
      }
      if name == "@" {
        return .action(.flashCommand(.macro(.play(register: nil))), repeatCount: count ?? 1)
      }
      guard let register = MacroCommand.playRegister(String(name)) else { return .consume }
      return .action(.flashCommand(.macro(.play(register: register))), repeatCount: count ?? 1)

    case .awaitingCharacter(let kind, let count):
      guard let character = actualChar, independent.subtracting([.shift, .option]).isEmpty,
        isSearchableCharacter(character)
      else { return .consume }
      return .action(
        .flashCommand(.cursor(.findCharacter(kind, character))), repeatCount: count)

    case .awaitingReplace(let inVisual, let count):
      guard !escape, let character = actualChar,
        independent.subtracting([.shift, .option]).isEmpty,
        isSearchableCharacter(character)
      else { return .consume }
      let cmd: URLCommand =
        inVisual ? .selectionReplace(character) : .textEdit(.replaceChar(character), register: nil)
      return .action(.flashCommand(cmd), repeatCount: count)

    case .awaitingOperator(let op, let register, let count, let motionCount, let stage):
      let allowsPlain = independent.subtracting(.shift).isEmpty
      let allowsOption = independent.subtracting([.shift, .option]).isEmpty
      let keyIsReturn = actualChar == "\r" || actualChar == "\n"
      switch OperatorPendingInterpreter.step(
        op: op, register: register, count: count, motionCount: motionCount, stage: stage,
        actualChar: actualChar, keyIsReturn: keyIsReturn, escape: escape,
        allowsPlain: allowsPlain, allowsOption: allowsOption)
      {
      case .cancel:
        return .consume
      case .pending(let next):
        return .pending(next, in: trie)
      case .resolve(let request, let combined):
        return .action(.flashCommand(.textOperator(request)), repeatCount: combined)
      }

    case .awaitingMark(let operation):
      return markAction(operation: String(operation), name: plainName).map { .action($0) }
        ?? .consume

    case .awaitingRegister(let leadingCount):
      guard let name = plainName, isRegisterNameChar(name) else { return .consume }
      return .pending(
        .sequence(leadingCount: leadingCount, register: name, count: nil, node: KeyTrie.rootID),
        in: trie)

    case .empty, .sequence:
      break
    }

    let leadingCount: Int?
    let register: Character?
    let count: Int?
    let currentNode: TrieNodeID
    let unmatchedPrefix: String?
    if case .sequence(let lc, let reg, let c, let node, let unmatched) = pending {
      leadingCount = lc
      register = reg
      count = c
      currentNode = node
      unmatchedPrefix = unmatched
    } else {
      leadingCount = nil
      register = nil
      count = nil
      currentNode = KeyTrie.rootID
      unmatchedPrefix = nil
    }

    let isAtRoot = currentNode == KeyTrie.rootID && unmatchedPrefix == nil
    let typedCount: Int? =
      leadingCount != nil || count != nil
      ? RepeatCount.clamp((leadingCount ?? 1) * (count ?? 1)) : nil
    let repeatCount = typedCount ?? 1

    // `m`, `'` and `` ` `` are vim's mark keys while no mapping takes them or
    // starts with them; a key that only starts mappings (the default `m`) is
    // read as a mark below, once the next key extends no mapping.
    if mappings.readsVimKeys, isAtRoot, register == nil,
      let key = plainName, key == "m" || key == "'" || key == "`",
      let ascii = key.asciiValue,
      trie.step(from: KeyTrie.rootID, atom: KeyAtom(ascii: ascii)) == KeyTrie.invalidID
    {
      return .pending(.awaitingMark(operation: key), in: trie)
    }

    // `q` and `@` are vim's macro keys while no mapping takes them.
    if isAtRoot, register == nil, let key = plainName,
      key == "q" || key == "@",
      let ascii = key.asciiValue,
      trie.step(from: KeyTrie.rootID, atom: KeyAtom(ascii: ascii)) == KeyTrie.invalidID
    {
      if key == "q", recordingMacro, mappings.stopsRecording {
        return .action(.flashCommand(.macro(.stop)))
      }
      if mappings.readsVimKeys {
        return .pending(
          .awaitingMacro(operation: key, count: key == "@" ? typedCount : nil), in: trie)
      }
    }

    if isAtRoot, independent.subtracting([.shift, .capsLock]).isEmpty,
      let digit = digitValue(actualChar)
    {
      // A digit bound to a command is that command. Otherwise it is a repeat
      // count, and a bare `0` is swallowed.
      // vim's `0` is a motion only at the start of a count: `10j` is ten.
      var digitIsCommand = false
      if !(digit == 0 && count != nil) {
        for idx in 0..<atoms.count {
          if trie.step(from: KeyTrie.rootID, atom: atoms[idx]) != KeyTrie.invalidID {
            digitIsCommand = true
            break
          }
        }
      }
      if !digitIsCommand {
        if count == nil, digit == 0 {
          return .consume
        }
        let next = min(((count ?? 0) * 10) + digit, maxRepeatCount)
        return .pending(
          .sequence(
            leadingCount: leadingCount, register: register, count: next, node: KeyTrie.rootID),
          in: trie)
      }
    }

    // `"` starts a register prefix (Vim's `"<reg>`), but only when it's at the
    // head of a fresh command and the user hasn't bound `"` to something else.
    if isAtRoot, register == nil, actualChar == "\"",
      trie.step(from: KeyTrie.rootID, atom: KeyAtom(ascii: UInt8(ascii: "\""))) == KeyTrie.invalidID
    {
      return .pending(.awaitingRegister(leadingCount: count), in: trie)
    }

    guard !atoms.isEmpty else {
      return .consume
    }

    // Escape abandons a half-typed sequence, a count or a register, as in
    // Vim, and runs nothing. A sequence that maps Escape itself still reads it.
    let halfTyped = !isAtRoot || typedCount != nil || register != nil
    if halfTyped, escape {
      let continues =
        !isAtRoot && currentNode != KeyTrie.invalidID
        && trie.step(from: currentNode, atom: .escape) != KeyTrie.invalidID
      if !continues { return .consume }
    }

    if currentNode != KeyTrie.invalidID {
      for idx in 0..<atoms.count {
        let nextID = trie.step(from: currentNode, atom: atoms[idx])
        guard nextID != KeyTrie.invalidID else { continue }
        let nextNode = trie.nodes[Int(nextID)]
        if let mapping = nextNode.mapping, !nextNode.hasStrictPrefix {
          if let typedCount,
            let picked = countPicking(
              mapping.action, count: typedCount, sequence: nextNode.sequence)
          {
            return .action(picked)
          }
          if let waiting = characterPendingInput(for: mapping.action, count: repeatCount) {
            return .pending(waiting, in: trie)
          }
          if let waiting = operatorPendingInput(
            for: mapping.action, register: register, count: typedCount)
          {
            return .pending(waiting, in: trie)
          }
          return .action(
            applyingRegister(register.map(String.init), to: mapping.action),
            repeatCount: repeatCount,
            repeatAnchor: mapping.repeatsOnFinalKey ? mapping.key : nil)
        }
        return .pending(
          .sequence(
            leadingCount: leadingCount, register: register, count: count, node: nextID),
          in: trie)
      }
    }

    // A prefix that is a mark key and no mapping's start with this key: vim's
    // `ma` while `m` only begins `mf`, `mF` and `ms`, or `'d` beside a
    // config's `'a`.
    if mappings.readsVimKeys {
      if currentNode != KeyTrie.invalidID {
        let node = trie.nodes[Int(currentNode)]
        if node.depth == 1, let action = markAction(operation: node.sequence, name: plainName) {
          return .action(action)
        }
      } else if let unmatchedPrefix, keyAtoms(from: unmatchedPrefix).count == 1,
        let action = markAction(operation: unmatchedPrefix, name: plainName)
      {
        return .action(action)
      }
    }
    return .consume
  }

  /// Escape, or Vim's Control-[ (the ASCII escape it types): a cancel to the
  /// interpreter, and `<esc>` to the mappings.
  static func isEscape(
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    characters: String?,
    charactersIgnoringModifiers: String?
  ) -> Bool {
    let independent = modifierFlags.intersection(.modifierKeys)
      .subtracting(.capsLock)
    if HotkeySyntax.isEscapeKey(virtualKey: UInt32(keyCode)) { return independent.isEmpty }
    guard independent == .control else { return false }
    return characters == "\u{1B}" || charactersIgnoringModifiers == "["
  }

  static func firstCharacter(_ value: String?) -> Character? {
    guard let value, let first = value.first else { return nil }
    return first
  }

  static func pendingCommand(
    pending: PendingInput,
    mappings: CompiledMappings
  ) -> PendingNormalModeCommand? {
    guard case .sequence(let leadingCount, let register, let count, let nodeID, _) = pending,
      nodeID != KeyTrie.rootID, nodeID != KeyTrie.invalidID
    else { return nil }
    let node = mappings.trie.nodes[Int(nodeID)]
    guard let mapping = node.mapping else { return nil }
    let typedCount: Int? =
      leadingCount != nil || count != nil
      ? RepeatCount.clamp((leadingCount ?? 1) * (count ?? 1)) : nil
    if let typedCount,
      let picked = countPicking(mapping.action, count: typedCount, sequence: node.sequence)
    {
      return PendingNormalModeCommand(action: picked, repeatCount: 1, repeatAnchor: nil)
    }
    return PendingNormalModeCommand(
      action: applyingRegister(register.map(String.init), to: mapping.action),
      repeatCount: typedCount ?? 1,
      repeatAnchor: mapping.repeatsOnFinalKey ? mapping.key : nil)
  }

  static func pendingCommand(
    pending: String,
    mappings: CompiledMappings
  ) -> PendingNormalModeCommand? {
    pendingCommand(
      pending: PendingInput.decode(pending, in: mappings.trie), mappings: mappings)
  }

  /// Fast raw-event recognition for the keyboard tap's mapping decision.
  /// Walks `CompiledMappings.trie` using pre-packed `KeyAtom`s without
  /// string concatenation or dictionary hashing.
  static func recognizesPhysicalKey(
    pending: String,
    repeatAnchor: String?,
    virtualKey: UInt32,
    modifierFlags: CGEventFlags,
    mappings: CompiledMappings
  ) -> Bool {
    let unified = HotkeySyntax.unifiedVirtualKey(virtualKey)
    let packed = mappings.physicalPackedAtoms(virtualKey: unified, cgFlags: modifierFlags)
    guard !packed.isEmpty else { return false }
    let trie = mappings.trie
    let state = PendingInput.decode(pending, in: trie)
    if case .awaitingRegister = state {
      return packed.contains { atom in
        atom.isUnmodifiedASCII
          && isRegisterNameChar(Character(UnicodeScalar(UInt8(atom.rawValue))))
      }
    }
    if case .awaitingReplace = state {
      return !modifierFlags.contains(.maskCommand) && !modifierFlags.contains(.maskControl)
    }
    if case .awaitingOperator = state {
      return !modifierFlags.contains(.maskCommand) && !modifierFlags.contains(.maskControl)
    }
    if pending.isEmpty,
      let repeatAnchor,
      let anchorNode = trie.node(forEncodedSequence: repeatAnchor),
      anchorNode.mapping?.repeatsOnFinalKey == true,
      packed.contains(anchorNode.lastAtom)
    {
      return true
    }
    let currentNode: TrieNodeID
    if case .sequence(_, _, _, let node, _) = state {
      currentNode = node
    } else {
      currentNode = KeyTrie.rootID
    }
    for atom in packed {
      if currentNode != KeyTrie.invalidID,
        trie.step(from: currentNode, atom: atom) != KeyTrie.invalidID
      {
        return true
      }
      if currentNode != KeyTrie.rootID,
        trie.step(from: KeyTrie.rootID, atom: atom) != KeyTrie.invalidID
      {
        return true
      }
    }
    return false
  }

  /// Whether a native surface that owns the screen (a context menu, Mission
  /// Control, App Exposé) gets this key as typed although NORMAL maps it: the
  /// key NORMAL maps to `app cancel` (Escape by default) is the surface's own
  /// cancel, so it closes the surface as it does without Flash.
  static func passesToNativeSurface(
    virtualKey: UInt32, modifierFlags: CGEventFlags, mappings: CompiledMappings
  ) -> Bool {
    mappings.physicalKeyMapsToAppCancel(virtualKey: virtualKey, cgFlags: modifierFlags)
  }

  /// Bake a captured register into a yank/paste action. The register only
  /// modifies clipboard operators; for every other command (and when no
  /// register was typed) the action passes through unchanged — Vim likewise
  /// ignores a register prefix on commands that don't read one.
  static func applyingRegister(_ register: String?, to action: MappingCommand) -> MappingCommand {
    guard let register, case .flashCommand(let command) = action else { return action }
    switch command {
    case .yankSelection:
      return .flashCommand(.yankSelection(register: register))
    case .paste(_, let after):
      return .flashCommand(.paste(register: register, after: after))
    case .selection(let selection, _):
      return selection.takesRegister
        ? .flashCommand(.selection(selection, register: register)) : action
    case .textEdit(let edit, _):
      return edit.takesRegister ? .flashCommand(.textEdit(edit, register: register)) : action
    case .textOperator(var request):
      guard request.op.takesRegister else { return action }
      request.register = register
      return .flashCommand(.textOperator(request))
    default:
      return action
    }
  }

  /// Characters accepted as a `"<name>` register: letters (uppercase appends),
  /// digits, clipboard aliases `+` / `*` / `"`, and black hole `_`.
  static func isRegisterNameChar(_ ch: Character) -> Bool {
    if ch == "+" || ch == "*" || ch == "\"" || ch == "_" { return true }
    guard ch.isASCII else { return false }
    return ch.isLetter || ch.isNumber
  }

  /// The mapping keys a pending sequence has typed, without its count or
  /// register: what the which-key palette lists the continuations of.
  static func pendingPrefix(_ pending: String) -> String {
    PendingInput.decode(pending, in: emptyTrie).prefixString(in: emptyTrie)
  }

  /// Nil while the next key is intercepted as a selector or search character.
  static func continuationMappingPrefix(_ pending: String) -> String? {
    let state = PendingInput.decode(pending, in: emptyTrie)
    switch state {
    case .awaitingMacro, .awaitingMark, .awaitingCharacter, .awaitingRegister, .awaitingReplace,
      .awaitingOperator:
      return nil
    case .empty:
      return ""
    case .sequence:
      return state.prefixString(in: emptyTrie)
    }
  }

  static func mappingAtomIsIntercepted(_ atom: String, after pending: String) -> Bool {
    let state = PendingInput.decode(pending, in: emptyTrie)
    guard
      case .sequence(let leadingCount, let register, let count, let node, let unmatched) = state,
      node == KeyTrie.rootID && unmatched == nil
    else { return false }
    if count != nil, atom == "0" { return true }
    let hasTypedCount = leadingCount != nil || count != nil
    return (hasTypedCount || register != nil) && (atom == escapeKeyAtom || atom == "ctrl+[")
  }

  struct BuiltInContinuation {
    let key: String
    /// Nil selects a register for the next command rather than running one.
    let action: MappingCommand?
  }

  /// Finite selector inputs, backed by precomputed static tables instead of
  /// running a 95-character `interpret()` loop.
  static func builtInContinuations(after pending: String, in mappings: CompiledMappings)
    -> [BuiltInContinuation]
  {
    let state = PendingInput.decode(pending, in: mappings.trie)
    switch state {
    case .awaitingRegister:
      return WhichKeyStaticTables.registerBuiltIns
    case .awaitingMark(let op):
      return op == "m"
        ? WhichKeyStaticTables.markSetBuiltIns : WhichKeyStaticTables.markJumpBuiltIns
    case .awaitingMacro(let op, _):
      return op == "q"
        ? WhichKeyStaticTables.macroRecordBuiltIns : WhichKeyStaticTables.macroPlayBuiltIns
    case .sequence(_, _, _, let node, let unmatchedPrefix):
      guard mappings.readsVimKeys else { return [] }
      let prefix: String
      if let unmatchedPrefix {
        prefix = unmatchedPrefix
      } else if node != KeyTrie.rootID, node != KeyTrie.invalidID {
        prefix = mappings.trie.nodes[Int(node)].sequence
      } else {
        return []
      }
      if prefix == "m" { return WhichKeyStaticTables.markSetBuiltIns }
      if prefix == "'" || prefix == "`" { return WhichKeyStaticTables.markJumpBuiltIns }
      return []
    case .empty, .awaitingCharacter, .awaitingReplace, .awaitingOperator:
      return []
    }
  }

  static func continuationAction(
    _ action: MappingCommand, after pending: String, sequence: String
  ) -> MappingCommand {
    let state = PendingInput.decode(pending, in: emptyTrie)
    return continuationAction(action, state: state, sequence: sequence)
  }

  static func continuationAction(
    _ action: MappingCommand, state: PendingInput, sequence: String
  ) -> MappingCommand {
    if let count = state.typedCount,
      let picked = countPicking(action, count: count, sequence: sequence)
    {
      return picked
    }
    if case .sequence(_, let register, _, _, _) = state, let register {
      return applyingRegister(String(register), to: action)
    }
    return action
  }

  static func pendingDisplay(_ pending: String) -> String {
    let state = PendingInput.decode(pending, in: emptyTrie)
    switch state {
    case .empty, .awaitingCharacter:
      return ""
    case .awaitingReplace(_, let count):
      return (count > 1 ? String(count) : "") + "r"
    case .awaitingOperator(let op, let register, let count, let motionCount, let stage):
      var out = ""
      if let register { out += "\"" + String(register) }
      if let count { out += String(count) }
      out += op.displayPrefix
      if let motionCount { out += String(motionCount) }
      out += stage.displaySuffix
      return out
    case .awaitingMark(let op):
      return String(op)
    case .awaitingMacro(let op, let count):
      return (count.map(String.init) ?? "") + String(op)
    case .awaitingRegister:
      return state.leadDisplay
    case .sequence:
      let prefix = state.prefixString(in: emptyTrie)
      guard !prefix.isEmpty else { return "" }
      return state.leadDisplay + NormalModeDispatcher.displayMappingKey(prefix)
    }
  }

  static func pendingSequenceTimedOut(
    pending: String,
    lastInputAt: Date?,
    now: Date = Date(),
    timeoutMs: Int = sequenceTimeoutMs
  ) -> Bool {
    guard !pending.isEmpty, let lastInputAt else { return false }
    return now.timeIntervalSince(lastInputAt) * 1_000 >= Double(timeoutMs)
  }

  /// What a pending state shows as typed before its prefix: the counts and
  /// the register as the user typed them (`3"a2`), never the marks that
  /// encode them.
  static func pendingLead(_ pending: String) -> String {
    PendingInput.decode(pending, in: emptyTrie).leadDisplay
  }

  /// Whether `pending` is something the next key alone completes or
  /// breaks — a half-typed sequence, a mark, macro or register name, a
  /// character search — rather than a count or a register the next command
  /// takes.
  static func pendingReadsNextKey(_ pending: String) -> Bool {
    guard !pending.isEmpty else { return false }
    return PendingInput.decode(pending, in: emptyTrie).readsNextKey
  }

  /// Whether what is pending reads `event` itself, instead of the event's
  /// own chord mapping firing.
  static func pendingClaimsKey(
    _ pending: String, event: NSEvent, mappings: CompiledMappings
  ) -> Bool {
    guard pendingReadsNextKey(pending) else { return false }
    let independent = event.modifierFlags.intersection(.modifierKeys)
    guard !independent.intersection([.command, .control, .option]).isEmpty else { return true }
    let state = PendingInput.decode(pending, in: mappings.trie)
    if case .awaitingCharacter = state {
      return independent.intersection([.command, .control]).isEmpty
    }
    if case .awaitingReplace = state {
      return independent.intersection([.command, .control]).isEmpty
    }
    if case .awaitingOperator = state {
      return independent.intersection([.command, .control]).isEmpty
    }
    guard case .sequence(_, _, _, let node, _) = state,
      node != KeyTrie.rootID, node != KeyTrie.invalidID
    else { return false }
    let atoms = EventKeyAtoms.fromEvent(
      keyCode: event.keyCode,
      independent: independent,
      ignoredChar: firstCharacter(event.charactersIgnoringModifiers)?.lowercased().first,
      actualChar: firstCharacter(event.characters),
      includeEscapeAtom: false,
      trie: mappings.trie)
    for idx in 0..<atoms.count {
      if mappings.trie.step(from: node, atom: atoms[idx]) != KeyTrie.invalidID {
        return true
      }
    }
    return false
  }

  /// What a single-chord mapping fired natively runs against the pending state.
  static func nativeChord(pending: String, action: MappingCommand) -> NormalModeTransition {
    guard !pendingReadsNextKey(pending) else { return .action(action) }
    let state = PendingInput.decode(pending, in: emptyTrie)
    if let count = state.typedCount, let picked = countPicking(action, count: count, sequence: "") {
      return .action(picked)
    }
    let register: String?
    if case .sequence(_, let reg, _, _, _) = state, let reg {
      register = String(reg)
    } else {
      register = nil
    }
    return .action(applyingRegister(register, to: action), repeatCount: state.repeatCount)
  }

  /// `pending` once `sequence_timeout_ms` passed without a key.
  static func expiredPending(_ pending: String, mappings: CompiledMappings) -> String {
    guard !pending.isEmpty else { return pending }
    let state = PendingInput.decode(pending, in: mappings.trie)
    switch state {
    case .empty, .awaitingMacro, .awaitingMark, .awaitingCharacter, .awaitingRegister,
      .awaitingReplace, .awaitingOperator:
      return pending
    case .sequence(_, let register, _, let nodeID, let unmatchedPrefix):
      guard nodeID != KeyTrie.rootID || unmatchedPrefix != nil else { return pending }
      if mappings.readsVimKeys, register == nil {
        if nodeID != KeyTrie.invalidID {
          let node = mappings.trie.nodes[Int(nodeID)]
          if node.mapping == nil, node.depth == 1,
            ["m", "'", "`"].contains(node.sequence)
          {
            return String(markPendingMark) + node.sequence
          }
        } else if let unmatchedPrefix, ["m", "'", "`"].contains(unmatchedPrefix) {
          return String(markPendingMark) + unmatchedPrefix
        }
      }
      return ""
    }
  }

  private static func digitValue(_ char: Character?) -> Int? {
    guard let char, let value = char.wholeNumberValue, value >= 0, value <= 9 else {
      return nil
    }
    return value
  }

  /// The atoms a key event can match, in the interpreter's try-order.
  static func eventKeyAtoms(
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    characters: String?,
    charactersIgnoringModifiers: String?
  ) -> [String] {
    let independent = modifierFlags.intersection(.modifierKeys)
    return mappingKeys(
      keyCode: keyCode,
      modifierFlags: independent,
      hasControl: independent.contains(.control),
      hasShift: independent.contains(.shift),
      ignoredChar: firstCharacter(charactersIgnoringModifiers)?.lowercased().first,
      actualChar: firstCharacter(characters))
  }

  /// True when this physical key is the hyper hold key. A chord atom matches
  /// with its modifiers. An unmodified named key still matches on key-up,
  /// when the event may carry no characters. Shift-Space is still Space.
  ///
  /// Every NORMAL key and every swallowed release asks this. The matcher's
  /// prepared chord and characters settle the common miss without building
  /// the event's atoms; only a key that can match runs the full test.
  static func isHyperKey(
    matcher: HyperKeyMatcher,
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    characters: String?,
    charactersIgnoringModifiers: String?
  ) -> Bool {
    let physicalMatch = matcher.chord.map { $0.key == CGKeyCode(keyCode) } ?? false
    if !physicalMatch, matcher.chord != nil {
      guard !matcher.characters.isEmpty else { return false }
      let typed = firstCharacter(charactersIgnoringModifiers) ?? firstCharacter(characters)
      guard let typed, matcher.characters.contains(typed) else { return false }
    }
    return isHyperKey(
      atom: matcher.atom,
      keyCode: keyCode,
      modifierFlags: modifierFlags,
      characters: characters,
      charactersIgnoringModifiers: charactersIgnoringModifiers)
  }

  /// The full, layout-aware test behind `isHyperKey(matcher:)`.
  static func isHyperKey(
    atom: String,
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    characters: String?,
    charactersIgnoringModifiers: String?
  ) -> Bool {
    if eventKeyAtoms(
      keyCode: keyCode,
      modifierFlags: modifierFlags,
      characters: characters,
      charactersIgnoringModifiers: charactersIgnoringModifiers
    ).contains(atom) {
      return true
    }
    return isLeaderKey(
      atom: atom,
      keyCode: keyCode,
      modifierFlags: modifierFlags,
      characters: characters,
      charactersIgnoringModifiers: charactersIgnoringModifiers)
  }

  /// True when this physical key is the configured leader and is not part of
  /// a Command/Control/Option chord. Shift is allowed: Shift-Space is still
  /// Space. Key-up events sometimes carry no characters; named keys still
  /// match by virtual key code.
  static func isLeaderKey(
    atom: String,
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    characters: String?,
    charactersIgnoringModifiers: String?
  ) -> Bool {
    let independent = modifierFlags.intersection(.modifierKeys)
    if independent.contains(.command) || independent.contains(.control)
      || independent.contains(.option)
    {
      return false
    }
    if eventKeyAtoms(
      keyCode: keyCode,
      modifierFlags: modifierFlags,
      characters: characters,
      charactersIgnoringModifiers: charactersIgnoringModifiers
    ).contains(atom) {
      return true
    }
    return namedKeyAtom(keyCode: keyCode) == atom
  }

  /// The atom a named (non-typeable) key is mapped by: Return (and keypad
  /// Enter), Tab, Space, Delete, Forward Delete, Escape, the arrows, Home,
  /// End, Page Up / Down and the function keys, spelled as
  /// `HotkeySyntax.canonicalKeyName` spells them and as `<name>` in a
  /// mapping canonicalizes (`KeySyntax.translateNamedKey`). Nil for every
  /// typeable key: those match by the character the layout produces, never
  /// by a US-ANSI position.
  /// Escape's atom, as a mapping spells it (`<esc>`).
  static let escapeKeyAtom = canonicalizeMappingKey("<escape>") ?? "escape"

  static func namedKeyAtom(keyCode: UInt16) -> String? {
    HotkeySyntax.namedKeyAtom(virtualKey: UInt32(keyCode))
  }

  private static func mappingKeys(
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    hasControl: Bool,
    hasShift: Bool,
    ignoredChar: Character?,
    actualChar: Character?
  ) -> [String] {
    let modified = modifiedKeyAtom(
      keyCode: keyCode,
      modifierFlags: modifierFlags,
      ignoredChar: ignoredChar)
    let independent = modifierFlags.intersection(.modifierKeys)
    if let modified,
      independent.contains(.command) || independent.contains(.option)
        || independent.contains(.control)
    {
      return [modified]
    }
    if hasControl {
      // Prefer `charactersIgnoringModifiers` when it gives a real
      // letter/digit, since it's keyboard-layout-aware. Fall back to
      // the keyCode for control combos that surface as ASCII control
      // characters (Ctrl+I → HT/\t, Ctrl+O → SI, Ctrl+M → CR) so
      // bindings like `ctrl-i`/`ctrl-o` still match.
      if let ignoredChar, ignoredChar.isASCII,
        ignoredChar.isLetter || ignoredChar.isNumber
      {
        return ["ctrl-\(ignoredChar)"]
      }
      if let letter = KeyboardLayout.usANSILetterOrDigit(keyCode) {
        return ["ctrl-\(letter)"]
      }
      return []
    }
    var keys: [String] = []
    if let actualChar {
      keys.append(String(actualChar))
    }
    if hasShift, ignoredChar == "/", !keys.contains("?") {
      keys.append("?")
    }
    if keys.isEmpty, let ignoredChar {
      keys.append(String(ignoredChar))
    }
    // A shifted named key is its own binding first (`shift+<f1>` beside
    // `<f1>`); without one it still matches as the key itself, as
    // Shift-Space is Space.
    if let modified, !keys.contains(modified) {
      keys.append(modified)
    }
    // A named key matches by its one atom, so `<return>` drops a drag and
    // `<esc>` cancels it whatever character the event carries.
    if let named = namedKeyAtom(keyCode: keyCode), !keys.contains(named) {
      keys.append(named)
    }
    return keys
  }

  private static func modifiedKeyAtom(
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    ignoredChar: Character?
  ) -> String? {
    let independent = modifierFlags.intersection(.modifierKeys)
    var modifiers: [String] = []
    if independent.contains(.command) { modifiers.append("cmd") }
    if independent.contains(.control) { modifiers.append("ctrl") }
    if independent.contains(.option) { modifiers.append("alt") }
    if independent.contains(.shift) { modifiers.append("shift") }
    guard !modifiers.isEmpty else { return nil }

    // Keep the historical layout-aware spelling for plain Ctrl+letter/digit
    // (`ctrl-i`, not `ctrl+i`). Other modified chords are Carbon-style
    // physical-key chords and use HotkeySyntax's ANSI key names.
    if modifiers == ["ctrl"] {
      if let ignoredChar, ignoredChar.isASCII,
        ignoredChar.isLetter || ignoredChar.isNumber
      {
        return NormalModeInterpreter.canonicalModifiedKeyAtom(
          modifiers: modifiers,
          key: String(ignoredChar))
      }
      if let letter = KeyboardLayout.usANSILetterOrDigit(keyCode) {
        return NormalModeInterpreter.canonicalModifiedKeyAtom(
          modifiers: modifiers,
          key: String(letter))
      }
    }
    // A shifted letter is the letter that key types. Layout arrows name the
    // physical QWERTY position by that letter, and both an input source and
    // a key-code remapper report it. The key code's ANSI name is a different
    // key once the layout has moved the letter.
    if modifiers == ["shift"], let ignoredChar, ignoredChar.isLetter {
      return NormalModeInterpreter.canonicalModifiedKeyAtom(
        modifiers: modifiers,
        key: String(ignoredChar))
    }
    guard let key = HotkeySyntax.canonicalKeyName(virtualKey: UInt32(keyCode)) else {
      return nil
    }
    return NormalModeInterpreter.canonicalModifiedKeyAtom(modifiers: modifiers, key: key)
  }

}

enum NormalModeDispatcher {
  static var scrollStepPixels: Int32 { FlashTunables.scrollStepPixels }

  enum ScrollKind: Hashable {
    case left
    case right
    case up
    case down
    /// One wheel line, whatever `scroll_step_lines` says: Vim's `ctrl+e` /
    /// `ctrl+y`.
    case lineUp
    case lineDown
    case halfPageUp
    case halfPageDown
    /// A full page: twice the half page, on the same wheel path.
    case pageUp
    case pageDown
    case top
    case bottom
  }

  static func role(of element: AXUIElement) -> String? {
    AXAttribute.role(element)
  }

  static func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
    AXAttribute.string(element, name)
  }

  static func numberAttribute(_ element: AXUIElement, _ name: String) -> Double? {
    AXAttribute.number(element, name)
  }

  static func boolAttribute(_ element: AXUIElement, _ name: String) -> Bool? {
    AXAttribute.bool(element, name)
  }

  /// Like `AXAttribute.url` but rejects empty/whitespace-only strings,
  /// which is the AX behaviour callers in this file rely on. Provider
  /// callers tolerate empty strings, so they use `AXAttribute.url`
  /// directly.
  static func urlAttribute(_ element: AXUIElement, _ name: String) -> String? {
    guard let value = AXAttribute.url(element, name) else { return nil }
    return value.trimmed.isEmpty ? nil : value
  }

  static func frame(
    of element: AXUIElement,
    primaryScreenHeight screenH: CGFloat
  ) -> CGRect? {
    guard
      let origin = pointAttribute(element, kAXPositionAttribute as String),
      let size = sizeAttribute(element, kAXSizeAttribute as String),
      size.width > 0,
      size.height > 0
    else { return nil }
    return ScreenRect<AXSpace>(CGRect(origin: origin, size: size)).toNS(primaryHeight: screenH)
      .cgRect
  }

  static func pointAttribute(_ element: AXUIElement, _ name: String) -> CGPoint? {
    AXAttribute.point(element, name)
  }

  static func sizeAttribute(_ element: AXUIElement, _ name: String) -> CGSize? {
    AXAttribute.size(element, name)
  }

  static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    AXAttribute.element(element, name)
  }

  static func children(of element: AXUIElement) -> [AXUIElement] {
    AXAttribute.children(element)
  }

}

extension String {
  mutating func removeLeadingWhitespace() {
    while let firstChar = first, firstChar.isWhitespace {
      removeFirst()
    }
  }
}

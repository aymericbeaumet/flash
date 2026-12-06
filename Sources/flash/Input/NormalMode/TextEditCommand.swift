import FlashCore
import Foundation

/// Where `mode insert --at=…` or `--open=…` moves the caret before entering
/// INSERT inside an engaged editable field (`a`, `A`, `I`, `gI`, `o`, `O`).
enum InsertPlacement: String, CaseIterable, Hashable, Sendable {
  /// `a`: step past the character under the cursor (unless at line end).
  case afterCursor = "after_cursor"
  /// `I`: move to the first non-blank character of the current line.
  case firstNonBlank = "first_nonblank"
  /// `gI`: move to column 0 of the current line.
  case lineStart = "line_start"
  /// `A`: move to the end of the current line.
  case lineEnd = "line_end"
  /// `o`: open a new line below (multi-line text only; refuses single-line inputs).
  case openBelow = "open_below"
  /// `O`: open a new line above (multi-line text only; refuses single-line inputs).
  case openAbove = "open_above"

  var argvFlag: String {
    switch self {
    case .afterCursor: return "--at=after_cursor"
    case .firstNonBlank: return "--at=first_nonblank"
    case .lineStart: return "--at=line_start"
    case .lineEnd: return "--at=line_end"
    case .openBelow: return "--open=below"
    case .openAbove: return "--open=above"
    }
  }

  static func parse(at: String?, open: String?) -> InsertPlacement? {
    switch (at, open) {
    case ("after_cursor", nil): return .afterCursor
    case ("first_nonblank", nil): return .firstNonBlank
    case ("line_start", nil): return .lineStart
    case ("line_end", nil): return .lineEnd
    case (nil, "below"): return .openBelow
    case (nil, "above"): return .openAbove
    default: return nil
    }
  }

  var requiresMultiLine: Bool {
    self == .openBelow || self == .openAbove
  }

  var explanation: String {
    switch self {
    case .afterCursor: return "Steps past the character under the cursor and enters INSERT (a)."
    case .firstNonBlank:
      return "Moves to the line's first non-blank character and enters INSERT (I)."
    case .lineStart: return "Moves to the start of the line and enters INSERT (gI)."
    case .lineEnd: return "Moves to the end of the line and enters INSERT (A)."
    case .openBelow: return "Opens a new line below in multi-line text and enters INSERT (o)."
    case .openAbove: return "Opens a new line above in multi-line text and enters INSERT (O)."
    }
  }
}

/// Direct single-key Vim edits in engaged editable text (`[mode.text.mappings]`).
enum TextEditAction: Hashable, Sendable {
  /// `x`: delete count characters under/after the cursor into register.
  case deleteChar
  /// `X`: delete count characters before the cursor into register.
  case deleteCharBefore
  /// `s`: delete count characters under/after the cursor into register, then INSERT.
  case changeChar
  /// `r{char}`: replace count characters on the line with `character` (nil awaits key).
  case replaceChar(Character?)
  /// `~`: toggle the case of count characters and advance.
  case toggleCase
  /// `J` / `gJ`: join count lines (minimum 2); `raw` skips space insertion and trimming.
  case joinLines(raw: Bool)
  /// `ctrl+a`: increment the integer under or forward of the cursor on the line.
  case incrementNumber
  /// `ctrl+x`: decrement the integer under or forward of the cursor on the line.
  case decrementNumber

  var commandAction: String {
    switch self {
    case .deleteChar: return "delete_char"
    case .deleteCharBefore: return "delete_char_before"
    case .changeChar: return "change_char"
    case .replaceChar: return "replace_char"
    case .toggleCase: return "toggle_case"
    case .joinLines: return "join_lines"
    case .incrementNumber: return "increment_number"
    case .decrementNumber: return "decrement_number"
    }
  }

  var takesRegister: Bool {
    switch self {
    case .deleteChar, .deleteCharBefore, .changeChar: return true
    case .replaceChar, .toggleCase, .joinLines, .incrementNumber, .decrementNumber: return false
    }
  }

  var changesMode: Bool { self == .changeChar }
}

/// `input operator --op=<op> [--target=<target>] [--char=<c>] [--register=<r>]`.
/// When `target` and `repeatCharSearch` are both nil, the interpreter enters
/// operator-pending state (`.awaitingOperator`) to read the motion or text object.
struct TextOperatorRequest: Hashable, Sendable {
  var op: TextOperator
  var target: TextOperatorTarget? = nil
  /// Non-nil for `d;` (`false`) / `d,` (`true`), repeating `lastCharacterSearch`.
  var repeatCharSearch: Bool? = nil
  var register: String? = nil

  var awaitsTarget: Bool { target == nil && repeatCharSearch == nil }

  var argvTokens: [String] {
    var tokens = ["--op=\(op.rawValue)"]
    if let reversed = repeatCharSearch {
      tokens.append("--target=\(reversed ? "repeat_char_back" : "repeat_char")")
    } else if let target {
      let encoded = Self.encodeTarget(target)
      tokens.append("--target=\(encoded.target)")
      if let ch = encoded.char {
        tokens.append("--char=\(ch)")
      }
    }
    if let register {
      tokens.append("--register=\(register)")
    }
    return tokens
  }

  static func encodeTarget(_ target: TextOperatorTarget) -> (target: String, char: Character?) {
    switch target {
    case .line: return ("line", nil)
    case .lineEnd: return ("line_end", nil)
    case .object(let object):
      let prefix = object.around ? "object:around:" : "object:"
      return (prefix + object.kind.rawValue, nil)
    case .motion(let motion):
      switch motion {
      case .left: return ("motion:left", nil)
      case .right: return ("motion:right", nil)
      case .down: return ("motion:down", nil)
      case .up: return ("motion:up", nil)
      case .find(let search):
        let kind: CharacterSearchKind
        switch (search.forward, search.till) {
        case (true, false): kind = .nextChar
        case (false, false): kind = .previousChar
        case (true, true): kind = .tillNextChar
        case (false, true): kind = .tillPreviousChar
        }
        return ("motion:\(kind.rawValue)", search.character)
      default:
        let name = CursorCommand.action(of: motion) ?? "next_word"
        return ("motion:\(name)", nil)
      }
    }
  }

  static func parseTarget(_ raw: String, char: String?) -> (
    target: TextOperatorTarget?, repeatCharSearch: Bool?
  )? {
    switch raw {
    case "line":
      guard char == nil else { return nil }
      return (.line, nil)
    case "line_end":
      guard char == nil else { return nil }
      return (.lineEnd, nil)
    case "repeat_char":
      guard char == nil else { return nil }
      return (nil, false)
    case "repeat_char_back":
      guard char == nil else { return nil }
      return (nil, true)
    default:
      break
    }
    if raw.hasPrefix("object:around:") {
      guard char == nil,
        let kind = TextObject.Kind(rawValue: String(raw.dropFirst("object:around:".count)))
      else { return nil }
      return (.object(TextObject(kind: kind, around: true)), nil)
    }
    if raw.hasPrefix("object:") {
      guard char == nil,
        let kind = TextObject.Kind(rawValue: String(raw.dropFirst("object:".count)))
      else { return nil }
      return (.object(TextObject(kind: kind, around: false)), nil)
    }
    if raw.hasPrefix("motion:") {
      let name = String(raw.dropFirst("motion:".count))
      if let searchKind = CharacterSearchKind(rawValue: name) {
        guard let char, char.count == 1, let ch = char.first else { return nil }
        return (.motion(.find(searchKind.search(for: ch))), nil)
      }
      guard char == nil else { return nil }
      switch name {
      case "left": return (.motion(.left), nil)
      case "right": return (.motion(.right), nil)
      case "down": return (.motion(.down), nil)
      case "up": return (.motion(.up), nil)
      default:
        guard let match = CursorCommand.motionActions.first(where: { $0.action == name }) else {
          return nil
        }
        return (.motion(match.motion), nil)
      }
    }
    return nil
  }

  var explanation: String {
    if awaitsTarget {
      return "\(op.verb) the motion or text object typed next (\(op.displayPrefix))."
    }
    if let reversed = repeatCharSearch {
      return "\(op.verb) through the repeated character search (\(reversed ? "," : ";"))."
    }
    switch target {
    case .line: return "\(op.verb) the current line (\(op.displayPrefix)\(op.doubleKey))."
    case .lineEnd: return "\(op.verb) to the end of the line."
    case .object(let obj):
      return "\(op.verb) \(obj.around ? "around" : "inside") the \(obj.kind.displayName)."
    case .motion: return "\(op.verb) across the targeted motion."
    case nil: return "\(op.verb) text in an engaged field."
    }
  }
}

/// Sub-state inside Vim operator-pending mode (`.awaitingOperator`).
enum OperatorPendingStage: Equatable, Hashable, Sendable {
  case base
  case gPrefix
  case textObject(around: Bool)
  case findChar(CharacterSearchKind)

  var code: String {
    switch self {
    case .base: return "."
    case .gPrefix: return "g"
    case .textObject(false): return "i"
    case .textObject(true): return "a"
    case .findChar(let kind): return kind.pendingCode
    }
  }

  init?(code: Character) {
    switch code {
    case ".": self = .base
    case "g": self = .gPrefix
    case "i": self = .textObject(around: false)
    case "a": self = .textObject(around: true)
    default:
      guard let kind = CharacterSearchKind(pendingCode: code) else { return nil }
      self = .findChar(kind)
    }
  }

  var displaySuffix: String {
    switch self {
    case .base: return ""
    case .gPrefix: return "g"
    case .textObject(false): return "i"
    case .textObject(true): return "a"
    case .findChar(let kind): return kind.pendingCode
    }
  }

  var claimsOptionCharacters: Bool {
    switch self {
    case .findChar, .textObject: return true
    case .base, .gPrefix: return false
    }
  }
}

/// Pure key-step state machine for operator-pending mode (`d`, `c`, `y`, `>`,
/// `<`, `gu`, `gU`, `g~` followed by optional count, motion, or text object).
enum OperatorPendingInterpreter {
  enum StepResult: Equatable {
    case cancel
    case pending(PendingInput)
    case resolve(TextOperatorRequest, repeatCount: Int)
  }

  static func step(
    op: TextOperator, register: Character?, count: Int?, motionCount: Int?,
    stage: OperatorPendingStage, actualChar: Character?, keyIsReturn: Bool, escape: Bool,
    allowsPlain: Bool, allowsOption: Bool
  ) -> StepResult {
    if escape { return .cancel }
    let regString = op.takesRegister ? register.map(String.init) : nil
    let combinedCount = RepeatCount.clamp((count ?? 1) * (motionCount ?? 1))

    switch stage {
    case .findChar(let kind):
      guard allowsOption, let ch = actualChar, NormalModeInterpreter.isSearchableCharacter(ch)
      else { return .cancel }
      return .resolve(
        TextOperatorRequest(
          op: op, target: .motion(.find(kind.search(for: ch))), register: regString),
        repeatCount: combinedCount)

    case .textObject(let around):
      guard allowsOption, let ch = actualChar, let kind = textObjectKind(for: ch) else {
        return .cancel
      }
      return .resolve(
        TextOperatorRequest(
          op: op, target: .object(TextObject(kind: kind, around: around)), register: regString),
        repeatCount: combinedCount)

    case .gPrefix:
      guard allowsPlain, let ch = actualChar else { return .cancel }
      let motion: TextMotion
      switch ch {
      case "g": motion = .firstLine
      case "e": motion = .previousWordEnd(big: false)
      case "E": motion = .previousWordEnd(big: true)
      case "_": motion = .lastNonBlank
      case "j": motion = .down
      case "k": motion = .up
      default: return .cancel
      }
      return .resolve(
        TextOperatorRequest(op: op, target: .motion(motion), register: regString),
        repeatCount: combinedCount)

    case .base:
      if keyIsReturn, allowsPlain {
        return .resolve(
          TextOperatorRequest(op: op, target: .motion(.nextLineFirstNonBlank), register: regString),
          repeatCount: combinedCount)
      }
      guard allowsOption, let ch = actualChar else { return .cancel }
      // Motion count digits (`d2w`, `c10j`). `0` starts lineStart unless a
      // motion count is already underway (`d10l`).
      if allowsPlain, ch.isASCII, let digit = ch.wholeNumberValue, (0...9).contains(digit) {
        if digit == 0, motionCount == nil {
          return .resolve(
            TextOperatorRequest(op: op, target: .motion(.lineStart), register: regString),
            repeatCount: combinedCount)
        }
        let next = min(((motionCount ?? 0) * 10) + digit, RepeatCount.max)
        return .pending(
          .awaitingOperator(
            op: op, register: register, count: count, motionCount: next, stage: .base))
      }
      // Doubled operator (`dd`, `cc`, `yy`, `>>`, `<<`, `guu`, `gUU`, `g~~`).
      if ch == op.doubleKey {
        return .resolve(
          TextOperatorRequest(op: op, target: .line, register: regString),
          repeatCount: combinedCount)
      }
      switch ch {
      case "i":
        return .pending(
          .awaitingOperator(
            op: op, register: register, count: count, motionCount: motionCount,
            stage: .textObject(around: false)))
      case "a":
        return .pending(
          .awaitingOperator(
            op: op, register: register, count: count, motionCount: motionCount,
            stage: .textObject(around: true)))
      case "g":
        return .pending(
          .awaitingOperator(
            op: op, register: register, count: count, motionCount: motionCount, stage: .gPrefix))
      case "f":
        return .pending(
          .awaitingOperator(
            op: op, register: register, count: count, motionCount: motionCount,
            stage: .findChar(.nextChar)))
      case "F":
        return .pending(
          .awaitingOperator(
            op: op, register: register, count: count, motionCount: motionCount,
            stage: .findChar(.previousChar)))
      case "t":
        return .pending(
          .awaitingOperator(
            op: op, register: register, count: count, motionCount: motionCount,
            stage: .findChar(.tillNextChar)))
      case "T":
        return .pending(
          .awaitingOperator(
            op: op, register: register, count: count, motionCount: motionCount,
            stage: .findChar(.tillPreviousChar)))
      case ";":
        return .resolve(
          TextOperatorRequest(op: op, repeatCharSearch: false, register: regString),
          repeatCount: combinedCount)
      case ",":
        return .resolve(
          TextOperatorRequest(op: op, repeatCharSearch: true, register: regString),
          repeatCount: combinedCount)
      default:
        break
      }
      guard let motion = singleKeyMotion(for: ch) else { return .cancel }
      return .resolve(
        TextOperatorRequest(op: op, target: .motion(motion), register: regString),
        repeatCount: combinedCount)
    }
  }

  private static func textObjectKind(for ch: Character) -> TextObject.Kind? {
    switch ch {
    case "w": return .word
    case "W": return .bigWord
    case "\"": return .doubleQuote
    case "'": return .singleQuote
    case "`": return .backtick
    case "(", ")", "b": return .paren
    case "[", "]": return .bracket
    case "{", "}", "B": return .brace
    case "<", ">": return .angle
    case "t": return .tag
    case "s": return .sentence
    case "p": return .paragraph
    default: return nil
    }
  }

  private static func singleKeyMotion(for ch: Character) -> TextMotion? {
    switch ch {
    case "h": return .left
    case "l": return .right
    case "j": return .down
    case "k": return .up
    case "w": return .nextWord(big: false)
    case "W": return .nextWord(big: true)
    case "b": return .previousWord(big: false)
    case "B": return .previousWord(big: true)
    case "e": return .wordEnd(big: false)
    case "E": return .wordEnd(big: true)
    case "^": return .firstNonBlank
    case "$": return .lineEnd
    case "|": return .column
    case "G": return .lastLine
    case "%": return .matchingBracket
    case "{": return .previousParagraph
    case "}": return .nextParagraph
    case "(": return .previousSentence
    case ")": return .nextSentence
    case "+": return .nextLineFirstNonBlank
    case "-": return .previousLineFirstNonBlank
    case "_": return .lineFirstNonBlank
    case "H": return .screenTop
    case "M": return .screenMiddle
    case "L": return .screenBottom
    default: return nil
    }
  }

  static func whichKeyEntries(for op: TextOperator, stage: OperatorPendingStage) -> [WhichKey.Entry]
  {
    let verb = op.rawValue.replacingOccurrences(of: "_", with: " ")
    switch stage {
    case .base:
      return [
        .init(key: String(op.doubleKey), title: "\(verb) line"),
        .init(key: "w", title: "\(verb) word"),
        .init(key: "b", title: "\(verb) back word"),
        .init(key: "e", title: "\(verb) to word end"),
        .init(key: "$", title: "\(verb) to line end"),
        .init(key: "0", title: "\(verb) to line start"),
        .init(key: "^", title: "\(verb) to first non-blank"),
        .init(key: "i", title: "inner text object…"),
        .init(key: "a", title: "around text object…"),
        .init(key: "f", title: "\(verb) through char…"),
        .init(key: "t", title: "\(verb) till char…"),
        .init(key: "g", title: "gg / ge / gE / g_…"),
      ]
    case .textObject(let around):
      let scope = around ? "around" : "inner"
      return [
        .init(key: "w", title: "\(scope) word"),
        .init(key: "W", title: "\(scope) WORD"),
        .init(key: "\"", title: "\(scope) \"...\""),
        .init(key: "'", title: "\(scope) '...'"),
        .init(key: "`", title: "\(scope) `...`"),
        .init(key: "(", title: "\(scope) (...)"),
        .init(key: "[", title: "\(scope) [...]"),
        .init(key: "{", title: "\(scope) {...}"),
        .init(key: "<", title: "\(scope) <...>"),
        .init(key: "t", title: "\(scope) <tag>...</tag>"),
        .init(key: "s", title: "\(scope) sentence"),
        .init(key: "p", title: "\(scope) paragraph"),
      ]
    case .gPrefix:
      return [
        .init(key: "g", title: "\(verb) to first line"),
        .init(key: "e", title: "\(verb) to prev word end"),
        .init(key: "E", title: "\(verb) to prev WORD end"),
        .init(key: "_", title: "\(verb) to last non-blank"),
      ]
    case .findChar:
      return []
    }
  }
}

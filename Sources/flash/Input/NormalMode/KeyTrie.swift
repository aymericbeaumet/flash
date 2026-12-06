import AppKit
import FlashCore
import Foundation

/// Node index inside a compiled `KeyTrie`. `0` is always the root; `-1` means
/// no transition exists.
typealias TrieNodeID = Int32

/// Four-bit modifier mask packed into bits 8..11 of `KeyAtom`.
struct KeyAtomModifiers: OptionSet, Hashable, Sendable {
  let rawValue: UInt8

  static let cmd = KeyAtomModifiers(rawValue: 1 << 0)
  static let ctrl = KeyAtomModifiers(rawValue: 1 << 1)
  static let alt = KeyAtomModifiers(rawValue: 1 << 2)
  static let shift = KeyAtomModifiers(rawValue: 1 << 3)

  static let commandControlOption: KeyAtomModifiers = [.cmd, .ctrl, .alt]

  init(rawValue: UInt8) { self.rawValue = rawValue }

  init(modifierFlags independent: NSEvent.ModifierFlags) {
    var raw: UInt8 = 0
    if independent.contains(.command) { raw |= Self.cmd.rawValue }
    if independent.contains(.control) { raw |= Self.ctrl.rawValue }
    if independent.contains(.option) { raw |= Self.alt.rawValue }
    if independent.contains(.shift) { raw |= Self.shift.rawValue }
    self.rawValue = raw
  }
}

/// Packed 16-bit representation of one canonical mapping key atom.
///
/// Layout:
///   - Bit 15 (`0x8000`) == 0: direct atom
///       - Bits 0..7: base key (`0...127` ASCII byte, `128...161` `NamedKey`)
///       - Bits 8..11: `KeyAtomModifiers` (`cmd=1, ctrl=2, alt=4, shift=8`)
///       - Unmodified ASCII atoms have `rawValue < 128`, indexing directly into
///         a trie node's 128-entry ASCII lookup table.
///   - Bit 15 (`0x8000`) == 1: trie-interned overflow atom (rare non-ASCII or
///     non-canonical spellings).
struct KeyAtom: RawRepresentable, Hashable, Comparable, Sendable {
  let rawValue: UInt16

  static let none = KeyAtom(rawValue: 0xFFFF)
  static let overflowFlag: UInt16 = 0x8000

  static let escape = KeyAtom(named: .escape)
  static let space = KeyAtom(named: .space)
  static let ctrlLeftBracket = KeyAtom(ascii: UInt8(ascii: "["), modifiers: .ctrl)

  enum NamedKey: UInt8, CaseIterable, Sendable {
    case returnKey = 128
    case tab = 129
    case space = 130
    case delete = 131
    case deleteForward = 132
    case escape = 133
    case left = 134
    case right = 135
    case up = 136
    case down = 137
    case home = 138
    case end = 139
    case pageUp = 140
    case pageDown = 141
    case f1 = 142
    case f2 = 143
    case f3 = 144
    case f4 = 145
    case f5 = 146
    case f6 = 147
    case f7 = 148
    case f8 = 149
    case f9 = 150
    case f10 = 151
    case f11 = 152
    case f12 = 153
    case f13 = 154
    case f14 = 155
    case f15 = 156
    case f16 = 157
    case f17 = 158
    case f18 = 159
    case f19 = 160
    case f20 = 161

    init?(virtualKey: UInt32) {
      let raw = HotkeySyntax.namedKeyRaw(virtualKey: virtualKey)
      guard raw != 0xFF else { return nil }
      self.init(rawValue: raw)
    }

    static func parse(utf8 slice: String.UTF8View.SubSequence) -> NamedKey? {
      let count = slice.count
      guard count >= 2, count <= 14 else { return nil }
      let first = slice[slice.startIndex]
      switch first {
      case UInt8(ascii: "f"):
        // f1...f20
        let i1 = slice.index(after: slice.startIndex)
        let d1 = slice[i1]
        guard d1 >= UInt8(ascii: "1"), d1 <= UInt8(ascii: "9") else { return nil }
        if count == 2 {
          return NamedKey(rawValue: NamedKey.f1.rawValue + (d1 - UInt8(ascii: "1")))
        }
        guard count == 3 else { return nil }
        let d2 = slice[slice.index(after: i1)]
        guard d2 >= UInt8(ascii: "0"), d2 <= UInt8(ascii: "9") else { return nil }
        let num = Int(d1 - UInt8(ascii: "0")) * 10 + Int(d2 - UInt8(ascii: "0"))
        guard num >= 10, num <= 20 else { return nil }
        return NamedKey(rawValue: NamedKey.f1.rawValue + UInt8(num - 1))
      case UInt8(ascii: "r"):
        if slice.elementsEqual("return".utf8) { return .returnKey }
        if slice.elementsEqual("right".utf8) { return .right }
      case UInt8(ascii: "t"):
        if slice.elementsEqual("tab".utf8) { return .tab }
      case UInt8(ascii: "s"):
        if slice.elementsEqual("space".utf8) { return .space }
      case UInt8(ascii: "d"):
        if slice.elementsEqual("delete".utf8) { return .delete }
        if slice.elementsEqual("delete_forward".utf8) { return .deleteForward }
        if slice.elementsEqual("down".utf8) { return .down }
      case UInt8(ascii: "e"):
        if slice.elementsEqual("escape".utf8) { return .escape }
        if slice.elementsEqual("end".utf8) { return .end }
      case UInt8(ascii: "l"):
        if slice.elementsEqual("left".utf8) { return .left }
      case UInt8(ascii: "u"):
        if slice.elementsEqual("up".utf8) { return .up }
      case UInt8(ascii: "h"):
        if slice.elementsEqual("home".utf8) { return .home }
      case UInt8(ascii: "p"):
        if slice.elementsEqual("pageup".utf8) { return .pageUp }
        if slice.elementsEqual("pagedown".utf8) { return .pageDown }
      default:
        break
      }
      return nil
    }
  }

  init(rawValue: UInt16) {
    self.rawValue = rawValue
  }

  init(ascii byte: UInt8, modifiers: KeyAtomModifiers = []) {
    self.rawValue = UInt16(byte & 0x7F) | (UInt16(modifiers.rawValue) << 8)
  }

  init(named: NamedKey, modifiers: KeyAtomModifiers = []) {
    self.rawValue = UInt16(named.rawValue) | (UInt16(modifiers.rawValue) << 8)
  }

  init(base: UInt8, modifiers: KeyAtomModifiers = []) {
    self.rawValue = UInt16(base) | (UInt16(modifiers.rawValue) << 8)
  }

  var isUnmodifiedASCII: Bool { rawValue < 128 }
  var isOverflow: Bool { (rawValue & Self.overflowFlag) != 0 }

  static func < (lhs: KeyAtom, rhs: KeyAtom) -> Bool {
    lhs.rawValue < rhs.rawValue
  }

  /// Parse one canonical atom string slice (no `\u{1F}` separator) without
  /// allocating. Returns nil only for non-ASCII / exotic atoms that need
  /// trie-side overflow interning.
  static func parse(utf8 slice: String.UTF8View.SubSequence) -> KeyAtom? {
    let count = slice.count
    guard count > 0 else { return nil }
    if count == 1 {
      let byte = slice[slice.startIndex]
      return byte < 128 ? KeyAtom(ascii: byte) : nil
    }
    // Canonical `ctrl-<letter/digit>` (6 ASCII bytes, e.g. "ctrl-w", "ctrl-0").
    if count == 6, slice.starts(with: "ctrl-".utf8) {
      let byte = slice[slice.index(slice.startIndex, offsetBy: 5)]
      if Self.isASCIILetterOrDigit(byte) {
        return KeyAtom(ascii: byte, modifiers: .ctrl)
      }
    }
    // Canonical modified chords always emit modifiers in order: cmd, ctrl, alt, shift.
    var mods: KeyAtomModifiers = []
    var cursor = slice.startIndex
    if slice[cursor...].starts(with: "cmd+".utf8) {
      mods.insert(.cmd)
      cursor = slice.index(cursor, offsetBy: 4)
    }
    if slice[cursor...].starts(with: "ctrl+".utf8) {
      mods.insert(.ctrl)
      cursor = slice.index(cursor, offsetBy: 5)
    }
    if slice[cursor...].starts(with: "alt+".utf8) {
      mods.insert(.alt)
      cursor = slice.index(cursor, offsetBy: 4)
    }
    if slice[cursor...].starts(with: "shift+".utf8) {
      mods.insert(.shift)
      cursor = slice.index(cursor, offsetBy: 6)
    }
    if !mods.isEmpty {
      guard cursor < slice.endIndex else { return nil }
      let keyPart = slice[cursor...]
      if keyPart.count == 1 {
        let byte = keyPart[keyPart.startIndex]
        guard byte < 128 else { return nil }
        // Keep raw non-canonical `ctrl+<letter/digit>` distinct from `ctrl-<letter/digit>`.
        if mods == .ctrl, Self.isASCIILetterOrDigit(byte) { return nil }
        return KeyAtom(ascii: byte, modifiers: mods)
      }
      guard let named = NamedKey.parse(utf8: keyPart) else { return nil }
      return KeyAtom(named: named, modifiers: mods)
    }
    // Unmodified named key (`return`, `space`, `escape`, `f1`...`f20`, etc.).
    guard let named = NamedKey.parse(utf8: slice) else { return nil }
    return KeyAtom(named: named)
  }

  static func parse(_ atom: String) -> KeyAtom? {
    parse(utf8: atom.utf8[atom.utf8.startIndex..<atom.utf8.endIndex])
  }

  private static func isASCIILetterOrDigit(_ byte: UInt8) -> Bool {
    (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
      || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
      || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
  }
}

/// Fixed-capacity stack buffer of candidate `KeyAtom`s emitted for one key
/// event, matching `NormalModeInterpreter.eventKeyAtoms` try-order with zero
/// heap allocation for all standard ASCII, named and modified keys.
struct EventKeyAtoms {
  private var a0: KeyAtom = .none
  private var a1: KeyAtom = .none
  private var a2: KeyAtom = .none
  private var a3: KeyAtom = .none
  private(set) var count: Int = 0

  var isEmpty: Bool { count == 0 }

  mutating func append(_ atom: KeyAtom) {
    guard atom != .none else { return }
    if (count > 0 && a0 == atom) || (count > 1 && a1 == atom)
      || (count > 2 && a2 == atom) || (count > 3 && a3 == atom)
    {
      return
    }
    switch count {
    case 0:
      a0 = atom
      count = 1
    case 1:
      a1 = atom
      count = 2
    case 2:
      a2 = atom
      count = 3
    case 3:
      a3 = atom
      count = 4
    default:
      break
    }
  }

  func contains(_ atom: KeyAtom) -> Bool {
    guard atom != .none else { return false }
    if count > 0 && a0 == atom { return true }
    if count > 1 && a1 == atom { return true }
    if count > 2 && a2 == atom { return true }
    if count > 3 && a3 == atom { return true }
    return false
  }

  subscript(index: Int) -> KeyAtom {
    switch index {
    case 0: return a0
    case 1: return a1
    case 2: return a2
    case 3: return a3
    default: return .none
    }
  }

  /// Build the candidate atoms for one keypress in interpreter try-order.
  static func fromEvent(
    keyCode: UInt16,
    independent: NSEvent.ModifierFlags,
    ignoredChar: Character?,
    actualChar: Character?,
    includeEscapeAtom: Bool,
    trie: KeyTrie? = nil
  ) -> EventKeyAtoms {
    var out = EventKeyAtoms()
    let mods = KeyAtomModifiers(modifierFlags: independent)
    let hasControl = mods.contains(.ctrl)
    let hasShift = mods.contains(.shift)
    let hasCmdOrAltOrCtrl = !mods.intersection(.commandControlOption).isEmpty

    let modified = Self.modifiedAtom(
      keyCode: keyCode, mods: mods, ignoredChar: ignoredChar, trie: trie)

    if hasCmdOrAltOrCtrl {
      if let modified {
        out.append(modified)
      } else if hasControl {
        if let ignoredChar, let byte = ignoredChar.asciiValue,
          ignoredChar.isLetter || ignoredChar.isNumber
        {
          out.append(KeyAtom(ascii: byte, modifiers: .ctrl))
        } else if let letter = KeyboardLayout.usANSILetterOrDigit(keyCode),
          let byte = letter.asciiValue
        {
          out.append(KeyAtom(ascii: byte, modifiers: .ctrl))
        }
      }
      if includeEscapeAtom {
        out.append(.escape)
      }
      return out
    }

    if let actualChar {
      if let byte = actualChar.asciiValue {
        out.append(KeyAtom(ascii: byte))
      } else if let trie, let interned = trie.overflowAtoms[String(actualChar)] {
        out.append(interned)
      }
    }
    if hasShift, ignoredChar == "/" {
      out.append(KeyAtom(ascii: UInt8(ascii: "?")))
    }
    if out.isEmpty, let ignoredChar {
      if let byte = ignoredChar.asciiValue {
        out.append(KeyAtom(ascii: byte))
      } else if let trie, let interned = trie.overflowAtoms[String(ignoredChar)] {
        out.append(interned)
      }
    }
    if let modified {
      out.append(modified)
    }
    if let named = KeyAtom.NamedKey(virtualKey: UInt32(keyCode)) {
      out.append(KeyAtom(named: named))
    }
    if includeEscapeAtom {
      out.append(.escape)
    }
    return out
  }

  private static func modifiedAtom(
    keyCode: UInt16,
    mods: KeyAtomModifiers,
    ignoredChar: Character?,
    trie: KeyTrie?
  ) -> KeyAtom? {
    guard !mods.isEmpty else { return nil }
    if mods == .ctrl {
      if let ignoredChar, let byte = ignoredChar.asciiValue,
        ignoredChar.isLetter || ignoredChar.isNumber
      {
        return KeyAtom(ascii: byte, modifiers: .ctrl)
      }
      if let letter = KeyboardLayout.usANSILetterOrDigit(keyCode),
        let byte = letter.asciiValue
      {
        return KeyAtom(ascii: byte, modifiers: .ctrl)
      }
    }
    if mods == .shift, let ignoredChar, ignoredChar.isLetter {
      if let byte = ignoredChar.asciiValue {
        return KeyAtom(ascii: byte, modifiers: .shift)
      }
      if let trie, let interned = trie.overflowAtoms["shift+\(ignoredChar)"] {
        return interned
      }
      return nil
    }
    let base = HotkeySyntax.canonicalKeyBase(virtualKey: UInt32(keyCode))
    guard base != 0xFF else { return nil }
    return KeyAtom(base: base, modifiers: mods)
  }
}

/// Ahead-of-time compiled prefix trie for a mode's `[ModeMapping]`.
///
/// Built once at table load time (`CompiledMappings.init`) and read on every
/// NORMAL/HYPER/LAYER keystroke and which-key query with O(1) transitions:
///   - Unmodified ASCII atoms (`0...127`) index directly into a flat 128-entry
///     lookup pool (`asciiLUT`) per internal node.
///   - Named keys, modified chords and rare overflow atoms binary-search a
///     compact sorted slice in `edges`.
///   - Every node precomputes its sorted `WhichKey` continuations (and mark
///     fallbacks for depth-1 `m`/`'`/`` ` `` nodes when `readsVimKeys` is true).
struct KeyTrie: Equatable {
  static let rootID: TrieNodeID = 0
  static let invalidID: TrieNodeID = -1

  struct Edge: Equatable {
    let atom: KeyAtom
    let child: TrieNodeID
  }

  struct WhichKeyChild: Equatable {
    let atom: KeyAtom
    let atomString: String
    let displayKey: String
    let entry: WhichKey.Entry
    let exactAction: MappingCommand?
    let exactSequence: String
    let isCountSensitive: Bool
    let isRegisterSensitive: Bool
    /// True when this atom can be intercepted at the root by an active count
    /// (`0`) or a count/register lead (`escape`, `ctrl+[`).
    let isInterceptableAtRoot: Bool
  }

  struct Node: Equatable {
    /// Winning mapping at this exact sequence (first-writer-wins).
    var mapping: ModeMapping?
    /// Canonical encoded key string for this node ("" for root).
    var sequence: String
    /// Encoded `pending` string when no count/register precedes this prefix.
    var encodedPendingSequence: String
    /// Number of atoms from root (0 for root).
    var depth: UInt16
    /// Number of winning mappings strictly below this node (`> 0` iff strict prefix).
    var strictDescendantMappings: Int
    /// Total winning mappings in this node's subtree (self + descendants).
    var subtreeMappings: Int
    /// Offset into `KeyTrie.asciiLUT` (128 entries), or `-1` when no unmodified ASCII children.
    var asciiLUTOffset: Int32
    /// Slice in `KeyTrie.edges` (sorted by `atom.rawValue`) for non-ASCII-unmodified children.
    var edgeStart: Int32
    var edgeCount: Int32
    /// 128-bit bitmask of direct unmodified ASCII children.
    var asciiChildMaskLo: UInt64
    var asciiChildMaskHi: UInt64
    /// Final atom of this node's path (`.none` at root), for O(1) `repeatsOnFinalKey`.
    var lastAtom: KeyAtom
    /// Precomputed sorted children for `WhichKey`.
    var whichKeyChildren: [WhichKeyChild]
    /// Precomputed default `[WhichKey.Entry]` (no count/register transformation).
    var precomputedWhichKeyEntries: [WhichKey.Entry]
    /// Precomputed `[WhichKey.Entry]` including built-in mark fallback for
    /// depth-1 `m`/`'`/`` ` `` nodes when `readsVimKeys` is true.
    var precomputedWhichKeyEntriesWithMarkFallback: [WhichKey.Entry]?

    var hasStrictPrefix: Bool { strictDescendantMappings > 0 }

    func hasDirectASCIIChild(_ byte: UInt8) -> Bool {
      guard byte < 128 else { return false }
      let bit = UInt64(1) &<< UInt64(byte & 63)
      return byte < 64 ? (asciiChildMaskLo & bit) != 0 : (asciiChildMaskHi & bit) != 0
    }
  }

  let nodes: [Node]
  let asciiLUT: [TrieNodeID]
  let edges: [Edge]
  let overflowAtoms: [String: KeyAtom]

  init(_ mappings: [ModeMapping] = [], readsVimKeys: Bool = true) {
    struct BuilderNode {
      var mapping: ModeMapping?
      var sequence: String
      var depth: UInt16
      var lastAtom: KeyAtom
      var children: [KeyAtom: (id: Int, atomString: String)] = [:]
      var subtreeMappings: Int = 0
      var strictDescendantMappings: Int = 0
    }

    var builderNodes = [
      BuilderNode(mapping: nil, sequence: "", depth: 0, lastAtom: .none)
    ]
    var overflowAtoms: [String: KeyAtom] = [:]
    var nextOverflowIndex: UInt16 = 0

    func atomFor(_ rawAtom: String) -> KeyAtom {
      if let direct = KeyAtom.parse(rawAtom) { return direct }
      if let existing = overflowAtoms[rawAtom] { return existing }
      let interned = KeyAtom(rawValue: KeyAtom.overflowFlag | nextOverflowIndex)
      nextOverflowIndex &+= 1
      overflowAtoms[rawAtom] = interned
      return interned
    }

    for mapping in mappings {
      let atoms = NormalModeInterpreter.keyAtoms(from: mapping.key)
      guard !atoms.isEmpty else { continue }
      var current = 0
      for (index, atomString) in atoms.enumerated() {
        let atom = atomFor(atomString)
        if let existing = builderNodes[current].children[atom] {
          current = existing.id
        } else {
          let nextID = builderNodes.count
          let seq =
            index == 0
            ? atomString
            : NormalModeInterpreter.appendKeyAtom(builderNodes[current].sequence, atomString)
          builderNodes.append(
            BuilderNode(
              mapping: nil, sequence: seq, depth: UInt16(index + 1), lastAtom: atom))
          builderNodes[current].children[atom] = (nextID, atomString)
          current = nextID
        }
      }
      // First-writer-wins: matches CompiledMappings.byKey precedence.
      if builderNodes[current].mapping == nil {
        builderNodes[current].mapping = mapping
      }
    }

    // Bottom-up pass: compute subtree mapping counts (children always have id > parent).
    for id in stride(from: builderNodes.count - 1, through: 0, by: -1) {
      var descendants = 0
      for (_, child) in builderNodes[id].children {
        descendants += builderNodes[child.id].subtreeMappings
      }
      builderNodes[id].strictDescendantMappings = descendants
      builderNodes[id].subtreeMappings = descendants + (builderNodes[id].mapping != nil ? 1 : 0)
    }

    var flatNodes: [Node] = []
    flatNodes.reserveCapacity(builderNodes.count)
    var asciiLUT: [TrieNodeID] = []
    var edges: [Edge] = []

    let prefixMark = String(NormalModeInterpreter.mappingPrefixMark)
    let gtSequence = NormalModeInterpreter.canonicalizeMappingKey("gt") ?? ""

    for id in 0..<builderNodes.count {
      let b = builderNodes[id]
      var asciiOffset: Int32 = -1
      var maskLo: UInt64 = 0
      var maskHi: UInt64 = 0
      var nonASCIIEdges: [Edge] = []

      for (atom, child) in b.children {
        if atom.isUnmodifiedASCII {
          if asciiOffset == -1 {
            asciiOffset = Int32(asciiLUT.count)
            asciiLUT.append(contentsOf: repeatElement(Self.invalidID, count: 128))
          }
          let byte = Int(atom.rawValue)
          asciiLUT[Int(asciiOffset) + byte] = TrieNodeID(child.id)
          let bit = UInt64(1) &<< UInt64(byte & 63)
          if byte < 64 { maskLo |= bit } else { maskHi |= bit }
        } else {
          nonASCIIEdges.append(Edge(atom: atom, child: TrieNodeID(child.id)))
        }
      }
      nonASCIIEdges.sort { $0.atom < $1.atom }
      let edgeStart = Int32(edges.count)
      let edgeCount = Int32(nonASCIIEdges.count)
      edges.append(contentsOf: nonASCIIEdges)

      // Precompute sorted WhichKey children for this node.
      var wkChildren: [WhichKeyChild] = []
      wkChildren.reserveCapacity(b.children.count)
      for (atom, child) in b.children {
        let childNode = builderNodes[child.id]
        let displayKey = NormalModeDispatcher.displayMappingKey(child.atomString)
        let exactAction = childNode.mapping?.action
        let customLabel = childNode.mapping?.label
        let title: String
        if let customLabel {
          title = customLabel
        } else if let action = exactAction {
          title = WhichKey.title(of: action)
        } else {
          title = "+\(childNode.strictDescendantMappings) more"
        }
        let isCountSensitive =
          customLabel == nil
          && (exactAction.map {
            Self.actionIsCountSensitive($0, sequence: childNode.sequence, gtSequence: gtSequence)
          } ?? false)
        let isRegisterSensitive =
          customLabel == nil && (exactAction.map(Self.actionIsRegisterSensitive) ?? false)
        let isInterceptable =
          child.atomString == "0"
          || child.atomString == NormalModeInterpreter.escapeKeyAtom
          || child.atomString == "ctrl+["
        wkChildren.append(
          WhichKeyChild(
            atom: atom,
            atomString: child.atomString,
            displayKey: displayKey,
            entry: WhichKey.Entry(key: displayKey, title: title),
            exactAction: exactAction,
            exactSequence: childNode.sequence,
            isCountSensitive: isCountSensitive,
            isRegisterSensitive: isRegisterSensitive,
            isInterceptableAtRoot: isInterceptable))
      }
      wkChildren.sort { WhichKey.keyOrder($0.entry, $1.entry) }
      let precomputedEntries = wkChildren.map(\.entry)

      var withMarkFallback: [WhichKey.Entry]? = nil
      if readsVimKeys, b.depth == 1,
        b.sequence == "m" || b.sequence == "'" || b.sequence == "`"
      {
        let fallbackTable =
          b.sequence == "m"
          ? WhichKeyStaticTables.markSetEntries
          : WhichKeyStaticTables.markJumpEntries
        let implicit = fallbackTable.filter { entry in
          guard let byte = entry.key.utf8.first, entry.key.utf8.count == 1, byte < 128 else {
            return true
          }
          let bit = UInt64(1) &<< UInt64(byte & 63)
          let hasChild = byte < 64 ? (maskLo & bit) != 0 : (maskHi & bit) != 0
          return !hasChild
        }
        withMarkFallback = precomputedEntries + implicit
      }

      let encodedPending: String
      if b.sequence.first == "\"" || b.sequence.first?.isNumber == true {
        encodedPending = prefixMark + b.sequence
      } else {
        encodedPending = b.sequence
      }

      flatNodes.append(
        Node(
          mapping: b.mapping,
          sequence: b.sequence,
          encodedPendingSequence: encodedPending,
          depth: b.depth,
          strictDescendantMappings: b.strictDescendantMappings,
          subtreeMappings: b.subtreeMappings,
          asciiLUTOffset: asciiOffset,
          edgeStart: edgeStart,
          edgeCount: edgeCount,
          asciiChildMaskLo: maskLo,
          asciiChildMaskHi: maskHi,
          lastAtom: b.lastAtom,
          whichKeyChildren: wkChildren,
          precomputedWhichKeyEntries: precomputedEntries,
          precomputedWhichKeyEntriesWithMarkFallback: withMarkFallback))
    }

    self.nodes = flatNodes
    self.asciiLUT = asciiLUT
    self.edges = edges
    self.overflowAtoms = overflowAtoms
  }

  /// O(1) transition from `nodeID` on `atom`, or `invalidID` if unmapped.
  @inline(__always)
  func step(from nodeID: TrieNodeID, atom: KeyAtom) -> TrieNodeID {
    guard nodeID >= 0, Int(nodeID) < nodes.count, atom != .none else { return Self.invalidID }
    let node = nodes[Int(nodeID)]
    if atom.isUnmodifiedASCII {
      let offset = node.asciiLUTOffset
      guard offset >= 0 else { return Self.invalidID }
      return asciiLUT[Int(offset) + Int(atom.rawValue)]
    }
    let count = Int(node.edgeCount)
    guard count > 0 else { return Self.invalidID }
    let start = Int(node.edgeStart)
    if count <= 8 {
      for idx in start..<(start + count) {
        let edge = edges[idx]
        if edge.atom == atom { return edge.child }
        if edge.atom > atom { return Self.invalidID }
      }
      return Self.invalidID
    }
    var lo = start
    var hi = start + count - 1
    while lo <= hi {
      let mid = (lo + hi) >> 1
      let edge = edges[mid]
      if edge.atom == atom { return edge.child }
      if edge.atom < atom {
        lo = mid + 1
      } else {
        hi = mid - 1
      }
    }
    return Self.invalidID
  }

  /// Walk an encoded canonical key sequence (`\u{1F}`-separated atoms) from
  /// root without allocating temporary `[String]` arrays.
  func nodeID(forEncodedSequence sequence: String) -> TrieNodeID {
    guard !sequence.isEmpty else { return Self.rootID }
    let utf8 = sequence.utf8
    // Common single-byte ASCII fast path ("g", "j", "[", "]", "'", "m").
    if utf8.count == 1 {
      let byte = utf8[utf8.startIndex]
      if byte < 128 {
        return step(from: Self.rootID, atom: KeyAtom(ascii: byte))
      }
    }
    let sep: UInt8 = 0x1F  // NormalModeInterpreter.keyAtomSeparator
    var current = Self.rootID
    var sliceStart = utf8.startIndex
    var idx = sliceStart
    while true {
      let atEnd = idx == utf8.endIndex
      if atEnd || utf8[idx] == sep {
        let slice = utf8[sliceStart..<idx]
        let atom: KeyAtom
        if let direct = KeyAtom.parse(utf8: slice) {
          atom = direct
        } else if !overflowAtoms.isEmpty,
          let interned = overflowAtoms[String(sequence[sliceStart..<idx])]
        {
          atom = interned
        } else {
          return Self.invalidID
        }
        current = step(from: current, atom: atom)
        if current == Self.invalidID || atEnd { return current }
        idx = utf8.index(after: idx)
        sliceStart = idx
      } else {
        idx = utf8.index(after: idx)
      }
    }
  }

  func node(forEncodedSequence sequence: String) -> Node? {
    let id = nodeID(forEncodedSequence: sequence)
    guard id != Self.invalidID else { return nil }
    return nodes[Int(id)]
  }

  func mapping(for sequence: String) -> ModeMapping? {
    let id = nodeID(forEncodedSequence: sequence)
    guard id != Self.invalidID else { return nil }
    return nodes[Int(id)].mapping
  }

  func hasStrictPrefix(_ sequence: String) -> Bool {
    let id = nodeID(forEncodedSequence: sequence)
    guard id != Self.invalidID else { return false }
    return nodes[Int(id)].hasStrictPrefix
  }

  private static func actionIsCountSensitive(
    _ action: MappingCommand, sequence: String, gtSequence: String
  ) -> Bool {
    guard case .flashCommand(let command) = action else { return false }
    switch command {
    case .tabNext:
      return sequence == gtSequence
    case .cursor(.motion(let motion)):
      switch motion {
      case .firstLine, .lastLine, .matchingBracket: return true
      default: return false
      }
    case .mouseScreens(let request):
      return request.pick == .labels
    case .macro(.repeatLast(count: nil)):
      return true
    default:
      return false
    }
  }

  private static func actionIsRegisterSensitive(_ action: MappingCommand) -> Bool {
    guard case .flashCommand(let command) = action else { return false }
    switch command {
    case .yankSelection, .paste:
      return true
    case .selection(let selection, _):
      return selection.takesRegister
    case .textEdit(let action, _):
      return action.takesRegister
    case .textOperator(let request):
      return request.op.takesRegister
    default:
      return false
    }
  }
}

/// Typed pending input state replacing hot-path sentinel-string encode/decode
/// in `NormalModeInterpreter`. Carries the active `TrieNodeID` directly so
/// multi-key sequences advance in O(1) without reparsing prefixes.
enum PendingInput: Equatable {
  case empty
  case sequence(
    leadingCount: Int? = nil,
    register: Character? = nil,
    count: Int? = nil,
    node: TrieNodeID = KeyTrie.rootID,
    unmatchedPrefix: String? = nil)
  case awaitingRegister(leadingCount: Int? = nil)
  case awaitingMark(operation: Character)
  case awaitingMacro(operation: Character, count: Int? = nil)
  case awaitingCharacter(kind: CharacterSearchKind, count: Int)
  case awaitingReplace(inVisual: Bool, count: Int)
  case awaitingOperator(
    op: TextOperator,
    register: Character? = nil,
    count: Int? = nil,
    motionCount: Int? = nil,
    stage: OperatorPendingStage = .base)

  var isEmpty: Bool { self == .empty }

  /// Whether the next key alone completes or breaks this state (a half-typed
  /// sequence, mark, macro, register name, character search, replace char or
  /// Vim operator-pending) rather than decorating the next command with a
  /// count or named register.
  var readsNextKey: Bool {
    switch self {
    case .empty:
      return false
    case .awaitingRegister, .awaitingMark, .awaitingMacro, .awaitingCharacter, .awaitingReplace,
      .awaitingOperator:
      return true
    case .sequence(_, _, _, let node, let unmatchedPrefix):
      return node != KeyTrie.rootID || unmatchedPrefix != nil
    }
  }

  var typedCount: Int? {
    switch self {
    case .sequence(let leadingCount, _, let count, _, _):
      guard leadingCount != nil || count != nil else { return nil }
      return RepeatCount.clamp((leadingCount ?? 1) * (count ?? 1))
    case .awaitingRegister(let leadingCount):
      return leadingCount.map(RepeatCount.clamp)
    case .awaitingMacro(_, let count):
      return count.map(RepeatCount.clamp)
    case .awaitingCharacter(_, let count), .awaitingReplace(_, let count):
      return RepeatCount.clamp(count)
    case .awaitingOperator(_, _, let count, let motionCount, _):
      guard count != nil || motionCount != nil else { return nil }
      return RepeatCount.clamp((count ?? 1) * (motionCount ?? 1))
    case .empty, .awaitingMark:
      return nil
    }
  }

  var repeatCount: Int { typedCount ?? 1 }

  /// What is shown as typed before the mapping prefix (`3"a2`, `"`).
  var leadDisplay: String {
    switch self {
    case .empty, .awaitingMark, .awaitingMacro, .awaitingCharacter, .awaitingReplace,
      .awaitingOperator:
      return ""
    case .awaitingRegister(let leadingCount):
      return (leadingCount.map(String.init) ?? "") + "\""
    case .sequence(let leadingCount, let register, let count, _, _):
      var lead = leadingCount.map(String.init) ?? ""
      if let register { lead += "\"" + String(register) }
      if let count { lead += String(count) }
      return lead
    }
  }

  func prefixString(in trie: KeyTrie) -> String {
    switch self {
    case .sequence(_, _, _, let node, let unmatchedPrefix):
      if let unmatchedPrefix { return unmatchedPrefix }
      guard node != KeyTrie.rootID, node >= 0, Int(node) < trie.nodes.count else { return "" }
      return trie.nodes[Int(node)].sequence
    default:
      return ""
    }
  }

  /// Cold string projection into the legacy `pending: String` representation
  /// for external callers, logs and tests.
  func encoded(in trie: KeyTrie) -> String {
    switch self {
    case .empty:
      return ""
    case .awaitingMark(let op):
      return String(NormalModeInterpreter.markPendingMark) + String(op)
    case .awaitingMacro(let op, let count):
      return String(NormalModeInterpreter.macroPendingMark) + String(op)
        + (count.map(String.init) ?? "")
    case .awaitingCharacter(let kind, let count):
      return String(NormalModeInterpreter.characterPendingMark) + kind.pendingCode + String(count)
    case .awaitingReplace(let inVisual, let count):
      return String(NormalModeInterpreter.replacePendingMark) + (inVisual ? "v" : "n")
        + String(count)
    case .awaitingOperator(let op, let register, let count, let motionCount, let stage):
      let reg = register.map(String.init) ?? "\u{1F}"
      let c1 = count.map(String.init) ?? ""
      let c2 = motionCount.map(String.init) ?? ""
      return String(NormalModeInterpreter.operatorPendingMark) + String(op.pendingCode)
        + stage.code + reg + c1 + ":" + c2
    case .awaitingRegister(let leadingCount):
      let leadingPart =
        leadingCount.map {
          String(NormalModeInterpreter.leadingCountMark) + String($0)
        } ?? ""
      return leadingPart + "\""
    case .sequence(let leadingCount, let register, let count, let node, let unmatchedPrefix):
      if leadingCount == nil, register == nil, count == nil {
        if let unmatchedPrefix {
          return unmatchedPrefix.first == "\"" || unmatchedPrefix.first?.isNumber == true
            ? String(NormalModeInterpreter.mappingPrefixMark) + unmatchedPrefix
            : unmatchedPrefix
        }
        guard node != KeyTrie.rootID, node >= 0, Int(node) < trie.nodes.count else { return "" }
        return trie.nodes[Int(node)].encodedPendingSequence
      }
      let leadingPart =
        leadingCount.map {
          String(NormalModeInterpreter.leadingCountMark) + String($0)
        } ?? ""
      let registerPart = register.map { "\"" + String($0) } ?? ""
      let countPart = count.map(String.init) ?? ""
      let prefixPart: String
      if let unmatchedPrefix {
        prefixPart =
          unmatchedPrefix.first == "\"" || unmatchedPrefix.first?.isNumber == true
          ? String(NormalModeInterpreter.mappingPrefixMark) + unmatchedPrefix
          : unmatchedPrefix
      } else if node != KeyTrie.rootID, node >= 0, Int(node) < trie.nodes.count {
        prefixPart = trie.nodes[Int(node)].encodedPendingSequence
      } else {
        prefixPart = ""
      }
      return "\(leadingPart)\(registerPart)\(countPart)\(prefixPart)"
    }
  }

  /// Decode an external `pending: String` into `PendingInput`, resolving any
  /// mapping prefix straight to its `TrieNodeID`.
  static func decode(_ pending: String, in trie: KeyTrie) -> PendingInput {
    guard !pending.isEmpty else { return .empty }
    let utf8 = pending.utf8
    let firstByte = utf8[utf8.startIndex]

    // Fast path: plain mapping prefix (no sentinel mark, quote, or leading digit).
    if firstByte >= 0x20, firstByte < 128,
      firstByte != UInt8(ascii: "\""),
      !(firstByte >= UInt8(ascii: "0") && firstByte <= UInt8(ascii: "9"))
    {
      let nodeID = trie.nodeID(forEncodedSequence: pending)
      return .sequence(
        node: nodeID,
        unmatchedPrefix: nodeID == KeyTrie.invalidID ? pending : nil)
    }

    if firstByte == 0x11 {  // macroPendingMark
      guard let op = pending.dropFirst().first else { return .empty }
      let count = Int(pending.dropFirst(2))
      return .awaitingMacro(operation: op, count: count)
    }
    if firstByte == 0x12 {  // markPendingMark
      guard let op = pending.dropFirst().first else { return .empty }
      return .awaitingMark(operation: op)
    }
    if firstByte == 0x13 {  // characterPendingMark
      let rest = pending.dropFirst()
      guard let code = rest.first, let kind = CharacterSearchKind(pendingCode: code) else {
        return .empty
      }
      let count = Int(rest.dropFirst()) ?? 1
      return .awaitingCharacter(kind: kind, count: count)
    }
    if firstByte == 0x16 {  // replacePendingMark
      let rest = pending.dropFirst()
      guard let modeChar = rest.first, modeChar == "v" || modeChar == "n" else { return .empty }
      let count = Int(rest.dropFirst()) ?? 1
      return .awaitingReplace(inVisual: modeChar == "v", count: count)
    }
    if firstByte == 0x17 {  // operatorPendingMark
      var rest = pending.dropFirst()
      guard let opChar = rest.first, let op = TextOperator(pendingCode: opChar) else {
        return .empty
      }
      rest = rest.dropFirst()
      guard let stageChar = rest.first, let stage = OperatorPendingStage(code: stageChar) else {
        return .empty
      }
      rest = rest.dropFirst()
      guard let regChar = rest.first else { return .empty }
      let register: Character? = regChar == "\u{1F}" ? nil : regChar
      let counts = rest.dropFirst().split(separator: ":", omittingEmptySubsequences: false)
      guard counts.count == 2 else { return .empty }
      let count = counts[0].isEmpty ? nil : Int(counts[0]).map { min($0, RepeatCount.max) }
      let motionCount = counts[1].isEmpty ? nil : Int(counts[1]).map { min($0, RepeatCount.max) }
      return .awaitingOperator(
        op: op, register: register, count: count, motionCount: motionCount, stage: stage)
    }

    var rest = Substring(pending)
    var leadingCount: Int? = nil
    if rest.first == NormalModeInterpreter.leadingCountMark {
      let digits = rest.dropFirst().prefix { $0.isASCII && $0.isNumber }
      leadingCount = Int(digits).map { min($0, RepeatCount.max) }
      rest = rest.dropFirst(1 + digits.count)
    }
    var register: Character? = nil
    if rest.first == "\"" {
      let afterQuote = rest.dropFirst()
      if let name = afterQuote.first {
        register = name
        rest = afterQuote.dropFirst()
      } else {
        return .awaitingRegister(leadingCount: leadingCount)
      }
    }
    let digitPrefix = rest.prefix { ch in
      guard let value = ch.wholeNumberValue else { return false }
      return value >= 0 && value <= 9
    }
    let encodedPrefix = rest.dropFirst(digitPrefix.count)
    let prefixSub =
      encodedPrefix.first == NormalModeInterpreter.mappingPrefixMark
      ? encodedPrefix.dropFirst() : encodedPrefix
    let count = digitPrefix.isEmpty ? nil : Int(digitPrefix).map { min($0, RepeatCount.max) }

    if prefixSub.isEmpty {
      if leadingCount == nil && register == nil && count == nil { return .empty }
      return .sequence(
        leadingCount: leadingCount, register: register, count: count, node: KeyTrie.rootID)
    }
    let prefixStr = String(prefixSub)
    let nodeID = trie.nodeID(forEncodedSequence: prefixStr)
    return .sequence(
      leadingCount: leadingCount,
      register: register,
      count: count,
      node: nodeID,
      unmatchedPrefix: nodeID == KeyTrie.invalidID ? prefixStr : nil)
  }
}

/// Static precomputed continuation tables for built-in Vim selectors (marks,
/// macros, registers), eliminating the 95× `interpret()` scan per which-key open.
enum WhichKeyStaticTables {
  static let markSetBuiltIns: [NormalModeInterpreter.BuiltInContinuation] = buildMark(
    operation: "m")
  static let markJumpBuiltIns: [NormalModeInterpreter.BuiltInContinuation] = buildMark(
    operation: "'")
  static let macroRecordBuiltIns: [NormalModeInterpreter.BuiltInContinuation] = buildMacroRecord()
  static let macroPlayBuiltIns: [NormalModeInterpreter.BuiltInContinuation] = buildMacroPlay()
  static let registerBuiltIns: [NormalModeInterpreter.BuiltInContinuation] = buildRegister()

  static let markSetEntries: [WhichKey.Entry] = makeEntries(markSetBuiltIns)
  static let markJumpEntries: [WhichKey.Entry] = makeEntries(markJumpBuiltIns)
  static let macroRecordEntries: [WhichKey.Entry] = makeEntries(macroRecordBuiltIns)
  static let macroPlayEntries: [WhichKey.Entry] = makeEntries(macroPlayBuiltIns)
  static let registerEntries: [WhichKey.Entry] = makeEntries(registerBuiltIns)

  private static func buildMark(operation: String) -> [NormalModeInterpreter.BuiltInContinuation] {
    (32...126).compactMap { code in
      let ch = Character(UnicodeScalar(code)!)
      guard let action = NormalModeInterpreter.markAction(operation: operation, name: ch) else {
        return nil
      }
      return NormalModeInterpreter.BuiltInContinuation(key: String(ch), action: action)
    }
  }

  private static func buildMacroRecord() -> [NormalModeInterpreter.BuiltInContinuation] {
    (32...126).compactMap { code in
      let key = String(UnicodeScalar(code)!)
      guard let register = MacroCommand.recordingRegister(key) else { return nil }
      return NormalModeInterpreter.BuiltInContinuation(
        key: key, action: .flashCommand(.macro(.record(register: register))))
    }
  }

  private static func buildMacroPlay() -> [NormalModeInterpreter.BuiltInContinuation] {
    (32...126).compactMap { code in
      let key = String(UnicodeScalar(code)!)
      if key == "@" {
        return NormalModeInterpreter.BuiltInContinuation(
          key: key, action: .flashCommand(.macro(.play(register: nil))))
      }
      guard let register = MacroCommand.playRegister(key) else { return nil }
      return NormalModeInterpreter.BuiltInContinuation(
        key: key, action: .flashCommand(.macro(.play(register: register))))
    }
  }

  private static func buildRegister() -> [NormalModeInterpreter.BuiltInContinuation] {
    (32...126).compactMap { code in
      let ch = Character(UnicodeScalar(code)!)
      guard NormalModeInterpreter.isRegisterNameChar(ch) else { return nil }
      return NormalModeInterpreter.BuiltInContinuation(key: String(ch), action: nil)
    }
  }

  private static func makeEntries(
    _ items: [NormalModeInterpreter.BuiltInContinuation]
  ) -> [WhichKey.Entry] {
    items.map {
      WhichKey.Entry(
        key: $0.key,
        title: $0.action.map(WhichKey.title(of:)) ?? "register " + $0.key)
    }.sorted(by: WhichKey.keyOrder)
  }
}

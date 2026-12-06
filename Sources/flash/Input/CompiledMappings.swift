import CoreGraphics
import Foundation

/// Precomputed view of a mode's `[ModeMapping]` for O(1) interpret-time
/// lookup. Built once at config load (or test setup); read on every
/// keystroke.
///
/// - `trie` compiles all sequences into a packed `KeyTrie` with 128-entry
///   unmodified ASCII lookup tables, sorted chord edge slices, and
///   precomputed per-node `WhichKey` continuations.
/// - `ordered` preserves the source order for help/mapping listings.
struct CompiledMappings: Equatable {
  let ordered: [ModeMapping]
  let trie: KeyTrie
  private let physicalAtomsBySignature: [UInt64: Set<String>]
  private let physicalPackedAtomsBySignature: [UInt64: [KeyAtom]]
  private let appCancelBitset: MappingChordBitset
  /// Whether the interpreter reads NORMAL's vim keys here while no mapping
  /// takes them: `q` and `@` for macros, `m`, `'` and `` ` `` for marks.
  /// A layer reads only its own keys.
  let readsVimKeys: Bool
  /// Whether an unmapped `q` stops a macro recording here: wherever the vim
  /// keys are read, and in VISUAL, which reads no other.
  let stopsRecording: Bool

  init(
    _ mappings: [ModeMapping] = [], readsVimKeys: Bool = true, stopsRecording: Bool? = nil
  ) {
    self.readsVimKeys = readsVimKeys
    self.stopsRecording = stopsRecording ?? readsVimKeys
    self.ordered = mappings
    let trie = KeyTrie(mappings, readsVimKeys: readsVimKeys)
    self.trie = trie

    var physicalAtomsBySignature: [UInt64: Set<String>] = [:]
    var physicalPackedAtomsBySignature: [UInt64: [KeyAtom]] = [:]
    for mapping in mappings {
      let atoms = NormalModeInterpreter.keyAtoms(from: mapping.key)
      for atom in atoms {
        guard let signature = Self.physicalSignature(for: atom) else { continue }
        let inserted = physicalAtomsBySignature[signature, default: []].insert(atom).inserted
        if inserted {
          let packed = KeyAtom.parse(atom) ?? trie.overflowAtoms[atom] ?? .none
          if packed != .none {
            physicalPackedAtomsBySignature[signature, default: []].append(packed)
          }
        }
      }
    }

    var cancelBitset = MappingChordBitset()
    for (signature, atoms) in physicalAtomsBySignature {
      if atoms.contains(where: { trie.mapping(for: $0)?.action == .flashCommand(.appCancel) }) {
        let vk = UInt32(signature & 0xFFFF_FFFF)
        let mods = UInt32(signature >> 32)
        cancelBitset.insert(
          virtualKey: vk,
          modifierNibble: MappingChordBitset.modifierNibble(fromCarbon: mods))
      }
    }

    self.physicalAtomsBySignature = physicalAtomsBySignature
    self.physicalPackedAtomsBySignature = physicalPackedAtomsBySignature
    self.appCancelBitset = cancelBitset
  }

  static func == (lhs: CompiledMappings, rhs: CompiledMappings) -> Bool {
    lhs.readsVimKeys == rhs.readsVimKeys
      && lhs.stopsRecording == rhs.stopsRecording
      && lhs.ordered == rhs.ordered
  }

  func mapping(for key: String) -> ModeMapping? { trie.mapping(for: key) }

  func hasStrictPrefix(_ sequence: String) -> Bool {
    trie.hasStrictPrefix(sequence)
  }

  func physicalKeyAtoms(virtualKey: UInt32, cgFlags: CGEventFlags) -> Set<String> {
    physicalAtomsBySignature[
      Self.signature(
        virtualKey: virtualKey,
        modifiers: MappingsCoordinator.carbonModifiers(fromCG: cgFlags))
    ] ?? []
  }

  func physicalPackedAtoms(virtualKey: UInt32, cgFlags: CGEventFlags) -> [KeyAtom] {
    physicalPackedAtomsBySignature[
      Self.signature(
        virtualKey: virtualKey,
        modifiers: MappingsCoordinator.carbonModifiers(fromCG: cgFlags))
    ] ?? []
  }

  /// O(1) bitset test for `NormalModeInterpreter.passesToNativeSurface`.
  func physicalKeyMapsToAppCancel(virtualKey: UInt32, cgFlags: CGEventFlags) -> Bool {
    let unified = HotkeySyntax.unifiedVirtualKey(virtualKey)
    if unified < 128 {
      return appCancelBitset.contains(
        virtualKey: unified,
        modifierNibble: MappingChordBitset.modifierNibble(fromCG: cgFlags))
    }
    guard appCancelBitset.hasOverflowKeys else { return false }
    return physicalKeyAtoms(virtualKey: unified, cgFlags: cgFlags).contains {
      mapping(for: $0)?.action == .flashCommand(.appCancel)
    }
  }

  /// Aliases for the same physical chord share precedence during terminal
  /// default inheritance, just as they share a native hotkey registration.
  static func physicalIdentity(for key: String) -> String {
    NormalModeInterpreter.keyAtoms(from: key).map { atom in
      physicalSignature(for: atom).map { "key:\($0)" } ?? "text:\(atom)"
    }.joined(separator: String(NormalModeInterpreter.keyAtomSeparator))
  }

  private static func physicalSignature(for atom: String) -> UInt64? {
    let hotkey: String
    if atom.hasPrefix("ctrl-"), !atom.contains("+") {
      hotkey = "ctrl+" + String(atom.dropFirst("ctrl-".count))
    } else if atom.count == 1, let character = atom.first,
      let base = shiftedPunctuationBase[character]
    {
      hotkey = "shift+\(base)"
    } else if atom.count == 1, let character = atom.first, character.isUppercase {
      hotkey = "shift+\(String(character).lowercased())"
    } else {
      hotkey = atom
    }
    guard let parsed = HotkeySyntax.parse(hotkey: hotkey) else { return nil }
    return signature(virtualKey: parsed.virtualKey, modifiers: parsed.modifiers)
  }

  private static func signature(virtualKey: UInt32, modifiers: UInt32) -> UInt64 {
    (UInt64(modifiers) << 32) | UInt64(virtualKey)
  }

  private static let shiftedPunctuationBase: [Character: Character] = [
    "~": "`", "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6",
    "&": "7", "*": "8", "(": "9", ")": "0", "_": "-", "+": "=", "{": "[",
    "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/",
  ]

}

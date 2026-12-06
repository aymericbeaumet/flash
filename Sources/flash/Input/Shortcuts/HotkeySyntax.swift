import Carbon.HIToolbox
import Foundation

/// Parses Flash's TOML hotkey syntax. Modifiers and the key are
/// joined by `+`. The LAST token is the key; everything before it
/// is a modifier.
///
///     "cmd+ctrl+a"       -> cmd + ctrl + A
///     "cmd+shift+ctrl+r" -> cmd + shift + ctrl + R
///     "cmd+return"       -> cmd + Return
///
/// Modifiers (case-insensitive): `cmd`/`command`, `shift`,
/// `alt`/`opt`/`option`, `ctrl`/`control`.
///
/// Keys: a-z, 0-9, ANSI punctuation single characters, or one of
/// the named keys (return, tab, space, escape, delete, arrows,
/// home/end, pageup/down, f1-f20). `0xNN` accepts a raw virtual-key
/// for keys without a name.
struct ParsedHotkey: Hashable {
  let modifiers: UInt32  // Carbon modifier flags
  let virtualKey: UInt32  // Carbon virtual key code

  var keyCode: CGKeyCode { CGKeyCode(virtualKey) }

  /// The Carbon modifiers as the `CGEventFlags` the key synthesizer consumes.
  var eventFlags: CGEventFlags {
    var flags: CGEventFlags = []
    if modifiers & UInt32(cmdKey) != 0 { flags.insert(.maskCommand) }
    if modifiers & UInt32(shiftKey) != 0 { flags.insert(.maskShift) }
    if modifiers & UInt32(optionKey) != 0 { flags.insert(.maskAlternate) }
    if modifiers & UInt32(controlKey) != 0 { flags.insert(.maskControl) }
    return flags
  }
}

enum HotkeySyntax {

  /// Parse the LHS of a native modified-key mapping. Returns nil for empty
  /// input or unrecognised keys.
  static func parse(hotkey: String) -> ParsedHotkey? {
    let trimmed = hotkey.trimmingCharacters(in: .whitespaces)
    let tokens = trimmed.split(separator: "+", omittingEmptySubsequences: true)
      .map { $0.trimmingCharacters(in: .whitespaces) }
    guard tokens.count >= 1 else { return nil }
    guard let key = parseKey(tokens.last!) else { return nil }
    let mods = parseModifiers(tokens.dropLast())
    return ParsedHotkey(modifiers: mods, virtualKey: key)
  }

  static func parseModifiers<S: Sequence>(_ tokens: S) -> UInt32
  where S.Element == String {
    // Modifier spellings live in one place (`KeyModifier`). Unknown tokens are
    // dropped here; the registration then fails on the incomplete chord and the
    // caller logs the bad source line.
    var flags: UInt32 = 0
    for raw in tokens {
      if let modifier = KeyModifier(token: raw) { flags |= modifier.carbonFlag }
    }
    return flags
  }

  static func parseKey(_ s: String) -> UInt32? {
    switch s.lowercased() {
    case "return", "enter": return UInt32(kVK_Return)
    case "tab": return UInt32(kVK_Tab)
    case "space": return UInt32(kVK_Space)
    case "delete", "backspace": return UInt32(kVK_Delete)
    case "delete_forward", "forward_delete": return UInt32(kVK_ForwardDelete)
    case "escape", "esc": return UInt32(kVK_Escape)
    case "left": return UInt32(kVK_LeftArrow)
    case "right": return UInt32(kVK_RightArrow)
    case "up": return UInt32(kVK_UpArrow)
    case "down": return UInt32(kVK_DownArrow)
    case "home": return UInt32(kVK_Home)
    case "end": return UInt32(kVK_End)
    case "pageup", "page_up": return UInt32(kVK_PageUp)
    case "pagedown", "page_down": return UInt32(kVK_PageDown)
    case "leftbrace": return UInt32(kVK_ANSI_LeftBracket)
    case "rightbrace": return UInt32(kVK_ANSI_RightBracket)
    default: break
    }
    if let index = functionKeyNames.firstIndex(of: s.lowercased()) {
      return UInt32(functionKeyCodes[index])
    }
    if s.count == 1, let ch = s.first {
      return Self.charToVirtualKey[Character(ch.lowercased())]
    }
    if s.hasPrefix("0x"), let raw = UInt32(s.dropFirst(2), radix: 16) {
      return raw
    }
    return nil
  }

  /// The one virtual key a mapping sees for keys that are the same key to
  /// it: keypad Enter is Return.
  static func unifiedVirtualKey(_ virtualKey: UInt32) -> UInt32 {
    virtualKey == UInt32(kVK_ANSI_KeypadEnter) ? UInt32(kVK_Return) : virtualKey
  }

  /// Fast single-compare check for physical Escape, avoiding any table scan.
  static func isEscapeKey(virtualKey: UInt32) -> Bool {
    Int(virtualKey) == kVK_Escape
  }

  /// `canonicalKeyName` for the named (non-typeable) keys only; nil for a
  /// typeable key, whose atom is the character the layout produces, never a
  /// US-ANSI position. O(1) lookup via a 128-entry static table.
  static func namedKeyAtom(virtualKey: UInt32) -> String? {
    guard virtualKey < 128 else { return nil }
    return namedKeyNamesTable[Int(virtualKey)]
  }

  /// Packed `KeyAtom.NamedKey` raw value (`128...161`) for `virtualKey`, or
  /// `0xFF` for a typeable/unknown key. Unifies keypad Enter to Return.
  static func namedKeyRaw(virtualKey: UInt32) -> UInt8 {
    guard virtualKey < 128 else { return 0xFF }
    return namedKeyRawTable[Int(virtualKey)]
  }

  /// Packed `KeyAtom` base (`0...127` ASCII byte or `128...161` named key) for
  /// `virtualKey`, or `0xFF` when unnamed. Matches `canonicalKeyName`.
  static func canonicalKeyBase(virtualKey: UInt32) -> UInt8 {
    guard virtualKey < 128 else { return 0xFF }
    return canonicalKeyBaseTable[Int(virtualKey)]
  }

  /// The function keys F1–F20, as a mapping names them (`<f12>`).
  static let functionKeyNames = (1...20).map { "f\($0)" }

  /// The virtual key of each of `functionKeyNames`, in the same order.
  /// Carbon's codes do not follow the numbers past F12.
  private static let functionKeyCodes = [
    kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
    kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
  ]

  /// Precomputed 128-entry LUT for `namedKeyAtom(virtualKey:)` (includes keypad Enter -> "return").
  private static let namedKeyNamesTable: [String?] = {
    var table = [String?](repeating: nil, count: 128)
    let fixed: [(Int, String)] = [
      (kVK_Return, "return"),
      (kVK_ANSI_KeypadEnter, "return"),
      (kVK_Tab, "tab"),
      (kVK_Space, "space"),
      (kVK_Delete, "delete"),
      (kVK_ForwardDelete, "delete_forward"),
      (kVK_Escape, "escape"),
      (kVK_LeftArrow, "left"),
      (kVK_RightArrow, "right"),
      (kVK_UpArrow, "up"),
      (kVK_DownArrow, "down"),
      (kVK_Home, "home"),
      (kVK_End, "end"),
      (kVK_PageUp, "pageup"),
      (kVK_PageDown, "pagedown"),
    ]
    for (code, name) in fixed where code < 128 { table[code] = name }
    for (index, code) in functionKeyCodes.enumerated() where code < 128 {
      table[code] = functionKeyNames[index]
    }
    return table
  }()

  /// Precomputed 128-entry LUT for `canonicalKeyName(virtualKey:)`.
  private static let canonicalKeyNamesTable: [String?] = {
    var table = [String?](repeating: nil, count: 128)
    for (code, ch) in virtualKeyToCanonicalCharacter where Int(code) < 128 {
      table[Int(code)] = String(ch)
    }
    for code in 0..<128 where code != kVK_ANSI_KeypadEnter {
      if let named = namedKeyNamesTable[code] { table[code] = named }
    }
    return table
  }()

  /// Precomputed 128-entry LUT mapping virtual key codes to `KeyAtom.NamedKey.rawValue`
  /// (`128...161`), or `0xFF` when not a named key.
  private static let namedKeyRawTable: [UInt8] = {
    var table = [UInt8](repeating: 0xFF, count: 128)
    let fixed: [(Int, UInt8)] = [
      (kVK_Return, KeyAtom.NamedKey.returnKey.rawValue),
      (kVK_ANSI_KeypadEnter, KeyAtom.NamedKey.returnKey.rawValue),
      (kVK_Tab, KeyAtom.NamedKey.tab.rawValue),
      (kVK_Space, KeyAtom.NamedKey.space.rawValue),
      (kVK_Delete, KeyAtom.NamedKey.delete.rawValue),
      (kVK_ForwardDelete, KeyAtom.NamedKey.deleteForward.rawValue),
      (kVK_Escape, KeyAtom.NamedKey.escape.rawValue),
      (kVK_LeftArrow, KeyAtom.NamedKey.left.rawValue),
      (kVK_RightArrow, KeyAtom.NamedKey.right.rawValue),
      (kVK_UpArrow, KeyAtom.NamedKey.up.rawValue),
      (kVK_DownArrow, KeyAtom.NamedKey.down.rawValue),
      (kVK_Home, KeyAtom.NamedKey.home.rawValue),
      (kVK_End, KeyAtom.NamedKey.end.rawValue),
      (kVK_PageUp, KeyAtom.NamedKey.pageUp.rawValue),
      (kVK_PageDown, KeyAtom.NamedKey.pageDown.rawValue),
    ]
    for (code, raw) in fixed where code < 128 { table[code] = raw }
    for (index, code) in functionKeyCodes.enumerated() where code < 128 {
      table[code] = KeyAtom.NamedKey.f1.rawValue + UInt8(index)
    }
    return table
  }()

  /// Precomputed 128-entry LUT mapping virtual key codes to packed `KeyAtom`
  /// base bytes (`0...127` ASCII or `128...161` named key), or `0xFF`.
  private static let canonicalKeyBaseTable: [UInt8] = {
    var table = [UInt8](repeating: 0xFF, count: 128)
    for (code, ch) in virtualKeyToCanonicalCharacter where Int(code) < 128 {
      if let ascii = ch.asciiValue { table[Int(code)] = ascii }
    }
    for code in 0..<128 where code != kVK_ANSI_KeypadEnter {
      let named = namedKeyRawTable[code]
      if named != 0xFF { table[code] = named }
    }
    return table
  }()

  static func canonicalKeyName(virtualKey: UInt32) -> String? {
    guard virtualKey < 128 else { return nil }
    return canonicalKeyNamesTable[Int(virtualKey)]
  }

  /// ANSI virtual key codes (see `<Carbon/HIToolbox/Events.h>`). Shifted
  /// punctuation maps to the same physical key as its unshifted form so
  /// `"cmd+shift+}"` and `"cmd+shift+]"` register identically.
  /// Listed in declaration order rather than alphabetical so the table
  /// reads as a layout reference.
  private static let charToVirtualKey: [Character: UInt32] = [
    "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03,
    "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
    "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C,
    "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
    "t": 0x11, "1": 0x12, "!": 0x12, "2": 0x13, "@": 0x13, "3": 0x14,
    "#": 0x14, "4": 0x15, "$": 0x15, "6": 0x16, "^": 0x16,
    "5": 0x17, "%": 0x17, "=": 0x18, "+": 0x18,
    "9": 0x19, "(": 0x19, "7": 0x1A, "&": 0x1A, "-": 0x1B,
    "_": 0x1B, "8": 0x1C, "*": 0x1C, "0": 0x1D, ")": 0x1D,
    "]": 0x1E, "}": 0x1E, "o": 0x1F, "u": 0x20,
    "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25,
    "{": 0x21, "j": 0x26, "'": 0x27, "\"": 0x27, "k": 0x28,
    ";": 0x29, ":": 0x29, "\\": 0x2A, "|": 0x2A,
    ",": 0x2B, "<": 0x2B, "/": 0x2C, "?": 0x2C, "n": 0x2D,
    "m": 0x2E, ".": 0x2F, ">": 0x2F, "`": 0x32, "~": 0x32,
  ]

  private static let virtualKeyToCanonicalCharacter: [UInt32: Character] = [
    0x00: "a", 0x01: "s", 0x02: "d", 0x03: "f",
    0x04: "h", 0x05: "g", 0x06: "z", 0x07: "x",
    0x08: "c", 0x09: "v", 0x0B: "b", 0x0C: "q",
    0x0D: "w", 0x0E: "e", 0x0F: "r", 0x10: "y",
    0x11: "t", 0x12: "1", 0x13: "2", 0x14: "3",
    0x15: "4", 0x16: "6", 0x17: "5", 0x18: "=",
    0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8",
    0x1D: "0", 0x1E: "]", 0x1F: "o", 0x20: "u",
    0x21: "[", 0x22: "i", 0x23: "p", 0x25: "l",
    0x26: "j", 0x27: "'", 0x28: "k", 0x29: ";",
    0x2A: "\\", 0x2B: ",", 0x2C: "/", 0x2D: "n",
    0x2E: "m", 0x2F: ".", 0x32: "`",
  ]
}

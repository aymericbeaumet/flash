import AppKit
import CoreText
import FlashCore

enum CandidateEmojiSupport {
  /// Immutable CoreText character set for Apple Color Emoji, safe to read
  /// concurrently from `CandidateFinder.prepare`'s worker threads.
  nonisolated(unsafe) private static let emojiFontCoverage: CFCharacterSet? = {
    let ctFont = CTFontCreateWithName("Apple Color Emoji" as CFString, 16, nil)
    let psName = CTFontCopyPostScriptName(ctFont) as String
    let familyName = CTFontCopyFamilyName(ctFont) as String
    guard psName == "AppleColorEmoji" || familyName == "Apple Color Emoji" else {
      return nil
    }
    return CTFontCopyCharacterSet(ctFont)
  }()

  private static let fontCacheLock = NSLock()
  /// Guarded by `fontCacheLock`; `NSFont` instances are immutable after creation.
  nonisolated(unsafe) private static var emojiFontCache: [CGFloat: NSFont] = [:]

  /// False for a row that types one glyph the emoji font cannot draw: its
  /// line would show a blank where the glyph belongs. Prepared rows return
  /// the value precomputed once in `CandidateFinder.prepare`.
  static func candidateCanRenderInCommandBar(_ candidate: Candidate) -> Bool {
    if !candidate.sortKey.isEmpty {
      return candidate.normalizedScoringFields.emojiRenderable
    }
    return computeCanRenderInCommandBar(candidate)
  }

  /// Compute emoji font coverage for one candidate directly. Called once per
  /// candidate during `CandidateFinder.prepare` (off-main) and for unprepared
  /// candidates in direct callers.
  static func computeCanRenderInCommandBar(_ candidate: Candidate) -> Bool {
    guard case .insertText(let glyph) = candidate.effect,
      CandidateFinder.insertionTypesDirectly(glyph),
      glyphContainsEmojiScalar(glyph), let coverage = emojiFontCoverage
    else { return true }

    var hasKeycapCombining: Bool?
    for scalar in glyph.unicodeScalars where !isSequenceGlue(scalar) {
      if isKeycapBase(scalar) {
        let hasKeycap =
          hasKeycapCombining
          ?? glyph.unicodeScalars.contains(UnicodeScalar(0x20E3)!)
        hasKeycapCombining = hasKeycap
        if hasKeycap { continue }
      }
      guard CFCharacterSetIsLongCharacterMember(coverage, scalar.value) else { return false }
    }
    return true
  }

  static func applyEmojiFont(
    to attributed: NSMutableAttributedString,
    line: String,
    fontSize: CGFloat
  ) {
    // Fast-path skip for all rows without an emoji-range scalar (including
    // every tab, window, process, and menu row using `·` U+00B7 or `›` U+203A).
    guard glyphContainsEmojiScalar(line) else { return }
    guard let emojiFont = emojiFont(forCandidateFontSize: fontSize) else {
      return
    }

    var index = line.startIndex
    while index < line.endIndex {
      let next = line.index(after: index)
      if emojiClusterIsRenderable(line[index..<next]) {
        attributed.addAttribute(.font, value: emojiFont, range: NSRange(index..<next, in: line))
      }
      index = next
    }
  }

  static func emojiFont(forCandidateFontSize fontSize: CGFloat) -> NSFont? {
    let size = max(8, fontSize - 4)
    fontCacheLock.lock()
    if let cached = emojiFontCache[size] {
      fontCacheLock.unlock()
      return cached
    }
    fontCacheLock.unlock()
    guard let font = NSFont(name: "Apple Color Emoji", size: size) else { return nil }
    fontCacheLock.lock()
    emojiFontCache[size] = font
    fontCacheLock.unlock()
    return font
  }

  static func emojiClusterIsRenderable(_ cluster: String) -> Bool {
    emojiClusterIsRenderable(cluster[...])
  }

  private static func emojiClusterIsRenderable(_ cluster: Substring) -> Bool {
    guard glyphContainsEmojiScalar(cluster), let coverage = emojiFontCoverage else {
      return false
    }
    var hasKeycapCombining: Bool?
    for scalar in cluster.unicodeScalars where !isSequenceGlue(scalar) {
      if isKeycapBase(scalar) {
        let hasKeycap =
          hasKeycapCombining
          ?? cluster.unicodeScalars.contains(UnicodeScalar(0x20E3)!)
        hasKeycapCombining = hasKeycap
        if hasKeycap { continue }
      }
      guard CFCharacterSetIsLongCharacterMember(coverage, scalar.value) else { return false }
    }
    return true
  }

  private static func glyphContainsEmojiScalar<S: StringProtocol>(_ glyph: S) -> Bool {
    glyph.unicodeScalars.contains(where: requiresEmojiFont(_:))
  }

  private static func requiresEmojiFont(_ scalar: UnicodeScalar) -> Bool {
    !isSequenceGlue(scalar) && !isKeycapBase(scalar)
      && (scalar.value >= 0x2600 || scalar.value == 0x00A9 || scalar.value == 0x00AE)
  }

  private static func isSequenceGlue(_ scalar: UnicodeScalar) -> Bool {
    scalar.value == 0xFE0E || scalar.value == 0xFE0F || scalar.value == 0x200D
      || scalar.value == 0x20E3
      || (0xE0020...0xE007F).contains(scalar.value)
  }

  private static func isKeycapBase(_ scalar: UnicodeScalar) -> Bool {
    scalar.value == 0x23 || scalar.value == 0x2A || (0x30...0x39).contains(scalar.value)
  }
}

import Carbon.HIToolbox
import CoreGraphics
import FlashCore
import Foundation
import os

// MARK: - Link & Path Extraction

/// One URL or filesystem path recognized inside an OCR text span.
public struct OCRLinkMatch: Equatable, Sendable {
  public let text: String
  public let url: String
  public let range: Range<String.Index>

  public init(text: String, url: String, range: Range<String.Index>) {
    self.text = text
    self.url = url
    self.range = range
  }
}

/// Pure extractor for URLs, git SCP remotes, host:port endpoints, and Unix
/// paths inside recognized text lines. Matches the boundary trimming and
/// validation fidelity of Flash's terminal link extractor (`links.rs`).
public enum OCRLinkExtractor {
  private static let regex: NSRegularExpression = {
    let pattern = [
      // 1. Explicit scheme URLs (http://, https://, ssh://, file://)
      #"(?:https?|ssh|file)://[^\s<>"'`\u2500-\u257f\x00-\x1f\x7f]+"#,
      // 2. mailto: addresses
      #"mailto:[\w.+%-]+@[\w.-]+(?:\?[^\s<>"'`\u2500-\u257f\x00-\x1f\x7f]*)?"#,
      // 3. SCP-style git URLs (git@host:org/repo[.git])
      #"\bgit@[A-Za-z0-9._-]+:[A-Za-z0-9._~-]+/[A-Za-z0-9._~/-]+"#,
      // 4. Localhost / IPv4 / IPv6 host:port with optional path/query/fragment
      #"(?:\b(?:localhost|(?:\d{1,3}\.){3}\d{1,3})|\[[0-9a-fA-F:]+\]):\d+(?:[/?#][^\s<>"'`\u2500-\u257f\x00-\x1f\x7f]*)?"#,
      // 5. Home-relative ~/ paths (with optional :line[:col])
      #"~/(?:[\w.@~+-]+/)*[\w.@~+-]+/?(?::\d+(?::\d+)?)?"#,
      // 6. Dot-relative ./ and ../ paths (with optional :line[:col])
      #"\.{1,2}/(?:[\w.@~+-]+/)*[\w.@~+-]+/?(?::\d+(?::\d+)?)?"#,
      // 7. Absolute / paths: 2+ segments extensionless, or 1 segment with extension
      #"/(?:[\w.@~+-]+/)+[\w.@~+-]+/?(?::\d+(?::\d+)?)?"#,
      #"/[\w.@~+-]+\.[\w-]+(?::\d+(?::\d+)?)?"#,
    ].joined(separator: "|")
    do {
      return try NSRegularExpression(pattern: pattern, options: [])
    } catch {
      preconditionFailure("Invalid OCRLinkExtractor regex: \(error)")
    }
  }()

  /// Extracts all valid URLs and Unix paths from `line` with exact string ranges.
  public static func extract(from line: String) -> [OCRLinkMatch] {
    guard !line.isEmpty else { return [] }
    let fullRange = NSRange(line.startIndex..<line.endIndex, in: line)
    let rawMatches = regex.matches(in: line, options: [], range: fullRange)
    guard !rawMatches.isEmpty else { return [] }

    var results: [OCRLinkMatch] = []
    results.reserveCapacity(rawMatches.count)
    for match in rawMatches {
      guard let range = Range(match.range, in: line) else { continue }
      let raw = line[range]
      let trimmed =
        looksLikeURLToken(raw)
        ? trimURLBoundaries(raw)
        : trimPathBoundaries(raw)
      guard !trimmed.isEmpty,
        validateMatch(in: line, start: trimmed.startIndex, token: trimmed)
      else { continue }
      let text = String(trimmed)
      results.append(
        OCRLinkMatch(
          text: text,
          url: canonicalURL(for: text),
          range: trimmed.startIndex..<trimmed.endIndex))
    }
    return results
  }

  /// Returns true when `text` is a recognized URL-shaped destination (as
  /// opposed to a plain filesystem path).
  public static func isURL(_ text: String) -> Bool {
    text.hasPrefix("http://")
      || text.hasPrefix("https://")
      || text.hasPrefix("file://")
      || text.hasPrefix("mailto:")
      || text.hasPrefix("ssh://")
      || text.hasPrefix("git@")
      || isHostPortURL(Substring(text))
  }

  /// Normalizes a recognized link/path token into a destination URL string.
  /// Host:port tokens receive an `http://` scheme so LaunchServices can open
  /// them directly; scheme URLs, SCP remotes, and paths remain verbatim.
  public static func canonicalURL(for text: String) -> String {
    if text.hasPrefix("http://")
      || text.hasPrefix("https://")
      || text.hasPrefix("file://")
      || text.hasPrefix("mailto:")
      || text.hasPrefix("ssh://")
      || text.hasPrefix("git@")
    {
      return text
    }
    if isHostPortURL(Substring(text)) {
      return "http://\(text)"
    }
    return text
  }

  private static func isBoxDrawing(_ scalar: Unicode.Scalar) -> Bool {
    (0x2500...0x257F).contains(scalar.value)
  }

  private static func isBoxDrawing(_ char: Character) -> Bool {
    char.unicodeScalars.count == 1 && char.unicodeScalars.first.map(isBoxDrawing) == true
  }

  private static func isPathStartBoundary(_ char: Character) -> Bool {
    if char.isWhitespace || isBoxDrawing(char) { return true }
    switch char {
    case "(", "[", "{", "<", "\"", "'", "`", "=", ":", ",", ";":
      return true
    default:
      return false
    }
  }

  private static func looksLikeURLToken(_ raw: Substring) -> Bool {
    if raw.hasPrefix("http://")
      || raw.hasPrefix("https://")
      || raw.hasPrefix("mailto:")
      || raw.hasPrefix("ssh://")
      || raw.hasPrefix("file://")
      || raw.hasPrefix("git@")
      || raw.hasPrefix("localhost:")
      || raw.hasPrefix("[")
    {
      return true
    }
    let authority = raw.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
    guard let colon = authority.lastIndex(of: ":") else { return false }
    let host = authority[..<colon]
    let port = authority[authority.index(after: colon)...]
    return !host.isEmpty
      && host.contains(".")
      && host.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || $0 == 46 })
      && !port.isEmpty
      && port.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 })
  }

  /// Trims trailing sentence punctuation, quotes, backticks, box-drawing
  /// borders, and unmatched closing brackets while preserving balanced
  /// `()`, `[]`, `{}` and valid URL tails (`=`, `~`, `-`, `/`).
  private static func trimURLBoundaries(_ raw: Substring) -> Substring {
    var text = raw
    let pairs: [(Character, Character)] = [("(", ")"), ("[", "]"), ("{", "}")]
    while !text.isEmpty {
      let beforeEnd = text.endIndex
      while let last = text.last, isTrailingURLPunctuation(last) {
        text = text[..<text.index(before: text.endIndex)]
      }
      for (open, close) in pairs {
        if text.last == close {
          var openCount = 0
          var closeCount = 0
          for ch in text {
            if ch == open {
              openCount += 1
            } else if ch == close {
              closeCount += 1
            }
          }
          if closeCount > openCount {
            text = text[..<text.index(before: text.endIndex)]
          }
        }
      }
      if text.endIndex == beforeEnd {
        break
      }
    }
    return text
  }

  private static func trimPathBoundaries(_ raw: Substring) -> Substring {
    var text = raw
    while let last = text.last, isTrailingPathPunctuation(last) {
      text = text[..<text.index(before: text.endIndex)]
    }
    return text
  }

  private static func isTrailingURLPunctuation(_ char: Character) -> Bool {
    if isBoxDrawing(char) { return true }
    switch char {
    case ".", ",", ";", ":", "!", "?", "'", "\"", "`", "<", ">":
      return true
    default:
      return false
    }
  }

  private static func isTrailingPathPunctuation(_ char: Character) -> Bool {
    if isTrailingURLPunctuation(char) { return true }
    switch char {
    case ")", "]", "}":
      return true
    default:
      return false
    }
  }

  private static func validPort(_ port: Substring) -> Bool {
    guard let value = UInt16(port) else { return false }
    return value > 0
  }

  private static func isIPv4(_ host: Substring) -> Bool {
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return false }
    return parts.allSatisfy { !$0.isEmpty && UInt8($0) != nil }
  }

  private static func isHostPortURL(_ text: Substring) -> Bool {
    let authority = text.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
    if authority.hasPrefix("[") {
      let rest = authority.dropFirst()
      guard let closeIdx = rest.firstIndex(of: "]") else { return false }
      let ipv6 = rest[..<closeIdx]
      let afterClose = rest[rest.index(after: closeIdx)...]
      guard afterClose.hasPrefix(":") else { return false }
      let port = afterClose.dropFirst()
      return !ipv6.isEmpty && ipv6.contains(":") && validPort(port)
    }
    guard let colon = authority.lastIndex(of: ":") else { return false }
    let host = authority[..<colon]
    let port = authority[authority.index(after: colon)...]
    return (host == "localhost" || isIPv4(host)) && validPort(port)
  }

  private static func stripLineColumnSuffix(_ path: Substring) -> Substring {
    guard let lastColon = path.lastIndex(of: ":") else { return path }
    let lastPart = path[path.index(after: lastColon)...]
    guard !lastPart.isEmpty, lastPart.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else {
      return path
    }
    let base = path[..<lastColon]
    if let secondColon = base.lastIndex(of: ":") {
      let midPart = base[base.index(after: secondColon)...]
      if !midPart.isEmpty, midPart.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) {
        return base[..<secondColon]
      }
    }
    return base
  }

  private static func validateMatch(
    in line: String,
    start: String.Index,
    token: Substring
  ) -> Bool {
    guard !token.isEmpty else { return false }

    if token.hasPrefix("http://") || token.hasPrefix("https://") || token.hasPrefix("ssh://") {
      guard let schemeEnd = token.range(of: "://")?.upperBound else { return false }
      let after = token[schemeEnd...]
      let host = after.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
      return !host.isEmpty && URLParsing.url(String(token)) != nil
    }

    if token.hasPrefix("file://") {
      let after = token.dropFirst("file://".count)
      guard let slash = after.firstIndex(of: "/") else { return false }
      let path = after[after.index(after: slash)...]
      return !path.isEmpty && URLParsing.url(String(token)) != nil
    }

    if token.hasPrefix("mailto:") {
      let after = token.dropFirst("mailto:".count)
      let address = after.prefix(while: { $0 != "?" })
      guard let at = address.firstIndex(of: "@") else { return false }
      let local = address[..<at]
      let host = address[address.index(after: at)...]
      return !local.isEmpty && !host.isEmpty && URLParsing.url(String(token)) != nil
    }

    if token.hasPrefix("git@") {
      guard let colon = token.firstIndex(of: ":") else { return false }
      let head = token[..<colon]
      let path = token[token.index(after: colon)...]
      return head.count > 4 && path.contains("/")
    }

    if looksLikeURLToken(token) {
      if start > line.startIndex, line[line.index(before: start)] == "." {
        return false
      }
      guard isHostPortURL(token) else { return false }
      return URLParsing.url("http://\(token)") != nil
    }

    if token.hasPrefix("/")
      || token.hasPrefix("~/")
      || token.hasPrefix("./")
      || token.hasPrefix("../")
    {
      if start > line.startIndex,
        !isPathStartBoundary(line[line.index(before: start)])
      {
        return false
      }
      let base = stripLineColumnSuffix(token)
      if base.hasPrefix("~/") || base.hasPrefix("../") || base.hasPrefix("./") {
        let dropCount = base.hasPrefix("../") ? 3 : 2
        let rest = base.dropFirst(dropCount)
        let segments = rest.split(separator: "/").filter { !$0.isEmpty }
        return !segments.isEmpty && (segments.count >= 2 || segments[0].count >= 2)
      }
      let segments = base.split(separator: "/").filter { !$0.isEmpty }
      if segments.count >= 2 {
        return segments.contains { $0.count >= 2 && $0 != ".." }
      }
      if segments.count == 1 {
        let single = segments[0]
        guard let dot = single.lastIndex(of: ".") else { return false }
        let stem = single[..<dot]
        let ext = single[single.index(after: dot)...]
        return !stem.isEmpty && !ext.isEmpty
      }
      return false
    }

    return false
  }
}

// MARK: - Fallback Policy

/// Pure decision policy determining when activation-time OCR fallback may run.
public enum OCRFallbackPolicy {
  /// Minimum window area (points^2, e.g. 400 x 400) before low-coverage
  /// opaque-canvas fallback triggers.
  public static let opaqueCanvasMinWindowArea: CGFloat = 160_000
  /// Maximum number of non-chrome AX targets allowed for low-coverage fallback.
  public static let opaqueCanvasMaxNonChromeTargets: Int = 2
  /// Maximum fraction of visible window area covered by non-chrome AX targets
  /// for low-coverage fallback (`1.5%`).
  public static let opaqueCanvasMaxCoverageFraction: CGFloat = 0.015

  /// Credential, keychain, authentication, and lock-screen apps that Flash
  /// never captures with OCR regardless of configuration or force flags.
  public static let sensitiveBundleIdentifiers: Set<String> = [
    "com.apple.SecurityAgent",
    "com.apple.LocalAuthentication.UIAgent",
    "com.apple.Passwords",
    "com.apple.keychainaccess",
    "com.1password.1password",
    "com.agilebits.onepassword7",
    "com.bitwarden.desktop",
    "org.keepassxc.keepassxc",
    "com.dashlane.Dashlane",
    "com.apple.loginwindow",
  ]

  /// Returns whether privacy, permission, and window prerequisites permit OCR.
  public static func isPermitted(
    context: AppContext,
    visibleRegions: [CGRect],
    secureInputActive: Bool,
    enabled: Bool,
    hasPermission: Bool
  ) -> Bool {
    guard enabled,
      hasPermission,
      !secureInputActive,
      !visibleRegions.isEmpty,
      let windowNumber = context.activeWindowNumber,
      windowNumber != kCGNullWindowID,
      !sensitiveBundleIdentifiers.contains(context.bundleIdentifier)
    else {
      return false
    }
    return totalArea(of: visibleRegions) > 0
  }

  /// Returns true when OCR fallback should supplement or replace an empty or
  /// opaque-canvas AX discovery pass.
  public static func shouldTriggerFallback(
    context: AppContext,
    existingTargets: [JumpTarget],
    visibleRegions: [CGRect],
    secureInputActive: Bool,
    enabled: Bool,
    hasPermission: Bool
  ) -> Bool {
    guard
      isPermitted(
        context: context,
        visibleRegions: visibleRegions,
        secureInputActive: secureInputActive,
        enabled: enabled,
        hasPermission: hasPermission)
    else {
      return false
    }

    let nonChrome = existingTargets.filter { !$0.isWindowChrome }
    if nonChrome.isEmpty {
      return true
    }

    let windowArea = rectArea(context.frontWindowFrame)
    let visibleArea = totalArea(of: visibleRegions)
    guard windowArea >= opaqueCanvasMinWindowArea,
      visibleArea > 0,
      nonChrome.count <= opaqueCanvasMaxNonChromeTargets
    else {
      return false
    }

    let combinedNonChromeArea = nonChrome.reduce(CGFloat(0)) { partial, target in
      partial + rectArea(target.effectiveVisibleFrame)
    }
    return combinedNonChromeArea < visibleArea * opaqueCanvasMaxCoverageFraction
  }

  private static func rectArea(_ rect: CGRect) -> CGFloat {
    guard !rect.isNull, !rect.isInfinite,
      rect.width > 0, rect.height > 0,
      rect.width.isFinite, rect.height.isFinite
    else {
      return 0
    }
    let area = rect.width * rect.height
    return area.isFinite ? area : 0
  }

  private static func totalArea(of rects: [CGRect]) -> CGFloat {
    rects.reduce(CGFloat(0)) { $0 + rectArea($1) }
  }
}

// MARK: - Target Builder

/// Pure mapper converting recognized `OCRTextSpan`s into finalized,
/// occlusion-clipped, deduplicated `JumpTarget`s.
public enum OCRTargetBuilder {
  public static let linkRole = JumpTarget.ocrLinkRole
  public static let textRole = JumpTarget.ocrTextRole
  public static let maxLabelTargets = 120
  public static let defaultMinConfidence: Float = 0.2
  public static let existingOverlapIoUThreshold: CGFloat = 0.35

  /// Converts a Vision bottom-left normalized rect `[0, 1] x [0, 1]` inside
  /// `windowFrame` into global NSScreen bottom-left coordinates.
  public static func screenRect(
    forNormalizedRect normalized: CGRect,
    in windowFrame: CGRect
  ) -> CGRect? {
    guard !windowFrame.isNull, !windowFrame.isInfinite,
      windowFrame.width > 0, windowFrame.height > 0,
      windowFrame.minX.isFinite, windowFrame.minY.isFinite,
      windowFrame.maxX.isFinite, windowFrame.maxY.isFinite,
      !normalized.isNull, !normalized.isInfinite,
      normalized.width > 0, normalized.height > 0,
      normalized.minX.isFinite, normalized.minY.isFinite,
      normalized.maxX.isFinite, normalized.maxY.isFinite
    else {
      return nil
    }

    let minX = max(0, min(1, normalized.minX))
    let minY = max(0, min(1, normalized.minY))
    let maxX = max(minX, min(1, normalized.maxX))
    let maxY = max(minY, min(1, normalized.maxY))
    let width = (maxX - minX) * windowFrame.width
    let height = (maxY - minY) * windowFrame.height
    guard width >= 3, height >= 3 else { return nil }
    return CGRect(
      x: windowFrame.minX + minX * windowFrame.width,
      y: windowFrame.minY + minY * windowFrame.height,
      width: width,
      height: height)
  }

  /// Linearly interpolates a horizontal sub-rectangle within `spanRect` for
  /// `range` inside `text`, used when a provider did not supply exact glyph
  /// sub-boxes.
  public static func interpolatedSubRect(
    for range: Range<String.Index>,
    in text: String,
    spanRect: CGRect
  ) -> CGRect {
    let total = text.utf16.count
    guard total > 0 else { return spanRect }
    let startOffset = text.utf16.distance(from: text.startIndex, to: range.lowerBound)
    let endOffset = text.utf16.distance(from: text.startIndex, to: range.upperBound)
    guard endOffset > startOffset else { return spanRect }
    let startFraction = CGFloat(startOffset) / CGFloat(total)
    let widthFraction = CGFloat(endOffset - startOffset) / CGFloat(total)
    return CGRect(
      x: spanRect.minX + startFraction * spanRect.width,
      y: spanRect.minY,
      width: max(0.001, widthFraction * spanRect.width),
      height: spanRect.height)
  }

  /// Returns true when `rawText` looks like a short actionable UI label rather
  /// than prose paragraphs or decorative punctuation.
  public static func isActionableUILabel(_ rawText: String) -> Bool {
    let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.count >= 2, text.count <= 48 else { return false }
    guard !text.contains(where: { $0 == "\n" || $0 == "\r" }) else { return false }
    guard
      text.unicodeScalars.contains(where: {
        CharacterSet.alphanumerics.contains($0)
      })
    else {
      return false
    }

    let words = text.split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty, words.count <= 6 else { return false }

    if containsMultiSentenceBreak(text) {
      return false
    }

    // Reject prose sentences (4+ words ending in a single period, preserving
    // UI menu ellipses like "Check for Updates...").
    if words.count >= 4, text.hasSuffix("."), !text.hasSuffix("...") {
      return false
    }

    return true
  }

  /// Returns true when `rect` significantly overlaps any existing non-chrome
  /// target (`IoU > 0.35` or `rect`'s center sits inside the existing target).
  public static func overlapsExistingTarget(
    _ rect: CGRect,
    existingNonChrome: [JumpTarget]
  ) -> Bool {
    guard !existingNonChrome.isEmpty else { return false }
    let center = CGPoint(x: rect.midX, y: rect.midY)
    let rectArea = rect.width * rect.height
    guard rectArea > 0, rectArea.isFinite else { return false }

    for target in existingNonChrome {
      let existingFrame = target.effectiveVisibleFrame
      guard !existingFrame.isNull, !existingFrame.isInfinite,
        existingFrame.width > 0, existingFrame.height > 0
      else { continue }
      if existingFrame.containsInclusive(center) {
        return true
      }
      let inter = rect.intersection(existingFrame)
      guard !inter.isNull, inter.width > 0, inter.height > 0 else { continue }
      let interArea = inter.width * inter.height
      let existingArea = existingFrame.width * existingFrame.height
      let unionArea = rectArea + existingArea - interArea
      if unionArea > 0, (interArea / unionArea) > existingOverlapIoUThreshold {
        return true
      }
    }
    return false
  }

  /// Maps `spans` into finalized `JumpTarget`s clipped to `visibleRegions` and
  /// deduplicated against `existingTargets`.
  public static func buildTargets(
    from spans: [OCRTextSpan],
    windowFrame: CGRect,
    visibleRegions: [CGRect],
    existingTargets: [JumpTarget] = [],
    pid: pid_t? = nil,
    windowNumber: CGWindowID? = nil,
    providerID: String = OCRHintSource.sourceIdentifier,
    providerPriority: Int = 5,
    minConfidence: Float = defaultMinConfidence,
    maxLabelTargets: Int = maxLabelTargets,
    clickPointResolverFactory: ((CGRect) -> ((CGPoint) -> CGPoint?)?)? = nil
  ) -> TargetFinalizerResult {
    guard !spans.isEmpty, !visibleRegions.isEmpty else {
      return TargetFinalizer.finalizeWithStats([], visibleRegions: visibleRegions)
    }

    let existingNonChrome = existingTargets.filter { !$0.isWindowChrome }
    let contextID = windowNumber.map { "ocr-window-\($0)" }

    struct LabelDraft {
      let text: String
      let frame: CGRect
      let confidence: Float
      let wordCount: Int
      let normalizedWidth: CGFloat
    }

    var linkCandidates: [TargetCandidate] = []
    var labelDrafts: [LabelDraft] = []
    var ordinal = 0

    for span in spans {
      guard span.confidence.isFinite, span.confidence >= minConfidence else { continue }

      let effectiveSubSpans: [OCRSubSpan]
      if !span.subSpans.isEmpty {
        effectiveSubSpans = span.subSpans
      } else {
        let extracted = OCRLinkExtractor.extract(from: span.text)
        effectiveSubSpans = extracted.map { match in
          OCRSubSpan(
            text: match.text,
            url: match.url,
            normalizedRect: interpolatedSubRect(
              for: match.range, in: span.text, spanRect: span.normalizedRect))
        }
      }

      if !effectiveSubSpans.isEmpty {
        for sub in effectiveSubSpans {
          let label = sub.text.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !label.isEmpty,
            let frame = screenRect(forNormalizedRect: sub.normalizedRect, in: windowFrame),
            !overlapsExistingTarget(frame, existingNonChrome: existingNonChrome)
          else { continue }

          let resolvedURL: String
          if let explicitURL = sub.url?.trimmingCharacters(in: .whitespacesAndNewlines),
            !explicitURL.isEmpty
          {
            resolvedURL = explicitURL
          } else {
            resolvedURL = OCRLinkExtractor.canonicalURL(for: label)
          }

          let target = JumpTarget(
            id: "ocr-link-\(ordinal)",
            frame: frame,
            role: linkRole,
            accessibilityLabel: label,
            url: resolvedURL,
            contextID: contextID,
            pid: pid,
            resolveClickPoint: clickPointResolverFactory?(frame),
            isTextInput: false,
            isWindowChrome: false,
            priority: .normal,
            providerID: providerID)
          linkCandidates.append(
            TargetCandidate(
              target: target,
              priority: providerPriority,
              providerOrder: 0,
              ordinal: ordinal))
          ordinal += 1
        }
        continue
      }

      let trimmed = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard isActionableUILabel(trimmed),
        let frame = screenRect(forNormalizedRect: span.normalizedRect, in: windowFrame),
        !overlapsExistingTarget(frame, existingNonChrome: existingNonChrome)
      else { continue }

      let wordCount = trimmed.split(whereSeparator: \.isWhitespace).count
      labelDrafts.append(
        LabelDraft(
          text: trimmed,
          frame: frame,
          confidence: span.confidence,
          wordCount: wordCount,
          normalizedWidth: min(1, max(0, span.normalizedRect.width))))
    }

    // Prioritize isolated, compact, high-confidence UI labels when capping.
    let selectedLabels: [LabelDraft]
    if labelDrafts.count > maxLabelTargets {
      let scored = labelDrafts.enumerated().map {
        index, draft -> (draft: LabelDraft, score: Double) in
        var score = Double(draft.confidence) * 2.0
        // Compact 1-3 word UI controls outrank longer phrases.
        score += max(0, Double(7 - draft.wordCount)) * 0.45
        // Narrower controls (< 25% window width) look more button-like than wide lines.
        if draft.normalizedWidth <= 0.25 {
          score += 1.0
        } else if draft.normalizedWidth <= 0.45 {
          score += 0.4
        }
        // Penalize tightly stacked lines sharing the same left margin (paragraph blocks).
        var tightStackNeighbors = 0
        for (otherIdx, other) in labelDrafts.enumerated() where otherIdx != index {
          let marginDelta = abs(other.frame.minX - draft.frame.minX)
          let verticalGap = max(
            other.frame.minY - draft.frame.maxY,
            draft.frame.minY - other.frame.maxY)
          let lineHeight = max(draft.frame.height, other.frame.height)
          if marginDelta <= 12, verticalGap >= -2, verticalGap <= lineHeight * 1.4 {
            tightStackNeighbors += 1
          }
        }
        score -= Double(min(tightStackNeighbors, 4)) * 0.6
        return (draft, score)
      }
      selectedLabels =
        scored
        .sorted { lhs, rhs in
          if lhs.score != rhs.score { return lhs.score > rhs.score }
          if lhs.draft.frame.maxY != rhs.draft.frame.maxY {
            return lhs.draft.frame.maxY > rhs.draft.frame.maxY
          }
          return lhs.draft.frame.minX < rhs.draft.frame.minX
        }
        .prefix(max(0, maxLabelTargets))
        .map(\.draft)
    } else {
      selectedLabels = labelDrafts
    }

    var allCandidates = linkCandidates
    allCandidates.reserveCapacity(linkCandidates.count + selectedLabels.count)
    for draft in selectedLabels {
      let target = JumpTarget(
        id: "ocr-text-\(ordinal)",
        frame: draft.frame,
        role: textRole,
        accessibilityLabel: draft.text,
        url: nil,
        contextID: contextID,
        pid: pid,
        resolveClickPoint: clickPointResolverFactory?(draft.frame),
        isTextInput: false,
        isWindowChrome: false,
        priority: .normal,
        providerID: providerID)
      allCandidates.append(
        TargetCandidate(
          target: target,
          priority: providerPriority,
          providerOrder: 0,
          ordinal: ordinal))
      ordinal += 1
    }

    return TargetFinalizer.finalizeWithStats(allCandidates, visibleRegions: visibleRegions)
  }

  private static func containsMultiSentenceBreak(_ text: String) -> Bool {
    let chars = Array(text)
    guard chars.count >= 4 else { return false }
    for index in 1..<(chars.count - 2) {
      let ch = chars[index]
      guard ch == "." || ch == "!" || ch == "?" else { continue }
      let prev = chars[index - 1]
      let next = chars[index + 1]
      // Require a letter before punctuation so numbered labels like "1. Settings"
      // and ellipses like "Wait... now" are not treated as multi-sentence prose.
      guard prev.isLetter, next.isWhitespace else { continue }
      if chars[(index + 1)...].contains(where: { !$0.isWhitespace }) {
        return true
      }
    }
    return false
  }
}

// MARK: - OCRHintSource

/// Activation-only OCR hint source. Runs strictly on demand (never in
/// background prepared-model refreshes), wraps any `OCRProvider` (defaulting to
/// 100%-local `AppleVisionOCR`), and validates window geometry + Secure Input
/// before committing any click.
public final class OCRHintSource: FlashSource, Sendable {
  public typealias WindowFrameLookup = @Sendable (CGWindowID) -> CGRect?

  public static let sourceIdentifier = "ocr"

  public let identifier: String = OCRHintSource.sourceIdentifier
  public let displayName: String = "ocr"
  public let priority: Int = 5
  public let capabilities: FlashSourceCapabilities = [.jumpTargets]
  public let readinessPolicy: FlashSourceReadinessPolicy = .activationOnly
  public let fallsBackOnEmptyDiscovery: Bool = true

  private struct State: Sendable {
    var isEnabled: Bool
    var options: OCROptions
    var provider: any OCRProvider
    var permissionCheck: @Sendable () -> Bool
    var secureInputCheck: @Sendable () -> Bool
    var windowFrameLookup: WindowFrameLookup?
    var recognitionTimeoutMs: Int
  }

  private let state: OSAllocatedUnfairLock<State>

  public static func defaultScreenRecordingPermissionCheck() -> Bool {
    CGPreflightScreenCaptureAccess()
  }

  public static func defaultSecureInputCheck() -> Bool {
    IsSecureEventInputEnabled()
  }

  public init(
    isEnabled: Bool = true,
    options: OCROptions = OCROptions(),
    provider: any OCRProvider = AppleVisionOCR(),
    permissionCheck: @escaping @Sendable () -> Bool = {
      OCRHintSource.defaultScreenRecordingPermissionCheck()
    },
    secureInputCheck: @escaping @Sendable () -> Bool = {
      OCRHintSource.defaultSecureInputCheck()
    },
    windowFrameLookup: WindowFrameLookup? = nil,
    recognitionTimeoutMs: Int = 2500
  ) {
    self.state = OSAllocatedUnfairLock(
      initialState: State(
        isEnabled: isEnabled,
        options: options,
        provider: provider,
        permissionCheck: permissionCheck,
        secureInputCheck: secureInputCheck,
        windowFrameLookup: windowFrameLookup,
        recognitionTimeoutMs: recognitionTimeoutMs))
  }

  public var isEnabled: Bool {
    get { state.withLock { $0.isEnabled } }
    set { state.withLock { $0.isEnabled = newValue } }
  }

  public var options: OCROptions {
    get { state.withLock { $0.options } }
    set { state.withLock { $0.options = newValue } }
  }

  public var provider: any OCRProvider {
    get { state.withLock { $0.provider } }
    set { state.withLock { $0.provider = newValue } }
  }

  public var permissionCheck: @Sendable () -> Bool {
    get { state.withLock { $0.permissionCheck } }
    set { state.withLock { $0.permissionCheck = newValue } }
  }

  public var secureInputCheck: @Sendable () -> Bool {
    get { state.withLock { $0.secureInputCheck } }
    set { state.withLock { $0.secureInputCheck = newValue } }
  }

  public var windowFrameLookup: WindowFrameLookup? {
    get { state.withLock { $0.windowFrameLookup } }
    set { state.withLock { $0.windowFrameLookup = newValue } }
  }

  public var recognitionTimeoutMs: Int {
    get { state.withLock { $0.recognitionTimeoutMs } }
    set { state.withLock { $0.recognitionTimeoutMs = newValue } }
  }

  public var providerLocality: ExecutionLocality {
    state.withLock { $0.provider.locality }
  }

  public var isLocalProvider: Bool {
    providerLocality == .local
  }

  public var providerID: String {
    state.withLock { $0.provider.id }
  }

  public var hasScreenRecordingPermission: Bool {
    state.withLock { $0.permissionCheck }()
  }

  /// Atomically updates runtime enablement and recognition options on config reload.
  public func configure(isEnabled: Bool, options: OCROptions) {
    state.withLock {
      $0.isEnabled = isEnabled
      $0.options = options
    }
  }

  // MARK: - FlashSource

  public func supports(_ context: AppContext) -> Bool {
    let snapshot = state.withLock { $0 }
    guard snapshot.isEnabled,
      let windowNumber = context.activeWindowNumber,
      windowNumber != kCGNullWindowID,
      !OCRFallbackPolicy.sensitiveBundleIdentifiers.contains(context.bundleIdentifier),
      snapshot.permissionCheck(),
      !snapshot.secureInputCheck()
    else {
      return false
    }
    return true
  }

  public func discover(in context: AppContext) throws -> [JumpTarget] {
    try discoverTargets(in: context)
  }

  /// Synchronous discovery entry point safe to invoke off-main on `axQueue`.
  /// Bridges the async `OCRProvider` with a bounded semaphore while polling
  /// `context.cancellationToken` cooperatively.
  public func discoverTargets(
    in context: AppContext,
    existingTargets: [JumpTarget] = [],
    visibleRegions: [CGRect]? = nil,
    force: Bool = false
  ) throws -> [JumpTarget] {
    try recognizeTargets(
      context: context,
      existingTargets: existingTargets,
      visibleRegions: visibleRegions,
      force: force)
  }

  /// Post-AX fallback entry point for `Discovery.swift`.
  public func recognizeTargets(
    context: AppContext,
    existingTargets: [JumpTarget] = [],
    visibleRegions: [CGRect]? = nil,
    force: Bool = false
  ) throws -> [JumpTarget] {
    if context.cancellationToken?.isCancelled == true {
      return []
    }

    let snapshot = state.withLock { $0 }
    let regions = effectiveVisibleRegions(for: context, override: visibleRegions)
    let hasPermission = snapshot.permissionCheck()
    let secureInputActive = snapshot.secureInputCheck()

    guard
      shouldProceed(
        context: context,
        existingTargets: existingTargets,
        visibleRegions: regions,
        secureInputActive: secureInputActive,
        enabled: snapshot.isEnabled,
        hasPermission: hasPermission,
        force: force),
      let region = captureRegion(for: context, visibleRegions: regions)
    else {
      return []
    }

    let spans = try Self.runProviderSync(
      provider: snapshot.provider,
      region: region,
      options: snapshot.options,
      cancellationToken: context.cancellationToken,
      timeoutMs: snapshot.recognitionTimeoutMs)

    if context.cancellationToken?.isCancelled == true {
      return []
    }

    return buildFinalTargets(
      spans: spans,
      context: context,
      region: region,
      visibleRegions: regions,
      existingTargets: existingTargets,
      snapshot: snapshot)
  }

  /// Structured-concurrency variant of `recognizeTargets` for async callers.
  public func recognizeTargetsAsync(
    context: AppContext,
    existingTargets: [JumpTarget] = [],
    visibleRegions: [CGRect]? = nil,
    force: Bool = false
  ) async throws -> [JumpTarget] {
    if context.cancellationToken?.isCancelled == true {
      return []
    }

    let snapshot = state.withLock { $0 }
    let regions = effectiveVisibleRegions(for: context, override: visibleRegions)
    let hasPermission = snapshot.permissionCheck()
    let secureInputActive = snapshot.secureInputCheck()

    guard
      shouldProceed(
        context: context,
        existingTargets: existingTargets,
        visibleRegions: regions,
        secureInputActive: secureInputActive,
        enabled: snapshot.isEnabled,
        hasPermission: hasPermission,
        force: force),
      let region = captureRegion(for: context, visibleRegions: regions)
    else {
      return []
    }

    try Task.checkCancellation()
    let spans = try await snapshot.provider.recognize(region: region, options: snapshot.options)
    if context.cancellationToken?.isCancelled == true || Task.isCancelled {
      return []
    }

    return buildFinalTargets(
      spans: spans,
      context: context,
      region: region,
      visibleRegions: regions,
      existingTargets: existingTargets,
      snapshot: snapshot)
  }

  /// Frame-based commit revalidation closure attached to every OCR target.
  /// Cancels the click if Secure Input became active, the window vanished, or
  /// the window resized significantly; relocates the click cleanly when the
  /// window simply moved.
  public static func makeClickPointResolver(
    windowNumber: CGWindowID,
    capturedWindowFrame: CGRect,
    capturedTargetFrame: CGRect,
    secureInputCheck: @escaping @Sendable () -> Bool,
    windowFrameLookup: WindowFrameLookup?
  ) -> (CGPoint) -> CGPoint? {
    let sizeTolerance: CGFloat = 4
    return { preferredPoint in
      guard !secureInputCheck() else { return nil }
      guard let windowFrameLookup else {
        return JumpTarget.relocatedClickPoint(
          preferredPoint, from: capturedTargetFrame, to: capturedTargetFrame)
      }
      guard let currentWindowFrame = windowFrameLookup(windowNumber),
        !currentWindowFrame.isNull, !currentWindowFrame.isInfinite,
        currentWindowFrame.width > 0, currentWindowFrame.height > 0,
        currentWindowFrame.minX.isFinite, currentWindowFrame.minY.isFinite,
        currentWindowFrame.maxX.isFinite, currentWindowFrame.maxY.isFinite
      else {
        return nil
      }
      guard abs(currentWindowFrame.width - capturedWindowFrame.width) <= sizeTolerance,
        abs(currentWindowFrame.height - capturedWindowFrame.height) <= sizeTolerance
      else {
        return nil
      }
      let dx = currentWindowFrame.minX - capturedWindowFrame.minX
      let dy = currentWindowFrame.minY - capturedWindowFrame.minY
      let relocatedTargetFrame = capturedTargetFrame.offsetBy(dx: dx, dy: dy)
      guard currentWindowFrame.intersects(relocatedTargetFrame) else { return nil }
      return JumpTarget.relocatedClickPoint(
        preferredPoint, from: capturedTargetFrame, to: relocatedTargetFrame)
    }
  }

  // MARK: - Helpers

  private func effectiveVisibleRegions(
    for context: AppContext,
    override: [CGRect]?
  ) -> [CGRect] {
    if let override { return override }
    if let contextRegions = context.visibleRegions { return contextRegions }
    let frame = context.frontWindowFrame
    guard !frame.isNull, !frame.isInfinite, !frame.isEmpty else { return [] }
    return [frame]
  }

  private func shouldProceed(
    context: AppContext,
    existingTargets: [JumpTarget],
    visibleRegions: [CGRect],
    secureInputActive: Bool,
    enabled: Bool,
    hasPermission: Bool,
    force: Bool
  ) -> Bool {
    if force {
      return OCRFallbackPolicy.isPermitted(
        context: context,
        visibleRegions: visibleRegions,
        secureInputActive: secureInputActive,
        enabled: true,
        hasPermission: hasPermission)
    }
    return OCRFallbackPolicy.shouldTriggerFallback(
      context: context,
      existingTargets: existingTargets,
      visibleRegions: visibleRegions,
      secureInputActive: secureInputActive,
      enabled: enabled,
      hasPermission: hasPermission)
  }

  private func captureRegion(
    for context: AppContext,
    visibleRegions: [CGRect]
  ) -> OCRCaptureRegion? {
    guard let windowNumber = context.activeWindowNumber, windowNumber != kCGNullWindowID else {
      return nil
    }
    let windowFrame = context.frontWindowFrame
    guard !windowFrame.isNull, !windowFrame.isInfinite,
      windowFrame.width > 0, windowFrame.height > 0
    else {
      return nil
    }
    let crop = OCRCaptureRegion.cropRectNormalized(
      windowFrame: windowFrame, visibleRegions: visibleRegions)
    return OCRCaptureRegion(
      windowNumber: windowNumber,
      windowFrame: windowFrame,
      cropRectNormalized: crop,
      displayScale: context.displayScale ?? 2.0)
  }

  private func buildFinalTargets(
    spans: [OCRTextSpan],
    context: AppContext,
    region: OCRCaptureRegion,
    visibleRegions: [CGRect],
    existingTargets: [JumpTarget],
    snapshot: State
  ) -> [JumpTarget] {
    let result = OCRTargetBuilder.buildTargets(
      from: spans,
      windowFrame: region.windowFrame,
      visibleRegions: visibleRegions,
      existingTargets: existingTargets,
      pid: context.processID,
      windowNumber: region.windowNumber,
      providerID: identifier,
      providerPriority: priority,
      clickPointResolverFactory: { targetFrame in
        Self.makeClickPointResolver(
          windowNumber: region.windowNumber,
          capturedWindowFrame: region.windowFrame,
          capturedTargetFrame: targetFrame,
          secureInputCheck: snapshot.secureInputCheck,
          windowFrameLookup: snapshot.windowFrameLookup)
      })
    return result.targets
  }

  private static func runProviderSync(
    provider: any OCRProvider,
    region: OCRCaptureRegion,
    options: OCROptions,
    cancellationToken: WalkCancellationToken?,
    timeoutMs: Int
  ) throws -> [OCRTextSpan] {
    if cancellationToken?.isCancelled == true { return [] }
    let semaphore = DispatchSemaphore(value: 0)
    let outcome = OSAllocatedUnfairLock<Result<[OCRTextSpan], Error>?>(initialState: nil)
    let task = Task.detached(priority: .userInitiated) {
      do {
        if cancellationToken?.isCancelled == true {
          outcome.withLock { $0 = .success([]) }
          semaphore.signal()
          return
        }
        try Task.checkCancellation()
        let spans = try await provider.recognize(region: region, options: options)
        outcome.withLock { $0 = .success(spans) }
      } catch is CancellationError {
        outcome.withLock { $0 = .success([]) }
      } catch {
        outcome.withLock { $0 = .failure(error) }
      }
      semaphore.signal()
    }

    let deadline = DispatchTime.now() + .milliseconds(max(50, timeoutMs))
    let pollStep: DispatchTimeInterval = .milliseconds(15)
    while true {
      let now = DispatchTime.now()
      if cancellationToken?.isCancelled == true {
        task.cancel()
        return []
      }
      if now >= deadline {
        task.cancel()
        return []
      }
      let nextWait = min(deadline, now + pollStep)
      if semaphore.wait(timeout: nextWait) == .success {
        break
      }
    }

    if cancellationToken?.isCancelled == true {
      task.cancel()
      return []
    }
    guard let result = outcome.withLock({ $0 }) else { return [] }
    return try result.get()
  }
}

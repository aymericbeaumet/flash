@preconcurrency import ApplicationServices
import CoreGraphics
import FlashCore
import Foundation
import os

/// Extracts clickable URLs and filesystem paths from visible text inside
/// non-tmux terminal `AXTextArea` elements (Terminal.app, Ghostty, iTerm2) via
/// `AXVisibleCharacterRange` + `AXStringForRange` + `AXBoundsForRange`,
/// emitting `FlashTerminalLink` targets clipped to `visibleRegions`.
public enum TerminalAXLinkExtractor {
  /// Declared terminal emulators that expose an `AXTextArea` whose visible
  /// range can be scanned when tmux is not active.
  public static let supportedBundleIdentifiers: Set<String> = [
    "com.apple.Terminal",
    "com.mitchellh.ghostty",
    "com.googlecode.iterm2",
  ]

  /// Safety cap on UTF-16 length scanned from a single terminal viewport.
  static let maxVisibleUTF16Length = 32_768
  /// Safety cap on links resolved via `AXBoundsForRange` per text area.
  static let maxLinksPerTextArea = 200

  public struct Match: Equatable, Sendable {
    /// UTF-16 range relative to the scanned visible text.
    public let range: NSRange
    /// Exact matched text as displayed in the terminal.
    public let text: String
    /// Canonical URL or path string for `--copy-url` / link metadata.
    public let url: String

    public init(range: NSRange, text: String, url: String) {
      self.range = range
      self.text = text
      self.url = url
    }
  }

  public static func isSupportedTerminal(bundleIdentifier: String) -> Bool {
    supportedBundleIdentifiers.contains(bundleIdentifier)
      || TerminalEmulators.contains(bundleIdentifier)
  }

  private struct PatternRule {
    let regex: NSRegularExpression
    let normalizeURL: @Sendable (String) -> String
    let requiresLeadingBoundary: Bool
  }

  private static let rules: [PatternRule] = {
    func compile(_ pattern: String) -> NSRegularExpression {
      // Patterns are static literals verified by unit tests.
      try! NSRegularExpression(pattern: pattern, options: [])
    }
    return [
      // 1. Explicit http(s):// and file:// URLs (supporting bracketed IPv6 hosts).
      PatternRule(
        regex: compile(
          #"(?:https?|file)://(?:\[[0-9A-Fa-f:]+\]|[^\s<>'"`\]\[{}])[^\s<>'"`\]\[{}]*"#),
        normalizeURL: { $0 },
        requiresLeadingBoundary: false),
      // 2. Loopback host:port (localhost:3000, 127.0.0.1:8080, [::1]:5173) with optional path.
      PatternRule(
        regex: compile(#"(?:localhost|127\.0\.0\.1|\[::1\]):\d+(?:/[^\s<>'"`\]\[{}]*)?"#),
        normalizeURL: { "http://\($0)" },
        requiresLeadingBoundary: true),
      // 3. Git SCP-style SSH remotes (git@host:org/repo).
      PatternRule(
        regex: compile(#"git@[A-Za-z0-9._-]+:[A-Za-z0-9._-]+/[A-Za-z0-9._/@-]+"#),
        normalizeURL: { $0 },
        requiresLeadingBoundary: true),
      // 4. Tilde and dot-relative Unix paths (~/..., ./..., ../...).
      PatternRule(
        regex: compile(#"(?:~|\.\.?)/[A-Za-z0-9._+@~/-]+(?::\d+(?::\d+)?)?"#),
        normalizeURL: { $0 },
        requiresLeadingBoundary: true),
      // 5. Absolute Unix paths with >= 2 segments (/Users/ab/foo, /etc/hosts) or root file with ext.
      PatternRule(
        regex: compile(
          #"/(?:(?:[A-Za-z0-9._+@%-]+/)+[A-Za-z0-9._+@%-]+|[A-Za-z0-9._+@%-]+\.[A-Za-z0-9]{1,12})(?::\d+(?::\d+)?)?"#
        ),
        normalizeURL: { $0 },
        requiresLeadingBoundary: true),
      // 6. Relative multi-segment file paths with extension (Sources/App/Main.swift:42:10).
      PatternRule(
        regex: compile(
          #"(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,12}(?::\d+(?::\d+)?)?"#),
        normalizeURL: { $0 },
        requiresLeadingBoundary: true),
    ]
  }()

  /// Pure URL and path scanner over visible terminal text. Returns non-overlapping
  /// matches sorted by UTF-16 `range.location`.
  public static func extractMatches(from text: String) -> [Match] {
    let ns = text as NSString
    let totalLen = ns.length
    guard totalLen > 0 else { return [] }
    let fullRange = NSRange(location: 0, length: totalLen)

    var claimed: [NSRange] = []
    var matches: [Match] = []

    for rule in rules {
      let found = rule.regex.matches(in: text, options: [], range: fullRange)
      for hit in found {
        let rawRange = hit.range
        guard rawRange.location != NSNotFound, rawRange.length > 0 else { continue }
        if rule.requiresLeadingBoundary
          && !hasValidLeadingBoundary(in: ns, before: rawRange.location)
        {
          continue
        }
        guard let trimmed = trimTrailingPunctuation(in: ns, range: rawRange) else { continue }
        if overlapsAny(trimmed, claimed) { continue }
        let matchedText = ns.substring(with: trimmed)
        claimed.append(trimmed)
        matches.append(
          Match(range: trimmed, text: matchedText, url: rule.normalizeURL(matchedText)))
        if matches.count >= maxLinksPerTextArea { break }
      }
      if matches.count >= maxLinksPerTextArea { break }
    }

    matches.sort { $0.range.location < $1.range.location }
    return matches
  }

  private static func hasValidLeadingBoundary(in ns: NSString, before location: Int) -> Bool {
    guard location > 0 else { return true }
    let prev = ns.character(at: location - 1)
    // Reject if preceded by an identifier/path/scheme character (e.g. inside a URL or word).
    if isWordOrPathPrefixUnit(prev) { return false }
    // Reject if preceded by `/` (e.g. `://` or `:/`).
    if prev == 47 { return false }
    return true
  }

  private static func isWordOrPathPrefixUnit(_ unit: unichar) -> Bool {
    (unit >= 48 && unit <= 57)  // 0-9
      || (unit >= 65 && unit <= 90)  // A-Z
      || (unit >= 97 && unit <= 122)  // a-z
      || unit == 95  // _
      || unit == 45  // -
      || unit == 46  // .
      || unit == 64  // @
      || unit == 126  // ~
  }

  /// Strips trailing sentence punctuation (`.,;:!?`) and unbalanced closing
  /// brackets/quotes while preserving balanced parentheses inside URLs
  /// (e.g. Wikipedia links).
  private static func trimTrailingPunctuation(in ns: NSString, range: NSRange) -> NSRange? {
    var length = range.length
    while length > 0 {
      let last = ns.character(at: range.location + length - 1)
      switch last {
      // ASCII: . , ; ! ? ' " ` > :
      case 46, 44, 59, 33, 63, 39, 34, 96, 62, 58:
        length -= 1
      // ASCII: )
      case 41:
        let slice = ns.substring(with: NSRange(location: range.location, length: length))
        let opens = slice.reduce(0) { $0 + ($1 == "(" ? 1 : 0) }
        let closes = slice.reduce(0) { $0 + ($1 == ")" ? 1 : 0) }
        if closes > opens {
          length -= 1
        } else {
          return NSRange(location: range.location, length: length)
        }
      // ASCII: ]
      case 93:
        let slice = ns.substring(with: NSRange(location: range.location, length: length))
        let opens = slice.reduce(0) { $0 + ($1 == "[" ? 1 : 0) }
        let closes = slice.reduce(0) { $0 + ($1 == "]" ? 1 : 0) }
        if closes > opens {
          length -= 1
        } else {
          return NSRange(location: range.location, length: length)
        }
      // ASCII: }
      case 125:
        let slice = ns.substring(with: NSRange(location: range.location, length: length))
        let opens = slice.reduce(0) { $0 + ($1 == "{" ? 1 : 0) }
        let closes = slice.reduce(0) { $0 + ($1 == "}" ? 1 : 0) }
        if closes > opens {
          length -= 1
        } else {
          return NSRange(location: range.location, length: length)
        }
      default:
        return NSRange(location: range.location, length: length)
      }
    }
    return nil
  }

  private static func overlapsAny(_ candidate: NSRange, _ claimed: [NSRange]) -> Bool {
    let cStart = candidate.location
    let cEnd = candidate.location + candidate.length
    for existing in claimed {
      let eStart = existing.location
      let eEnd = existing.location + existing.length
      if cStart < eEnd && eStart < cEnd { return true }
    }
    return false
  }

  /// Reads the visible text slice of a terminal `AXTextArea` via
  /// `AXVisibleCharacterRange` + `AXStringForRange` (falling back to slicing
  /// small `AXValue` strings only if `AXStringForRange` is unsupported),
  /// resolves each link's screen rect via `AXBoundsForRange`, and emits
  /// `FlashTerminalLink` targets strictly clipped to `clipRegions`.
  static func extractTargets(
    from element: AXUIElement,
    textAreaVisibleFrame: CGRect,
    visibleRegions: [CGRect]?,
    pid: pid_t,
    bundleIdentifier: String,
    screenH: CGFloat,
    idPrefix: String,
    providerID: String,
    cancellationToken: WalkCancellationToken?
  ) -> [JumpTarget] {
    if cancellationToken?.isCancelled == true { return [] }
    guard let visibleRange = AXAttribute.visibleCharacterRange(element),
      visibleRange.location >= 0, visibleRange.length > 0
    else { return [] }

    let clampedLength = min(visibleRange.length, maxVisibleUTF16Length)
    let visibleText: String
    if let slice = AXAttribute.stringForRange(
      element, location: visibleRange.location, length: clampedLength)
    {
      visibleText = slice
    } else if visibleRange.location + clampedLength <= maxVisibleUTF16Length * 2,
      let full = AXAttribute.string(element, kAXValueAttribute as String)
    {
      let ns = full as NSString
      guard visibleRange.location < ns.length else { return [] }
      let len = min(clampedLength, ns.length - visibleRange.location)
      guard len > 0 else { return [] }
      visibleText = ns.substring(with: NSRange(location: visibleRange.location, length: len))
    } else {
      return []
    }

    if cancellationToken?.isCancelled == true { return [] }
    let matches = extractMatches(from: visibleText)
    guard !matches.isEmpty else { return [] }

    let clipRegions: [CGRect]
    if let visibleRegions {
      clipRegions = visibleRegions.compactMap { region -> CGRect? in
        let inter = region.intersection(textAreaVisibleFrame)
        guard !inter.isNull, inter.width >= 3, inter.height >= 3 else { return nil }
        return inter
      }
    } else {
      clipRegions = [textAreaVisibleFrame]
    }
    guard !clipRegions.isEmpty else { return [] }

    let baseLocation = visibleRange.location
    var resolved = [JumpTarget?](repeating: nil, count: matches.count)
    let width = min(matches.count, AccessibilityProvider.maxWalkWorkers)
    let cursor = OSAllocatedUnfairLock(initialState: 0)

    resolved.withUnsafeMutableBufferPointer { buf in
      nonisolated(unsafe) let slots = buf
      DispatchQueue.concurrentPerform(iterations: width) { _ in
        while cancellationToken?.isCancelled != true {
          let idx = cursor.withLock { next -> Int in
            let current = next
            next += 1
            return current
          }
          guard idx < matches.count else { break }
          let match = matches[idx]
          let absLoc = baseLocation + match.range.location
          let absLen = match.range.length
          guard
            let bounds = AXAttribute.boundsForRange(
              element, location: absLoc, length: absLen, screenH: screenH),
            bounds.width >= 3, bounds.height >= 3
          else { continue }

          guard
            let chosenFragment = TargetFinalizer.visibleFragment(
              frame: bounds,
              visibleFrame: bounds,
              isWindowChrome: false,
              isTextInput: false,
              in: clipRegions)
          else { continue }

          var anchorRect: CGRect?
          if bounds.height > AccessibilityProvider.singleLineWebControlMaxHeight {
            let firstChar = AXAttribute.boundsForRange(
              element, location: absLoc, length: 1, screenH: screenH)
            anchorRect = AccessibilityProvider.multilineAnchorRect(
              frame: bounds, visibleFrame: chosenFragment, firstChar: firstChar)
          }

          let capturedText = match.text
          let capturedFragment = chosenFragment
          let capturedElement = element
          let resolveClickPoint: (CGPoint) -> CGPoint? = { preferred in
            GeckoAccessibility.withTree(pid: pid, bundleIdentifier: bundleIdentifier) { _ in
              if let liveText = AXAttribute.stringForRange(
                capturedElement, location: absLoc, length: absLen),
                liveText != capturedText
              {
                return nil
              }
              guard
                let liveBounds = AXAttribute.boundsForRange(
                  capturedElement, location: absLoc, length: absLen, screenH: screenH)
              else { return nil }
              let clipped = liveBounds.intersection(capturedFragment)
              guard !clipped.isNull, clipped.width >= 3, clipped.height >= 3 else { return nil }
              return JumpTarget.relocatedClickPoint(
                preferred, from: capturedFragment, to: clipped)
            }
          }

          slots[idx] = JumpTarget(
            id: "ax-term-link-\(pid)-\(idPrefix)-\(idx)",
            frame: bounds,
            visibleFrame: chosenFragment == bounds ? nil : chosenFragment,
            anchorRect: anchorRect,
            role: JumpTarget.terminalLinkRole,
            accessibilityLabel: match.text,
            url: match.url,
            pid: pid,
            resolveClickPoint: resolveClickPoint,
            isTextInput: false,
            isWindowChrome: false,
            priority: .normal,
            providerID: providerID)
        }
      }
    }

    if cancellationToken?.isCancelled == true { return [] }
    return resolved.compactMap { $0 }
  }
}

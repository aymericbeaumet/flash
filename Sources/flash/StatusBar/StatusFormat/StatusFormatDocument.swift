import Foundation

enum StatusFormatAlignment: String, Equatable {
  case `default`, left, centre, right, notch

  /// `notch` is the physical-centre lane. tmux spells that lane `absolute-centre`.
  /// On the status bar `centre` is that same lane: the housing at the middle
  /// of the bar. A tmux row, including a widget line, still centres `centre`
  /// in the gap between its sides.
  static func parse(_ name: String) -> Self? {
    if name == "absolute-centre" { return .notch }
    return Self(rawValue: name)
  }

  var code: UInt64 {
    switch self {
    case .default: return 0
    case .left: return 1
    case .centre: return 2
    case .right: return 3
    case .notch: return 4
    }
  }

  init(code: UInt64) {
    switch code {
    case 1: self = .left
    case 2: self = .centre
    case 3: self = .right
    case 4: self = .notch
    default: self = .default
    }
  }
}

enum StatusFormatUnderline: String, Equatable {
  case single = "underscore"
  case double = "double-underscore"
  case curly = "curly-underscore"
  case dotted = "dotted-underscore"
  case dashed = "dashed-underscore"
  static let ordered: [Self] = [.single, .double, .curly, .dotted, .dashed]
  var bit: UInt8 { 1 << UInt8(code) }

  var code: UInt64 {
    switch self {
    case .single: return 0
    case .double: return 1
    case .curly: return 2
    case .dotted: return 3
    case .dashed: return 4
    }
  }

  init(code: UInt64) {
    switch code {
    case 1: self = .double
    case 2: self = .curly
    case 3: self = .dotted
    case 4: self = .dashed
    default: self = .single
    }
  }
}

enum StatusFormatList: String, Equatable {
  case off, on, focus
  case leftMarker = "left-marker"
  case rightMarker = "right-marker"

  var code: UInt64 {
    switch self {
    case .off: return 0
    case .on: return 1
    case .focus: return 2
    case .leftMarker: return 3
    case .rightMarker: return 4
    }
  }

  init(code: UInt64) {
    switch code {
    case 1: self = .on
    case 2: self = .focus
    case 3: self = .leftMarker
    case 4: self = .rightMarker
    default: self = .off
    }
  }
}

/// Pre-parsed body of a `#[...]` style marker. Static markers in compiled
/// templates compile once at program compile time; dynamic markers share a
/// bounded cache by body string.
struct CompiledStyleMarker: Equatable {
  enum DefaultAction: Equatable {
    case none, push, pop, set
  }

  enum Op: Equatable {
    case resetDefault
    case clearAttributes
    case noAttributes
    case ignore(Bool)
    case alignment(StatusFormatAlignment)
    case list(StatusFormatList)
    case clearRange
    case range(StatusFormatRange)
    case foreground(FlashStatusTextColor)
    case foregroundDefault
    case background(FlashStatusTextColor)
    case backgroundDefault
    case underlineColor(FlashStatusTextColor)
    case underlineColorDefault
    case fill(FlashStatusTextColor?)
    case width(StatusFormatWidth)
    case padding(Int)
    case link(String?)
    case clearPopup
    case inlinePopup(String)
    case namedPopup(String?)
    case pill(Bool)
    case shrink(Bool)
    case cycle(key: String?)
    case cycleBackward
    case noCycle
    case gauge(StatusFormatGauge.Kind)
    case clearGauge(isMeter: Bool)
    case attributes(
      enableFlags: UInt64, disableFlags: UInt64, enableUnderline: UInt8, disableUnderline: UInt8)
  }

  var ops: [Op]
  var defaultAction: DefaultAction
  var isValid: Bool
  var hasInlinePopup: Bool

  static let invalid = CompiledStyleMarker(
    ops: [], defaultAction: .none, isValid: false, hasInlinePopup: false)

  static func compile(_ body: String) -> Self {
    var ops: [Op] = []
    var defaultAction = DefaultAction.none
    var hasInlinePopup = false
    for rawSlice in body.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" }) {
      let raw = String(rawSlice)
      let token = raw.lowercased()
      let extensionToken = token.hasPrefix("link=") || token.hasPrefix("popup=")
      guard extensionToken || raw.utf8.count <= 255 else { return .invalid }
      if token == "default" {
        ops.append(.resetDefault)
      } else if token == "push-default" {
        defaultAction = .push
      } else if token == "pop-default" {
        defaultAction = .pop
      } else if token == "set-default" {
        defaultAction = .set
      } else if token == "none" {
        ops.append(.clearAttributes)
      } else if token == "noattr" {
        ops.append(.noAttributes)
      } else if token == "ignore" {
        ops.append(.ignore(true))
      } else if token == "noignore" {
        ops.append(.ignore(false))
      } else if token == "noalign" {
        ops.append(.alignment(.default))
      } else if token.hasPrefix("align=") {
        guard let value = StatusFormatAlignment.parse(String(token.dropFirst(6))),
          value != .default
        else { return .invalid }
        ops.append(.alignment(value))
      } else if token == "nolist" {
        ops.append(.list(.off))
      } else if token.hasPrefix("list=") {
        guard let value = StatusFormatList(rawValue: String(token.dropFirst(5))), value != .off
        else { return .invalid }
        ops.append(.list(value))
      } else if token == "norange" {
        ops.append(.clearRange)
      } else if token.hasPrefix("range=") {
        let parts = raw.dropFirst(6).split(
          separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count < 2 || !parts[1].isEmpty else { return .invalid }
        // tmux accepts an unknown range kind without changing the current range.
        if StatusFormatRange.Kind(rawValue: parts[0].lowercased()) == nil { continue }
        guard let range = StatusFormatStyleState.parseRange(String(raw.dropFirst(6))) else {
          return .invalid
        }
        ops.append(.range(range))
      } else if token.hasPrefix("fg=") || token.hasPrefix("bg=") || token.hasPrefix("us=") {
        let word = String(token.dropFirst(3))
        guard let color = FlashStatusTextColor.validated(word) else { return .invalid }
        if token.hasPrefix("fg=") {
          ops.append(word == "default" ? .foregroundDefault : .foreground(color))
        } else if token.hasPrefix("bg=") {
          if word == "default" {
            ops.append(.backgroundDefault)
          } else {
            ops.append(.background(word == "terminal" ? .defaultBackground : color))
          }
        } else {
          ops.append(word == "default" ? .underlineColorDefault : .underlineColor(color))
        }
      } else if token.hasPrefix("fill=") {
        let word = String(token.dropFirst(5))
        guard let color = FlashStatusTextColor.validated(word) else { return .invalid }
        let resolved: FlashStatusTextColor? =
          word == "default" ? nil : word == "terminal" ? .defaultBackground : color
        ops.append(.fill(resolved))
      } else if token.hasPrefix("width=") {
        let percent = token.hasSuffix("%")
        let word = String(token.dropFirst(6).dropLast(percent ? 1 : 0))
        guard let value = StatusFormatNumber.unsigned(word), !percent || value <= 100 else {
          return .invalid
        }
        ops.append(.width(StatusFormatWidth(value: value, percentage: percent)))
      } else if token.hasPrefix("pad=") {
        guard let value = StatusFormatNumber.unsigned(String(token.dropFirst(4))) else {
          return .invalid
        }
        ops.append(.padding(Int(value)))
      } else if token.hasPrefix("link=") {
        let value = String(raw.dropFirst(5))
        ops.append(.link(value.isEmpty ? nil : value))
      } else if token == "nolink" {
        ops.append(.link(nil))
      } else if token == "nopopup" {
        ops.append(.clearPopup)
      } else if token.hasPrefix("popup=") {
        let value = String(raw.dropFirst(6))
        if value.hasPrefix("inline:") {
          let encoded = String(value.dropFirst(7))
          guard !encoded.isEmpty, encoded.utf8.count <= PluginProtocol.maxInlinePreviewBytes,
            let content = encoded.removingPercentEncoding, !content.isEmpty
          else {
            FlashLog.debug(
              "[statusbar] inline_popup_rejected",
              fields: ["encoded_bytes": String(encoded.utf8.count)],
              source: "core:StatusFormatDocument.popup")
            return .invalid
          }
          hasInlinePopup = true
          ops.append(.inlinePopup(content))
        } else {
          ops.append(.namedPopup(value.isEmpty ? nil : value))
        }
      } else if token == "label" {
        ops.append(.foreground(.label))
      } else if token == "nolabel" {
        ops.append(.foregroundDefault)
      } else if token == "pill" {
        ops.append(.pill(true))
      } else if token == "nopill" {
        ops.append(.pill(false))
      } else if token == "shrink" {
        ops.append(.shrink(true))
      } else if token == "noshrink" {
        ops.append(.shrink(false))
      } else if token == "cyc" {
        ops.append(.cycle(key: nil))
      } else if token.hasPrefix("cyc=") {
        let key = String(raw.dropFirst(4))
        guard !key.isEmpty else { return .invalid }
        ops.append(.cycle(key: key))
      } else if token == "cycback" {
        ops.append(.cycleBackward)
      } else if token == "nocyc" {
        ops.append(.noCycle)
      } else if token.hasPrefix("meter=") || token == "spark" || token.hasPrefix("spark=") {
        guard let kind = StatusFormatGauge.kind(token: token) else { return .invalid }
        ops.append(.gauge(kind))
      } else if token == "nometer" || token == "nospark" {
        ops.append(.clearGauge(isMeter: token == "nometer"))
      } else {
        let enabled = !token.hasPrefix("no")
        let attributes = enabled ? token : String(token.dropFirst(2))
        if attributes == "none" || attributes == "default" { continue }
        guard attributes.first != "|", attributes.last != "|" else { return .invalid }
        var enableFlags: UInt64 = 0
        var disableFlags: UInt64 = 0
        var enableUnderline: UInt8 = 0
        var disableUnderline: UInt8 = 0
        for attribute in attributes.split(separator: "|") {
          let bit: UInt64?
          switch attribute {
          case "bright", "bold": bit = FlashStatusTextSegment.FlagBit.bold
          case "dim": bit = FlashStatusTextSegment.FlagBit.dim
          case "italics": bit = FlashStatusTextSegment.FlagBit.italics
          case "reverse": bit = FlashStatusTextSegment.FlagBit.reverse
          case "blink": bit = FlashStatusTextSegment.FlagBit.blink
          case "hidden": bit = FlashStatusTextSegment.FlagBit.hidden
          case "overline": bit = FlashStatusTextSegment.FlagBit.overline
          case "strikethrough": bit = FlashStatusTextSegment.FlagBit.strikethrough
          case "acs": bit = FlashStatusTextSegment.FlagBit.alternateCharacterSet
          case "breathing": bit = FlashStatusTextSegment.FlagBit.breathing
          default: bit = nil
          }
          if let bit {
            if enabled { enableFlags |= bit } else { disableFlags |= bit }
          } else {
            guard let underline = StatusFormatUnderline(rawValue: String(attribute)) else {
              return .invalid
            }
            if enabled {
              enableUnderline |= underline.bit
            } else {
              disableUnderline |= underline.bit
            }
          }
        }
        ops.append(
          .attributes(
            enableFlags: enableFlags, disableFlags: disableFlags,
            enableUnderline: enableUnderline, disableUnderline: disableUnderline))
      }
    }
    return CompiledStyleMarker(
      ops: ops, defaultAction: defaultAction, isValid: true, hasInlinePopup: hasInlinePopup)
  }
}

/// Bounded memo of compiled dynamic style marker bodies (`#[...]`).
final class StatusFormatStyleCache: @unchecked Sendable {
  static let shared = StatusFormatStyleCache()
  private let cache = StatusFormatBoundedCache<String, CompiledStyleMarker>(
    maxEntries: 512, maxBytes: 131_072, maxEntryBytes: 16_384)

  func marker(for body: String) -> CompiledStyleMarker {
    cache.value(for: body, size: body.utf8.count) {
      CompiledStyleMarker.compile(body)
    }
  }
}

/// Pre-tokenized segment of a fragment whose `#` markers are self-contained.
enum StatusFormatChunk: Equatable {
  case plain(String)
  case escapedHashes(raw: String, text: String)
  case style(raw: String, marker: CompiledStyleMarker)

  /// Splits `text` into pre-tokenized chunks if it contains no trailing `#`
  /// and no unclosed `#[` marker; returns `nil` when a cross-fragment `#`
  /// boundary or unclosed marker requires the whole-string fallback parser.
  static func tokenize(_ text: String, allowTrailingHash: Bool = false) -> [StatusFormatChunk]? {
    if !text.utf8.contains(35) {
      return text.isEmpty ? [] : [.plain(text)]
    }
    let bytes = Array(text.utf8)
    var chunks: [StatusFormatChunk] = []
    var index = 0
    var plainStart = 0
    func flushPlain(_ end: Int) {
      guard end > plainStart else { return }
      chunks.append(.plain(String(decoding: bytes[plainStart..<end], as: UTF8.self)))
    }
    while index < bytes.count {
      guard bytes[index] == 35 else {
        index += 1
        continue
      }
      flushPlain(index)
      let start = index
      while index < bytes.count, bytes[index] == 35 { index += 1 }
      if !allowTrailingHash, index == bytes.count { return nil }
      let count = index - start
      let marker = index < bytes.count && bytes[index] == 91
      let hashes = marker ? count / 2 : (count + 1) / 2
      if hashes > 0 {
        let rawHashes = marker && count % 2 == 1 ? count - 1 : count
        if rawHashes == hashes {
          chunks.append(.plain(String(repeating: "#", count: hashes)))
        } else {
          chunks.append(
            .escapedHashes(
              raw: String(repeating: "#", count: rawHashes),
              text: String(repeating: "#", count: hashes)))
        }
      }
      if marker, count % 2 == 1 {
        guard let end = StatusFormatSyntax.find(bytes, from: index + 1, delimiters: [93]) else {
          return nil
        }
        let raw = String(decoding: bytes[(index - 1)...end], as: UTF8.self)
        let body = String(decoding: bytes[(index + 1)..<end], as: UTF8.self)
        chunks.append(.style(raw: raw, marker: StatusFormatStyleCache.shared.marker(for: body)))
        index = end + 1
      }
      plainStart = index
    }
    flushPlain(bytes.count)
    return chunks
  }
}

struct StatusFormatRange: Equatable {
  enum Kind: String, Equatable { case left, right, control, pane, window, session, user }
  var kind: Kind
  var argument: String = ""
}

struct StatusFormatWidth: Equatable {
  var value: UInt32
  var percentage: Bool
}

/// Expanded formats become a document once, in output order. The same runs feed
/// bar drawing, hit testing and terminal document conversion.
struct StatusFormatDocument: Equatable, Sendable {
  var runs: [FlashStatusTextSegment]

  /// `lineBreaksResetAlignment` parses stacked status lines (a desktop
  /// widget): each `\n` returns alignment to the default, so every line
  /// starts in its own left section, while colours and attributes carry on.
  static func parse(
    _ evaluation: StatusFormatEvaluation,
    defaultForeground: FlashStatusTextColor = .defaultForeground,
    lineBreaksResetAlignment: Bool = false
  ) -> Self {
    let fragments = evaluation.fragments
    // Fast per-fragment path: avoids joining `evaluation.text`, building the
    // byte-location index, and splitting text into per-character `Piece`s.
    // Falls back to the whole-string path only if a fragment has a trailing `#`
    // before another fragment or an unclosed `#[` marker (e.g. `#[fg=#{c}]`).
    var lastNonEmptyIndex = -1
    for index in fragments.indices where !fragments[index].text.isEmpty {
      lastNonEmptyIndex = index
    }
    var resolvedChunks: [[StatusFormatChunk]?] = []
    var canUseFastPath = true
    if lastNonEmptyIndex >= 0 {
      resolvedChunks.reserveCapacity(fragments.count)
      for index in fragments.indices {
        let fragment = fragments[index]
        if fragment.text.isEmpty {
          resolvedChunks.append(nil)
          continue
        }
        if let precompiled = fragment.precompiled {
          resolvedChunks.append(precompiled)
          continue
        }
        if !fragment.text.utf8.contains(35) {
          resolvedChunks.append(nil)
          continue
        }
        let isLast = index == lastNonEmptyIndex
        if let chunks = StatusFormatChunk.tokenize(fragment.text, allowTrailingHash: isLast) {
          resolvedChunks.append(chunks)
        } else {
          canUseFastPath = false
          break
        }
      }
    }

    var state = StatusFormatStyleState(defaultForeground: defaultForeground)
    var runs: [FlashStatusTextSegment] = []
    runs.reserveCapacity(fragments.count * 2)
    var inlineCounts: [String: Int] = [:]

    func appendText(
      _ text: String, origin: StatusFormatSpan, isModeLabel: Bool
    ) {
      guard !text.isEmpty else { return }
      func emitPiece(_ slice: String) {
        var run = state.current
        run.text = run.alternateCharacterSet ? alternateCharacters(slice) : slice
        run.origin = origin
        run.isModeLabel = isModeLabel
        if let last = runs.last, last.hasSameStyle(as: run) {
          runs[runs.count - 1].text += run.text
        } else {
          runs.append(run)
        }
      }
      if lineBreaksResetAlignment, text.utf8.contains(10) {
        var start = text.startIndex
        var cursor = start
        while cursor < text.endIndex {
          if text[cursor] == "\n" {
            let after = text.index(after: cursor)
            emitPiece(String(text[start..<after]))
            state.current.alignment = .default
            start = after
            cursor = after
          } else {
            cursor = text.index(after: cursor)
          }
        }
        if start < text.endIndex { emitPiece(String(text[start..<text.endIndex])) }
      } else {
        emitPiece(text)
      }
    }

    func applyMarker(_ compiled: CompiledStyleMarker, origin: StatusFormatSpan) {
      guard state.apply(compiled) else { return }
      if compiled.hasInlinePopup, let content = state.current.popupContent, !content.isEmpty {
        let count = inlineCounts[origin.identity, default: 0]
        inlineCounts[origin.identity] = count + 1
        state.current.popup = "inline-" + stableID("\(origin.identity):\(count)")
      }
      var boundary = state.current
      boundary.origin = origin
      boundary.isStyleBoundary = true
      boundary.text = ""
      runs.append(boundary)
    }

    if canUseFastPath {
      for index in fragments.indices {
        let fragment = fragments[index]
        if fragment.text.isEmpty {
          if fragment.isModeLabel {
            var run = state.current
            run.text = ""
            run.origin = fragment.span
            run.isModeLabel = true
            runs.append(run)
          }
          continue
        }
        if let chunks = resolvedChunks[index] {
          for chunk in chunks {
            switch chunk {
            case .plain(let text):
              appendText(text, origin: fragment.span, isModeLabel: fragment.isModeLabel)
            case .escapedHashes(let raw, let text):
              appendText(
                state.current.ignore ? raw : text, origin: fragment.span,
                isModeLabel: fragment.isModeLabel)
            case .style(let raw, let marker):
              if state.current.ignore {
                appendText(raw, origin: fragment.span, isModeLabel: fragment.isModeLabel)
              } else {
                applyMarker(marker, origin: fragment.span)
              }
            }
          }
        } else {
          // No `#` byte anywhere in this fragment: skip all style scanning.
          appendText(fragment.text, origin: fragment.span, isModeLabel: fragment.isModeLabel)
        }
      }
      return Self(runs: StatusFormatGauge.render(runs))
    }

    // Whole-string fallback for cross-fragment `#` boundaries or unclosed `#[`.
    let raw = evaluation.text
    var locations: [(range: Range<Int>, fragment: StatusFormatFragment)] = []
    locations.reserveCapacity(fragments.count)
    var emptyModeLabels: [Int: [StatusFormatSpan]] = [:]
    var offset = 0
    for fragment in fragments {
      let byteCount = fragment.text.utf8.count
      locations.append((offset..<(offset + byteCount), fragment))
      if fragment.isModeLabel, fragment.text.isEmpty {
        emptyModeLabels[offset, default: []].append(fragment.span)
      }
      offset += byteCount
    }
    func appendEmptyModeLabels(at offset: Int) {
      for span in emptyModeLabels[offset] ?? [] {
        var run = state.current
        run.text = ""
        run.origin = span
        run.isModeLabel = true
        runs.append(run)
      }
    }
    var locationCursor = 0
    for piece in StatusFormatCells.pieces(raw) {
      let lower = piece.bytes.lowerBound
      appendEmptyModeLabels(at: lower)
      while locationCursor < locations.count, locations[locationCursor].range.upperBound <= lower {
        locationCursor += 1
      }
      let fragment =
        locationCursor < locations.count && locations[locationCursor].range.contains(lower)
        ? locations[locationCursor].fragment : nil
      let origin = fragment?.span ?? StatusFormatSpan(origin: .init(), bytes: piece.bytes)
      if piece.style, !state.current.ignore {
        let body = String(piece.raw.dropFirst(2).dropLast())
        applyMarker(StatusFormatStyleCache.shared.marker(for: body), origin: origin)
        continue
      }
      let text = state.current.ignore ? piece.raw : piece.text
      appendText(text, origin: origin, isModeLabel: fragment?.isModeLabel ?? false)
    }
    appendEmptyModeLabels(at: raw.utf8.count)
    return Self(runs: StatusFormatGauge.render(runs))
  }

  /// Parsing is pure, and the same popup bodies and lane texts come back
  /// every tick, so a parse of a string is memoized (bounded) by its inputs.
  static func parse(
    _ raw: String, origin: StatusFormatOrigin = .init(),
    defaultForeground: FlashStatusTextColor = .defaultForeground
  ) -> Self {
    StatusFormatDocumentCache.shared.document(
      raw: raw, origin: origin, defaultForeground: defaultForeground
    ) {
      parse(
        StatusFormatEvaluation(fragments: [
          .init(text: raw, span: .init(origin: origin, bytes: 0..<raw.utf8.count))
        ]), defaultForeground: defaultForeground)
    }
  }

  func aligned(_ alignment: StatusFormatAlignment) -> [FlashStatusTextSegment] {
    runs.filter { $0.alignment == alignment || (alignment == .left && $0.alignment == .default) }
  }

  /// One document per `\n`-separated line, each laid out as its own tmux
  /// status line. A line after the first opens with a style boundary carrying
  /// the style in effect at the break, so colours, attributes and `fill`
  /// continue while alignment starts again in the left section (parse with
  /// `lineBreaksResetAlignment` so markers later on the line agree). `\r` is
  /// dropped, and blank lines at either edge are trimmed as popups trim them.
  func lines() -> [StatusFormatDocument] {
    var lines: [[FlashStatusTextSegment]] = [[]]
    for run in runs {
      guard !run.isStyleBoundary else {
        lines[lines.count - 1].append(run)
        continue
      }
      let parts = run.text.unicodeScalars.split(
        separator: "\n", omittingEmptySubsequences: false)
      for (index, part) in parts.enumerated() {
        var piece = run
        if index > 0 {
          piece.alignment = .default
          piece.isModeLabel = false
          var boundary = piece
          boundary.text = ""
          boundary.isStyleBoundary = true
          lines.append([boundary])
        }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: part.lazy.filter { $0 != "\r" })
        piece.text = String(scalars)
        guard !piece.text.isEmpty || (parts.count == 1 && run.isModeLabel) else { continue }
        lines[lines.count - 1].append(piece)
      }
    }
    func isBlank(_ line: [FlashStatusTextSegment]) -> Bool {
      !line.contains { !$0.isStyleBoundary && (!$0.text.isEmpty || $0.isModeLabel) }
    }
    while let first = lines.first, isBlank(first) { lines.removeFirst() }
    while let last = lines.last, isBlank(last) { lines.removeLast() }
    return lines.map(StatusFormatDocument.init(runs:))
  }

  /// Cells the line's text occupies before alignment or clipping: the width a
  /// widget sized to its content needs for this line.
  var naturalColumns: Int {
    runs.reduce(0) { total, run in
      run.isStyleBoundary ? total : total + StatusFormatCells.width(run.text, styles: false)
    }
  }

  static func serialize(_ runs: [FlashStatusTextSegment]) -> String {
    runs.map { run in
      var style = [
        "default", "fg=\(run.foreground.markerValue)", "bg=\(run.background.markerValue)",
      ]
      for (name, enabled) in [
        ("bold", run.bold), ("italics", run.italics), ("dim", run.dim),
        ("reverse", run.reverse), ("blink", run.blink), ("breathing", run.breathing),
        ("hidden", run.hidden), ("overline", run.overline), ("strikethrough", run.strikethrough),
      ] where enabled {
        style.append(name)
      }
      if run.underline { style.append(run.underlineStyle.rawValue) }
      style.append(run.link.map { "link=\($0)" } ?? "nolink")
      style.append(run.range.map { "range=user|\($0)" } ?? "norange")
      if let popup = run.popupContent {
        let encoded = popup.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        style.append("popup=inline:\(encoded)")
      } else {
        style.append(run.popup.map { "popup=\($0)" } ?? "nopopup")
      }
      style.append(run.pill ? "pill" : "nopill")
      style.append(run.shrink ? "shrink" : "noshrink")
      style.append(run.cycle ? run.cycleKey.map { "cyc=\($0)" } ?? "cyc" : "nocyc")
      if run.cycle && run.cycleBackward { style.append("cycback") }
      return "#[\(style.joined(separator: ","))]"
        + run.text.replacingOccurrences(of: "#", with: "##")
    }.joined()
  }

  /// The named popups a format's `#[…]` markers open (`popup=<name>`; inline
  /// popups carry their own content and have no name).
  static func popupNames(in format: String) -> Set<String> {
    var names = Set<String>()
    for token in styleTokens(in: format) where token.lowercased().hasPrefix("popup=") {
      let name = String(token.dropFirst(6))
      if !name.isEmpty, !name.lowercased().hasPrefix("inline:") { names.insert(name) }
    }
    return names
  }

  /// Every token of a format's literal `#[…]` style markers, in order.
  static func styleTokens(in format: String) -> [String] {
    var tokens: [String] = []
    var rest = format[...]
    while let open = rest.range(of: "#[") {
      guard let close = rest[open.upperBound...].firstIndex(of: "]") else { break }
      tokens += StatusFormatStyleState.tokens(String(rest[open.upperBound..<close]))
      rest = rest[rest.index(after: close)...]
    }
    return tokens
  }

  static func stableID(_ source: String) -> String {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in source.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
    return String(hash, radix: 16)
  }

  private static func alternateCharacters(_ text: String) -> String {
    let mapping: [Character: Character] = [
      "j": "┘", "k": "┐", "l": "┌", "m": "└", "n": "┼", "q": "─", "t": "├",
      "u": "┤", "v": "┴", "w": "┬", "x": "│", "a": "▒", "f": "°", "g": "±",
      "~": "·", ",": "←", "+": "→", ".": "↓", "-": "↑", "0": "█",
    ]
    return String(text.map { mapping[$0] ?? $0 })
  }
}

extension FlashStatusTextColor {
  var markerValue: String {
    switch self {
    case .defaultForeground, .defaultBackground: return "default"
    case .palette(let index): return "colour\(index)"
    case .rgb(let rgb): return String(format: "#%06x", rgb)
    case .label: return "label"
    }
  }
}

struct StatusFormatStyleState {
  private var base: FlashStatusTextSegment
  private var currentDefault: FlashStatusTextSegment
  var current: FlashStatusTextSegment
  private var gaugeRegions = 0

  init(defaultForeground: FlashStatusTextColor = .defaultForeground) {
    let value = FlashStatusTextSegment(text: "", foreground: defaultForeground)
    base = value
    currentDefault = value
    current = value
  }

  static func tokens(_ body: String) -> [String] {
    body.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" }).map(String.init)
  }

  /// A malformed style leaves the preceding style intact, including all tokens
  /// earlier in the same marker. A pushed default saves the pre-marker style.
  @discardableResult
  mutating func apply(_ body: String) -> Bool {
    apply(StatusFormatStyleCache.shared.marker(for: body))
  }

  @discardableResult
  mutating func apply(_ compiled: CompiledStyleMarker) -> Bool {
    guard compiled.isValid else { return false }
    let previous = current
    var candidate = current
    var regions = gaugeRegions
    for op in compiled.ops {
      switch op {
      case .resetDefault:
        Self.copyAppearance(currentDefault, into: &candidate)
      case .clearAttributes:
        Self.clearAttributes(&candidate)
      case .noAttributes:
        candidate.noAttributes = true
      case .ignore(let enabled):
        candidate.ignore = enabled
      case .alignment(let alignment):
        candidate.alignment = alignment
      case .list(let list):
        candidate.list = list
      case .clearRange:
        candidate.nativeRange = nil
        candidate.range = nil
      case .range(let range):
        candidate.nativeRange = range
        candidate.range = range.kind == .user ? range.argument : nil
      case .foreground(let color):
        candidate.foreground = color
      case .foregroundDefault:
        candidate.foreground = currentDefault.foreground
      case .background(let color):
        candidate.background = color
      case .backgroundDefault:
        candidate.background = currentDefault.background
      case .underlineColor(let color):
        candidate.underlineColor = color
      case .underlineColorDefault:
        candidate.underlineColor = currentDefault.underlineColor
      case .fill(let color):
        candidate.fill = color
      case .width(let width):
        candidate.width = width
      case .padding(let padding):
        candidate.padding = padding
      case .link(let link):
        candidate.link = link
      case .clearPopup:
        candidate.popup = nil
        candidate.popupContent = nil
      case .inlinePopup(let content):
        candidate.popup = "inline"
        candidate.popupContent = content
      case .namedPopup(let name):
        candidate.popup = name
        candidate.popupContent = nil
      case .pill(let enabled):
        candidate.pill = enabled
      case .shrink(let enabled):
        candidate.shrink = enabled
      case .cycle(let key):
        candidate.cycle = true
        candidate.cycleKey = key
        candidate.cycleBackward = false
      case .cycleBackward:
        guard candidate.cycle else { return false }
        candidate.cycleBackward = true
      case .noCycle:
        candidate.cycle = false
        candidate.cycleKey = nil
        candidate.cycleBackward = false
      case .gauge(let kind):
        regions += 1
        candidate.gauge = StatusFormatGauge(kind: kind, region: regions)
      case .clearGauge(let isMeter):
        if candidate.gauge?.isMeter == isMeter { candidate.gauge = nil }
      case .attributes(let enableFlags, let disableFlags, let enableUnderline, let disableUnderline):
        candidate.flags = (candidate.flags | enableFlags) & ~disableFlags
        if enableUnderline != 0 || disableUnderline != 0 {
          candidate.underlineMask = (candidate.underlineMask | enableUnderline) & ~disableUnderline
        }
      }
    }
    let cleared =
      (previous.underlineMask & ~candidate.underlineMask) != 0
      || ((previous.flags & FlashStatusTextSegment.FlagBit.tmuxAttributeMask) & ~candidate.flags)
        != 0
    let underlineChanges =
      cleared ? candidate.underlineMask : candidate.underlineMask & ~previous.underlineMask
    if underlineChanges != 0,
      let underline = StatusFormatUnderline.ordered.first(where: { underlineChanges & $0.bit != 0 })
    {
      candidate.underlineStyle = underline
    }
    candidate.underline = candidate.underlineMask != 0
    current = candidate
    gaugeRegions = regions
    switch compiled.defaultAction {
    case .push: currentDefault = previous
    case .pop: currentDefault = base
    case .set:
      base = previous
      currentDefault = previous
    case .none: break
    }
    return true
  }

  private static func copyAppearance(
    _ source: FlashStatusTextSegment, into target: inout FlashStatusTextSegment
  ) {
    target.copyAppearance(from: source)
  }

  private static func clearAttributes(_ target: inout FlashStatusTextSegment) {
    target.clearAttributes()
  }

  static func parseRange(_ raw: String) -> StatusFormatRange? {
    let parts = raw.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
    guard let first = parts.first, let kind = StatusFormatRange.Kind(rawValue: first.lowercased())
    else { return nil }
    if kind == .left || kind == .right { return parts.count == 1 ? .init(kind: kind) : nil }
    guard parts.count == 2 else { return nil }
    let argument = String(parts[1])
    if kind == .user {
      return .init(kind: kind, argument: String(decoding: argument.utf8.prefix(15), as: UTF8.self))
    }
    let prefix = kind == .pane ? "%" : kind == .session ? "$" : ""
    guard argument.hasPrefix(prefix),
      let value = StatusFormatNumber.unsigned(String(argument.dropFirst(prefix.count))),
      kind != .control || value <= 9
    else { return nil }
    return .init(kind: kind, argument: prefix + String(value))
  }
}

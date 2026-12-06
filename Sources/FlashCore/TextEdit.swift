/// A Vim operator in engaged editable text (`[mode.text.mappings]`).
/// Pure value: `TextEditEngine` computes exact UTF-16 ranges and replacement
/// strings over a `TextBuffer`, and the host applies them only through the
/// app's own editing keys (`clipboard cut`/`copy`/`paste`, `input delete_*`)
/// and transient pasteboard loans so native undo stays intact.
public enum TextOperator: String, CaseIterable, Hashable, Sendable {
  /// `d`: delete motion / object / line into register.
  case delete
  /// `c`: delete motion / object / line into register, then enter INSERT.
  case change
  /// `y`: yank motion / object / line into register (no text mutation).
  case yank
  /// `>`: indent lines by two spaces per count.
  case indent
  /// `<`: outdent lines by up to two spaces (or one tab) per count.
  case outdent
  /// `gu`: lowercase range.
  case lowercase
  /// `gU`: uppercase range.
  case uppercase
  /// `g~`: toggle character case in range.
  case toggleCase = "toggle_case"

  /// Short single-byte code for compact `PendingInput` encoding.
  public var pendingCode: Character {
    switch self {
    case .delete: return "d"
    case .change: return "c"
    case .yank: return "y"
    case .indent: return ">"
    case .outdent: return "<"
    case .lowercase: return "u"
    case .uppercase: return "U"
    case .toggleCase: return "~"
    }
  }

  public init?(pendingCode: Character) {
    switch pendingCode {
    case "d": self = .delete
    case "c": self = .change
    case "y": self = .yank
    case ">": self = .indent
    case "<": self = .outdent
    case "u": self = .lowercase
    case "U": self = .uppercase
    case "~": self = .toggleCase
    default: return nil
    }
  }

  /// Display prefix shown in the mode pill while awaiting the target.
  public var displayPrefix: String {
    switch self {
    case .delete: return "d"
    case .change: return "c"
    case .yank: return "y"
    case .indent: return ">"
    case .outdent: return "<"
    case .lowercase: return "gu"
    case .uppercase: return "gU"
    case .toggleCase: return "g~"
    }
  }

  /// The key that doubles this operator to act on whole lines (`dd`, `cc`,
  /// `yy`, `>>`, `<<`, `guu`, `gUU`, `g~~`).
  public var doubleKey: Character {
    switch self {
    case .delete: return "d"
    case .change: return "c"
    case .yank: return "y"
    case .indent: return ">"
    case .outdent: return "<"
    case .lowercase: return "u"
    case .uppercase: return "U"
    case .toggleCase: return "~"
    }
  }

  /// Whether this operator reads a `"<reg>` prefix.
  public var takesRegister: Bool {
    self == .delete || self == .change || self == .yank
  }

  /// Whether this operator always acts on whole lines (`>` and `<`).
  public var isAlwaysLinewise: Bool {
    self == .indent || self == .outdent
  }

  /// Whether this operator transforms the selected text in place.
  public var isTransform: Bool {
    switch self {
    case .indent, .outdent, .lowercase, .uppercase, .toggleCase: return true
    case .delete, .change, .yank: return false
    }
  }

  /// Whether this operator mutates text (and therefore repeats on `.`).
  public var mutatesText: Bool { self != .yank }

  /// Human-readable verb for mapping explanations.
  public var verb: String {
    switch self {
    case .delete: return "Deletes"
    case .change: return "Changes"
    case .yank: return "Yanks"
    case .indent: return "Indents"
    case .outdent: return "Outdents"
    case .lowercase: return "Lowercases"
    case .uppercase: return "Uppercases"
    case .toggleCase: return "Toggles the case of"
    }
  }
}

/// What a `TextOperator` spans.
public enum TextOperatorTarget: Hashable, Sendable {
  /// Whole lines (`dd`, `cc`, `yy`, `>>`, `<<`, `guu`, `gUU`, `g~~`, `S`).
  case line
  /// Cursor to end of line (`D`, `C`, `Y`, `count - 1` lines down).
  case lineEnd
  /// A Vim motion (`dw`, `c$`, `yt,`, `dG`, `d%`, `dj`, ...).
  case motion(TextMotion)
  /// A Vim text object (`diw`, `ci"`, `ya(`, `>ip`, `gUis`, ...).
  case object(TextObject)
}

/// The resolved UTF-16 range and register payload for an operator step.
public struct TextEditSpan: Equatable, Sendable {
  /// The UTF-16 range to select in the app's element before acting.
  public let range: Range<Int>
  /// Whether the span is linewise (governs numbered delete register rotation
  /// `"1`–`"9` and line-preserving behavior for `cc`).
  public let linewise: Bool
  /// The substring recorded into the target register for `d` / `c` / `y`.
  public let yankText: String

  public init(range: Range<Int>, linewise: Bool, yankText: String) {
    self.range = range
    self.linewise = linewise
    self.yankText = yankText
  }
}

/// Pure Vim range resolution and text transformation rules over `TextBuffer`.
public enum TextEditEngine {
  /// Default indentation width in spaces (`>` and `<`). Spaces are used rather
  /// than Tab so indenting in macOS forms and web editors never shifts focus.
  public static let indentWidth = 2

  /// Extracts a UTF-16 slice of `buffer` as a `String`.
  public static func substring(_ range: Range<Int>, in buffer: TextBuffer) -> String {
    let lower = min(max(range.lowerBound, 0), buffer.length)
    let upper = min(max(range.upperBound, lower), buffer.length)
    guard lower < upper else { return "" }
    return String(decoding: buffer.units[lower..<upper], as: UTF16.self)
  }

  /// Resolves an operator + target from UTF-16 `cursor` with `count` (>= 1).
  /// Returns `nil` when nothing matches (e.g. missing quote/pair, no char
  /// match, empty text on `d`/`y`/transforms; `cc`/`S` on an empty line returns
  /// an empty range at `line.start` so `cc` still enters INSERT on that line!).
  public static func span(
    for op: TextOperator, target: TextOperatorTarget, count: Int, from cursor: Int,
    in buffer: TextBuffer, visible: Range<Int>? = nil, isRepeat: Bool = false
  ) -> TextEditSpan? {
    let times = max(count, 1)
    if buffer.length == 0 {
      if op == .change, target == .line || target == .lineEnd {
        return TextEditSpan(range: 0..<0, linewise: target == .line, yankText: "")
      }
      return nil
    }
    let clamped = buffer.characterStart(atOrBefore: min(max(cursor, 0), buffer.length))
    switch target {
    case .line:
      return lineSpan(for: op, count: times, from: clamped, in: buffer)
    case .lineEnd:
      return lineEndSpan(for: op, count: times, from: clamped, in: buffer)
    case .object(let object):
      return objectSpan(for: op, object: object, count: times, from: clamped, in: buffer)
    case .motion(let motion):
      return motionSpan(
        for: op, motion: motion, count: times, from: clamped, in: buffer, visible: visible,
        isRepeat: isRepeat)
    }
  }

  /// `x` (forward) or `X` (backward) range of up to `count` characters on the
  /// current line (never crossing a line break, matching Vim `:help x` / `X`).
  public static func charSpan(
    forward: Bool, count: Int, from cursor: Int, in buffer: TextBuffer
  ) -> Range<Int>? {
    guard buffer.length > 0 else { return nil }
    let times = max(count, 1)
    let line = buffer.line(containing: min(max(cursor, 0), buffer.length))
    let spans = buffer.characters(of: line)
    guard !spans.isEmpty else { return nil }
    let start = buffer.characterStart(atOrBefore: min(max(cursor, line.start), line.end))
    if forward {
      guard let firstIndex = spans.firstIndex(where: { $0.offset >= start }) else { return nil }
      let lastIndex = min(firstIndex + times - 1, spans.count - 1)
      return spans[firstIndex].offset..<spans[lastIndex].end
    } else {
      let before = spans.prefix { $0.offset < start }
      guard !before.isEmpty else { return nil }
      let firstIndex = max(before.count - times, 0)
      return before[firstIndex].offset..<before[before.count - 1].end
    }
  }

  /// `r{char}` range in engaged text: requires at least `count` characters
  /// remaining on the current line, matching Vim `:help r` (`3rx` on `"ab"` is
  /// a no-op).
  public static func replaceSpan(
    count: Int, from cursor: Int, in buffer: TextBuffer
  ) -> Range<Int>? {
    guard buffer.length > 0 else { return nil }
    let times = max(count, 1)
    let line = buffer.line(containing: min(max(cursor, 0), buffer.length))
    let spans = buffer.characters(of: line)
    let start = buffer.characterStart(atOrBefore: min(max(cursor, line.start), line.end))
    guard let firstIndex = spans.firstIndex(where: { $0.offset == start }),
      firstIndex + times <= spans.count
    else { return nil }
    return spans[firstIndex].offset..<spans[firstIndex + times - 1].end
  }

  // MARK: - Span helpers

  private static func effectiveLine(containing offset: Int, in buffer: TextBuffer)
    -> TextBuffer.Line
  {
    let line = buffer.line(containing: offset)
    // A single trailing line break ends the last line; do not treat the empty
    // position at `buffer.length` after a break as an extra line.
    if line.start == buffer.length, line.start > 0, let prev = buffer.line(before: line) {
      return prev
    }
    return line
  }

  private static func lineRange(
    from first: TextBuffer.Line, through last: TextBuffer.Line, for op: TextOperator,
    in buffer: TextBuffer
  ) -> TextEditSpan {
    let yankRange = first.start..<last.next
    let yankText = substring(yankRange, in: buffer)
    if op == .change {
      // `cc` / `S` / `cj` preserves indentation of the first line and keeps
      // the trailing line break so typing stays on that line.
      let indentEnd = buffer.firstNonBlank(of: first)
      let lower = indentEnd <= first.end ? indentEnd : first.start
      return TextEditSpan(range: lower..<last.end, linewise: true, yankText: yankText)
    }
    if op.isAlwaysLinewise || op.isTransform {
      return TextEditSpan(range: first.start..<last.end, linewise: true, yankText: yankText)
    }
    if op == .delete {
      // When deleting the last line that has no trailing newline, also remove
      // the preceding line break so no stray empty line remains.
      if !last.hasBreak, first.start > 0, let prev = buffer.line(before: first) {
        return TextEditSpan(range: prev.end..<last.end, linewise: true, yankText: yankText)
      }
      return TextEditSpan(range: first.start..<last.next, linewise: true, yankText: yankText)
    }
    return TextEditSpan(range: yankRange, linewise: true, yankText: yankText)
  }

  private static func lineSpan(
    for op: TextOperator, count: Int, from cursor: Int, in buffer: TextBuffer
  ) -> TextEditSpan {
    let first = effectiveLine(containing: cursor, in: buffer)
    var last = first
    for _ in 1..<count {
      guard let next = buffer.line(after: last), next.start < buffer.length else { break }
      last = next
    }
    return lineRange(from: first, through: last, for: op, in: buffer)
  }

  private static func lineEndSpan(
    for op: TextOperator, count: Int, from cursor: Int, in buffer: TextBuffer
  ) -> TextEditSpan? {
    let first = effectiveLine(containing: cursor, in: buffer)
    var last = first
    for _ in 1..<count {
      guard let next = buffer.line(after: last), next.start < buffer.length else { break }
      last = next
    }
    if op.isAlwaysLinewise {
      return lineRange(from: first, through: last, for: op, in: buffer)
    }
    let start = min(max(cursor, first.start), first.end)
    let range = start..<last.end
    if range.isEmpty {
      return op == .change ? TextEditSpan(range: range, linewise: false, yankText: "") : nil
    }
    return TextEditSpan(range: range, linewise: false, yankText: substring(range, in: buffer))
  }

  private static func objectSpan(
    for op: TextOperator, object: TextObject, count: Int, from cursor: Int, in buffer: TextBuffer
  ) -> TextEditSpan? {
    guard
      let resolved = TextObjectEngine.range(of: object, around: cursor, count: count, in: buffer)
    else { return nil }
    let linewise = object.kind == .paragraph || op.isAlwaysLinewise
    if linewise {
      let first = effectiveLine(containing: resolved.anchor, in: buffer)
      let last = effectiveLine(containing: resolved.cursor, in: buffer)
      return lineRange(from: first, through: last, for: op, in: buffer)
    }
    let range = TextSelection.charwise(anchor: resolved.anchor, cursor: resolved.cursor, in: buffer)
    guard !range.isEmpty else { return nil }
    return TextEditSpan(range: range, linewise: false, yankText: substring(range, in: buffer))
  }

  private static func isLinewise(_ motion: TextMotion) -> Bool {
    switch motion {
    case .down, .up, .firstLine, .lastLine, .percent,
      .nextLineFirstNonBlank, .previousLineFirstNonBlank, .lineFirstNonBlank,
      .screenTop, .screenMiddle, .screenBottom:
      return true
    default:
      return false
    }
  }

  private static func isInclusive(_ motion: TextMotion) -> Bool {
    switch motion {
    case .wordEnd, .previousWordEnd, .lineEnd, .lastNonBlank, .matchingBracket, .find:
      return true
    default:
      return false
    }
  }

  private static func nextCharacterBoundary(after offset: Int, in buffer: TextBuffer) -> Int {
    let line = buffer.line(containing: offset)
    guard offset < line.end else { return line.end }
    let index = String.Index(utf16Offset: offset, in: buffer.string)
    let next = buffer.string.index(after: index)
    return next.utf16Offset(in: buffer.string)
  }

  private static func motionSpan(
    for op: TextOperator, motion: TextMotion, count: Int, from cursor: Int, in buffer: TextBuffer,
    visible: Range<Int>?, isRepeat: Bool
  ) -> TextEditSpan? {
    let startLine = effectiveLine(containing: cursor, in: buffer)
    let start = min(max(cursor, startLine.start), startLine.end)

    // Classic Vim `:help cw`: when starting on a non-blank character, `cw`/`cW`
    // behaves like `ce`/`cE` so trailing whitespace before the next word stays.
    var effectiveMotion = motion
    if op == .change, case .nextWord(let big) = motion, start < startLine.end,
      !TextBuffer.isBlank(buffer.units[start])
    {
      effectiveMotion = .wordEnd(big: big)
    }

    let motionCount: Int?
    switch effectiveMotion {
    case .firstLine, .lastLine:
      motionCount = count > 1 ? count : nil
    default:
      motionCount = count
    }

    guard
      let target = TextMotionEngine.target(
        of: effectiveMotion, count: motionCount, from: start, in: buffer, visible: visible,
        isRepeat: isRepeat, inVisual: false)
    else {
      // Allow `dw`/`dW`/`dl` on the very last character/word of the buffer to
      // still delete through `startLine.end`.
      if case .nextWord = effectiveMotion, start < startLine.end {
        let range = start..<startLine.end
        return TextEditSpan(range: range, linewise: false, yankText: substring(range, in: buffer))
      }
      if effectiveMotion == .right, start < startLine.end {
        let upper = nextCharacterBoundary(after: start, in: buffer)
        let range = start..<upper
        return TextEditSpan(range: range, linewise: false, yankText: substring(range, in: buffer))
      }
      return nil
    }

    if op.isAlwaysLinewise || isLinewise(effectiveMotion) {
      let targetLine = effectiveLine(containing: target.offset, in: buffer)
      let (first, last) =
        startLine.start <= targetLine.start ? (startLine, targetLine) : (targetLine, startLine)
      return lineRange(from: first, through: last, for: op, in: buffer)
    }

    let end = target.offset
    if end == start {
      // Single-char inclusive landing (e.g. `ce` on a 1-char word, `d$` on last char).
      if isInclusive(effectiveMotion), start < startLine.end {
        let upper = nextCharacterBoundary(after: start, in: buffer)
        let range = start..<upper
        return TextEditSpan(range: range, linewise: false, yankText: substring(range, in: buffer))
      }
      // `dw`/`dl` when cursor is at the last character of the last line of text.
      if effectiveMotion == .right
        || {
          if case .nextWord = effectiveMotion { return true }
          return false
        }(), start < startLine.end
      {
        let range = start..<startLine.end
        return TextEditSpan(range: range, linewise: false, yankText: substring(range, in: buffer))
      }
      return nil
    }

    if end > start {
      var upper = end
      if isInclusive(effectiveMotion) {
        if effectiveMotion == .lineEnd {
          let endLine = effectiveLine(containing: end, in: buffer)
          upper = endLine.end
        } else {
          upper = nextCharacterBoundary(after: end, in: buffer)
        }
      } else if case .nextWord = effectiveMotion {
        // `:help word`: when `dw` wraps onto the next line, stop at the end of
        // the preceding line rather than eating the line break.
        let endLine = buffer.line(containing: end)
        if endLine.start > startLine.start, end == buffer.firstNonBlank(of: endLine),
          let prev = buffer.line(before: endLine), prev.end > start
        {
          upper = prev.end
        }
      }
      guard start < upper else { return nil }
      let range = start..<upper
      return TextEditSpan(range: range, linewise: false, yankText: substring(range, in: buffer))
    } else {
      // Backward motion: `db`, `d0`, `d^`, `dh`, `dF`, `dT`, `d%`, `dge`.
      let lower = end
      let upper: Int
      if case .find(let search) = effectiveMotion, !search.forward {
        // Backward `dF`/`dT` is exclusive of the cursor character in Vim.
        upper = start
      } else if case .previousWordEnd = effectiveMotion {
        upper = start < startLine.end ? nextCharacterBoundary(after: start, in: buffer) : start
      } else if effectiveMotion == .matchingBracket {
        upper = start < startLine.end ? nextCharacterBoundary(after: start, in: buffer) : start
      } else {
        upper = start
      }
      guard lower < upper else { return nil }
      let range = lower..<upper
      return TextEditSpan(range: range, linewise: false, yankText: substring(range, in: buffer))
    }
  }

  // MARK: - Pure text transforms

  /// Applies an in-place transform operator (`>`, `<`, `gu`, `gU`, `g~`) to `text`.
  public static func transform(
    _ text: String, by op: TextOperator, indentCount: Int = 1, width: Int = indentWidth
  ) -> String {
    switch op {
    case .indent: return indent(text, width: width, count: indentCount)
    case .outdent: return outdent(text, width: width, count: indentCount)
    case .lowercase: return text.lowercased()
    case .uppercase: return text.uppercased()
    case .toggleCase: return toggleCase(text)
    case .delete, .change, .yank: return text
    }
  }

  /// Replaces every non-line-break grapheme cluster in `text` with `character`,
  /// preserving `\n`, `\r`, and `\r\n` boundaries (`r{char}` in NORMAL/VISUAL).
  public static func replaceCharacters(in text: String, with character: Character) -> String {
    var out = ""
    out.reserveCapacity(text.count)
    for ch in text {
      if ch.unicodeScalars.allSatisfy({ $0.utf16.allSatisfy(TextBuffer.isLineBreak) }) {
        out.append(ch)
      } else {
        out.append(character)
      }
    }
    return out
  }

  /// Toggles uppercase/lowercase per character (`~`, `g~`).
  public static func toggleCase(_ text: String) -> String {
    var out = ""
    out.reserveCapacity(text.count)
    for ch in text {
      let lower = String(ch).lowercased()
      let upper = String(ch).uppercased()
      if String(ch) == lower && lower != upper {
        out.append(upper)
      } else if String(ch) == upper && lower != upper {
        out.append(lower)
      } else {
        out.append(ch)
      }
    }
    return out
  }

  /// Indents every non-empty line in `text` by `width * count` spaces (`>`).
  public static func indent(_ text: String, width: Int = indentWidth, count: Int = 1) -> String {
    let prefix = String(repeating: " ", count: max(width, 1) * max(count, 1))
    return mapLines(text) { content in
      content.isEmpty ? content : prefix + content
    }
  }

  /// Outdents every line in `text` by up to `width * count` spaces (or up to
  /// `count` tabs, `<`).
  public static func outdent(_ text: String, width: Int = indentWidth, count: Int = 1) -> String {
    let step = max(width, 1)
    let rounds = max(count, 1)
    return mapLines(text) { content in
      var slice = Substring(content)
      for _ in 0..<rounds {
        if slice.first == "\t" {
          slice = slice.dropFirst()
        } else {
          var dropped = 0
          while dropped < step, slice.first == " " {
            slice = slice.dropFirst()
            dropped += 1
          }
        }
      }
      return String(slice)
    }
  }

  private static func mapLines(_ text: String, _ transform: (String) -> String) -> String {
    let buffer = TextBuffer(text)
    guard buffer.length > 0 else { return "" }
    var out = ""
    var line = buffer.lineStarting(at: 0)
    while true {
      let body = substring(line.start..<line.end, in: buffer)
      let brk = substring(line.end..<line.next, in: buffer)
      out.append(transform(body))
      out.append(brk)
      guard let next = buffer.line(after: line), next.start < buffer.length else { break }
      line = next
    }
    return out
  }

  /// Joins `linesToJoin` lines starting from `cursor`'s line (`J` and `1J` and
  /// `2J` join 2 lines; `3J` joins 3 lines, matching Vim `:help J`). When
  /// `insertSpace` is `false` (`gJ`), lines concatenate verbatim without
  /// trimming leading whitespace or inserting a space.
  public static func joinLines(
    from cursor: Int, count: Int, insertSpace: Bool = true, in buffer: TextBuffer
  ) -> (range: Range<Int>, replacement: String)? {
    guard buffer.length > 0 else { return nil }
    let first = effectiveLine(containing: min(max(cursor, 0), buffer.length), in: buffer)
    let targetCount = max(count, 2)
    var lines = [first]
    while lines.count < targetCount {
      guard let next = buffer.line(after: lines[lines.count - 1]), next.start < buffer.length
      else { break }
      lines.append(next)
    }
    guard lines.count >= 2 else { return nil }
    return join(lines: lines, insertSpace: insertSpace, in: buffer)
  }

  /// Joins every line covered by a VISUAL selection range (or the line and the
  /// one below it when the selection fits on a single line, matching Vim `vJ`).
  public static func joinLines(
    covering range: Range<Int>, insertSpace: Bool = true, in buffer: TextBuffer
  ) -> (range: Range<Int>, replacement: String)? {
    guard buffer.length > 0 else { return nil }
    let first = effectiveLine(containing: range.lowerBound, in: buffer)
    let lastOffset = range.isEmpty ? range.lowerBound : max(range.lowerBound, range.upperBound - 1)
    let last = effectiveLine(containing: lastOffset, in: buffer)
    if first.start == last.start {
      return joinLines(from: first.start, count: 2, insertSpace: insertSpace, in: buffer)
    }
    var lines = [first]
    while lines[lines.count - 1].start < last.start,
      let next = buffer.line(after: lines[lines.count - 1]), next.start < buffer.length
    {
      lines.append(next)
    }
    guard lines.count >= 2 else { return nil }
    return join(lines: lines, insertSpace: insertSpace, in: buffer)
  }

  private static func join(
    lines: [TextBuffer.Line], insertSpace: Bool, in buffer: TextBuffer
  ) -> (range: Range<Int>, replacement: String) {
    var joined = substring(lines[0].start..<lines[0].end, in: buffer)
    for next in lines.dropFirst() {
      if !insertSpace {
        joined.append(substring(next.start..<next.end, in: buffer))
        continue
      }
      let trimmedStart = buffer.firstNonBlank(of: next)
      let nextText = substring(trimmedStart..<next.end, in: buffer)
      if nextText.isEmpty { continue }
      let endsWithBlank = joined.last.map { $0 == " " || $0 == "\t" } ?? true
      if !joined.isEmpty, !endsWithBlank, nextText.first != ")" {
        joined.append(" ")
      }
      joined.append(nextText)
    }
    return (lines[0].start..<lines[lines.count - 1].end, joined)
  }

  /// Adds `delta` to the signed decimal integer under or forward of `cursor`
  /// on the current line (`ctrl+a` / `ctrl+x`, matching Vim decimal `nrformats`).
  /// Preserves leading-zero width on non-negative results (e.g. `007` -> `008`).
  public static func adjustNumber(
    delta: Int, from cursor: Int, in buffer: TextBuffer
  ) -> (range: Range<Int>, replacement: String)? {
    guard buffer.length > 0 else { return nil }
    let line = effectiveLine(containing: min(max(cursor, 0), buffer.length), in: buffer)
    let units = buffer.units
    let isDigit: (UInt16) -> Bool = { (0x30...0x39).contains($0) }
    var runs: [(range: Range<Int>, negative: Bool, digitStart: Int)] = []
    var idx = line.start
    while idx < line.end {
      if units[idx] == 0x2D, idx + 1 < line.end, isDigit(units[idx + 1]) {
        let start = idx
        idx += 1
        let digitStart = idx
        while idx < line.end, isDigit(units[idx]) { idx += 1 }
        runs.append((start..<idx, true, digitStart))
      } else if isDigit(units[idx]) {
        let start = idx
        while idx < line.end, isDigit(units[idx]) { idx += 1 }
        runs.append((start..<idx, false, start))
      } else {
        idx += 1
      }
    }
    let clamped = min(max(cursor, line.start), line.end)
    let target =
      runs.first { $0.range.lowerBound <= clamped && clamped < $0.range.upperBound }
      ?? runs.first { $0.range.lowerBound > clamped }
    guard let target else { return nil }
    let raw = substring(target.range, in: buffer)
    guard let parsed = Int64(raw) else { return nil }
    let (updated, overflow) = parsed.addingReportingOverflow(Int64(delta))
    guard !overflow else { return nil }
    let digitCount = target.range.upperBound - target.digitStart
    let zeroPadded = digitCount > 1 && units[target.digitStart] == 0x30
    let replacement: String
    if zeroPadded, updated >= 0 {
      let digits = String(updated)
      if digits.count < digitCount {
        replacement = String(repeating: "0", count: digitCount - digits.count) + digits
      } else {
        replacement = digits
      }
    } else {
      replacement = String(updated)
    }
    return (target.range, replacement)
  }
}

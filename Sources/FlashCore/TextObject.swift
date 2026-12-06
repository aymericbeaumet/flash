/// A Vim text object (`:help text-objects`), selected inside VISUAL mode
/// (`iw`, `aw`, `i"`, `a"`, `i(`, `a(`, `ip`, `ap`, `is`, `as`, and siblings).
/// Pure value: `TextObjectEngine` resolves it to inclusive anchor/cursor
/// UTF-16 offsets over a `TextBuffer` without mutating text.
public struct TextObject: Hashable, Sendable {
  /// The syntactic unit a text object selects.
  public enum Kind: String, CaseIterable, Hashable, Sendable {
    /// `iw` / `aw`: keyword/punctuation/blank word (Vim `charclass()`).
    case word
    /// `iW` / `aW`: whitespace-separated WORD.
    case bigWord = "big_word"
    /// `i"` / `a"`: double-quoted string on the current line.
    case doubleQuote = "double_quote"
    /// `i'` / `a'`: single-quoted string on the current line.
    case singleQuote = "single_quote"
    /// `` i` `` / `` a` ``: backtick-quoted string on the current line.
    case backtick
    /// `i(` `i)` `ib` / `a(` `a)` `ab`: parenthesized block.
    case paren
    /// `i[` `i]` / `a[` `a]`: bracketed block.
    case bracket
    /// `i{` `i}` `iB` / `a{` `a}` `aB`: braced block.
    case brace
    /// `i<` `i>` / `a<` `a>`: angle-bracketed block.
    case angle
    /// `it` / `at`: HTML/XML tag block (`<tag>...</tag>`).
    case tag
    /// `is` / `as`: sentence delimited by `.`, `!`, `?`.
    case sentence
    /// `ip` / `ap`: contiguous block of non-blank (or blank) lines.
    case paragraph

    /// Human-readable noun phrase for mapping explanations and help output.
    public var displayName: String {
      switch self {
      case .word: return "word"
      case .bigWord: return "WORD"
      case .doubleQuote: return "double-quoted string"
      case .singleQuote: return "single-quoted string"
      case .backtick: return "backtick string"
      case .paren: return "parentheses"
      case .bracket: return "brackets"
      case .brace: return "braces"
      case .angle: return "angle brackets"
      case .tag: return "tag block"
      case .sentence: return "sentence"
      case .paragraph: return "paragraph"
      }
    }
  }

  public var kind: Kind
  /// `false` for inner (`i*`), `true` for around (`a*`).
  public var around: Bool

  public init(kind: Kind, around: Bool) {
    self.kind = kind
    self.around = around
  }
}

/// Inclusive anchor and cursor UTF-16 character-start offsets for a resolved
/// text object. Compatible with `TextSelection.charwise` and
/// `TextSelection.linewise`, so `o`/`O` and `gv` behave naturally afterward.
public struct TextObjectRange: Equatable, Sendable {
  public let anchor: Int
  public let cursor: Int

  public init(anchor: Int, cursor: Int) {
    self.anchor = anchor
    self.cursor = cursor
  }
}

/// Pure resolver for Vim text objects over a `TextBuffer`.
///
/// Quote objects (`a"`, `a'`, `` a` ``) select the delimiters and their inner
/// text without grabbing extra surrounding spaces, matching `a(` / `a[` / `a{`
/// / `a<` so `va"y` copies only the quoted string itself. Empty inner quotes
/// (`""`) and empty inner pairs (`()`) return `nil` because VISUAL's inclusive
/// selection covers at least one character.
public enum TextObjectEngine {
  /// Resolves `object` around UTF-16 `offset` with `count` (>= 1) in `buffer`.
  /// Returns `nil` when no matching object exists or the inner span is empty.
  public static func range(
    of object: TextObject, around offset: Int, count: Int = 1, in buffer: TextBuffer
  ) -> TextObjectRange? {
    guard buffer.length > 0 else { return nil }
    let times = max(count, 1)
    let cursor = buffer.characterStart(atOrBefore: min(max(offset, 0), buffer.length - 1))
    let raw: Range<Int>?
    switch object.kind {
    case .word:
      raw = wordRange(
        around: cursor, count: times, big: false, includeSpace: object.around, in: buffer)
    case .bigWord:
      raw = wordRange(
        around: cursor, count: times, big: true, includeSpace: object.around, in: buffer)
    case .doubleQuote:
      raw = quoteRange(
        0x22, around: cursor, count: times, aroundDelimiters: object.around, in: buffer)
    case .singleQuote:
      raw = quoteRange(
        0x27, around: cursor, count: times, aroundDelimiters: object.around, in: buffer)
    case .backtick:
      raw = quoteRange(
        0x60, around: cursor, count: times, aroundDelimiters: object.around, in: buffer)
    case .paren:
      raw = pairRange(
        open: 0x28, close: 0x29, around: cursor, count: times, includeDelimiters: object.around,
        in: buffer)
    case .bracket:
      raw = pairRange(
        open: 0x5B, close: 0x5D, around: cursor, count: times, includeDelimiters: object.around,
        in: buffer)
    case .brace:
      raw = pairRange(
        open: 0x7B, close: 0x7D, around: cursor, count: times, includeDelimiters: object.around,
        in: buffer)
    case .angle:
      raw = pairRange(
        open: 0x3C, close: 0x3E, around: cursor, count: times, includeDelimiters: object.around,
        in: buffer)
    case .tag:
      raw = tagRange(around: cursor, count: times, includeTags: object.around, in: buffer)
    case .sentence:
      raw = sentenceRange(around: cursor, count: times, includeSpace: object.around, in: buffer)
    case .paragraph:
      raw = paragraphRange(around: cursor, count: times, includeBlanks: object.around, in: buffer)
    }
    guard let raw, raw.lowerBound < raw.upperBound else { return nil }
    return TextObjectRange(
      anchor: raw.lowerBound,
      cursor: lastCharacterStart(before: raw.upperBound, in: buffer))
  }

  /// Inverse of `TextSelection.charwise`'s inclusive upper bound: returns the
  /// character-start offset (or `line.end` for a trailing line break) whose
  /// inclusive selection ends at `upper`.
  private static func lastCharacterStart(before upper: Int, in buffer: TextBuffer) -> Int {
    let line = buffer.line(containing: upper - 1)
    if line.hasBreak, upper == line.next {
      return line.end
    }
    return buffer.characterStart(atOrBefore: upper - 1)
  }

  // MARK: - Words (`iw`/`aw`, `iW`/`aW`)

  private static func tokenClass(of character: Character, big: Bool) -> Int {
    guard let scalar = character.unicodeScalars.first else { return WordClass.blank }
    let cls = WordClass.of(scalar)
    if big { return cls == WordClass.blank ? WordClass.blank : WordClass.keyword }
    return cls
  }

  private struct Run {
    let start: Int
    let end: Int
    let isBlank: Bool
  }

  private static func wordRuns(in line: TextBuffer.Line, big: Bool, buffer: TextBuffer) -> [Run] {
    let spans = buffer.characters(of: line)
    guard !spans.isEmpty else { return [] }
    var runs: [Run] = []
    var currentStart = spans[0].offset
    var currentEnd = spans[0].end
    var currentClass = tokenClass(of: spans[0].character, big: big)
    for span in spans.dropFirst() {
      let cls = tokenClass(of: span.character, big: big)
      if cls == currentClass {
        currentEnd = span.end
      } else {
        runs.append(
          Run(start: currentStart, end: currentEnd, isBlank: currentClass == WordClass.blank))
        currentStart = span.offset
        currentEnd = span.end
        currentClass = cls
      }
    }
    runs.append(Run(start: currentStart, end: currentEnd, isBlank: currentClass == WordClass.blank))
    return runs
  }

  private static func wordRange(
    around cursor: Int, count: Int, big: Bool, includeSpace: Bool, in buffer: TextBuffer
  ) -> Range<Int>? {
    let line = buffer.line(containing: cursor)
    let runs = wordRuns(in: line, big: big, buffer: buffer)
    guard !runs.isEmpty else { return nil }
    let index =
      runs.firstIndex { cursor >= $0.start && cursor < $0.end } ?? (runs.count - 1)
    if !includeSpace {
      // `iw` / `iW`: each count step extends by one alternating run on the line.
      let endIndex = min(index + count - 1, runs.count - 1)
      return runs[index].start..<runs[endIndex].end
    }
    // `aw` / `aW`: include trailing blanks, else leading blanks. On a blank
    // run, include that whitespace and the following word.
    var startIndex = index
    var endIndex = index
    var remaining = count
    if runs[index].isBlank {
      if endIndex + 1 < runs.count {
        endIndex += 1
        remaining -= 1
      } else if startIndex > 0 {
        startIndex -= 1
        remaining -= 1
      } else {
        return runs[startIndex].start..<runs[endIndex].end
      }
    } else {
      if endIndex + 1 < runs.count, runs[endIndex + 1].isBlank {
        endIndex += 1
      } else if startIndex > 0, runs[startIndex - 1].isBlank {
        startIndex -= 1
      }
      remaining -= 1
    }
    while remaining > 0, endIndex + 1 < runs.count {
      endIndex += 1
      if !runs[endIndex].isBlank, endIndex + 1 < runs.count, runs[endIndex + 1].isBlank {
        endIndex += 1
      }
      remaining -= 1
    }
    return runs[startIndex].start..<runs[endIndex].end
  }

  // MARK: - Quotes (`i"`/`a"`, `i'`/`a'`, `` i` ``/`` a` ``)

  private static func isEscaped(at unitIndex: Int, lineStart: Int, units: [UInt16]) -> Bool {
    var backslashes = 0
    var probe = unitIndex - 1
    while probe >= lineStart, units[probe] == 0x5C {
      backslashes += 1
      probe -= 1
    }
    return backslashes % 2 == 1
  }

  private static func quoteRange(
    _ quote: UInt16, around cursor: Int, count: Int, aroundDelimiters: Bool, in buffer: TextBuffer
  ) -> Range<Int>? {
    let line = buffer.line(containing: cursor)
    let units = buffer.units
    var quotes: [Int] = []
    var index = line.start
    while index < line.end {
      if units[index] == quote, !isEscaped(at: index, lineStart: line.start, units: units) {
        quotes.append(index)
      }
      index += 1
    }
    guard quotes.count >= 2 else { return nil }
    var pairs: [(open: Int, close: Int)] = []
    var pairIdx = 0
    while pairIdx + 1 < quotes.count {
      pairs.append((quotes[pairIdx], quotes[pairIdx + 1]))
      pairIdx += 2
    }
    let chosen =
      pairs.first { $0.open <= cursor && cursor <= $0.close }
      ?? pairs.first { $0.open > cursor }
    guard let chosen else { return nil }
    // `2i"` expands to include the quotes, as in Vim.
    if aroundDelimiters || count > 1 {
      return chosen.open..<(chosen.close + 1)
    }
    let innerStart = chosen.open + 1
    let innerEnd = chosen.close
    guard innerStart < innerEnd else { return nil }
    return innerStart..<innerEnd
  }

  // MARK: - Paired delimiters (`()`, `[]`, `{}`, `<>`)

  private static func pairRange(
    open: UInt16, close: UInt16, around cursor: Int, count: Int, includeDelimiters: Bool,
    in buffer: TextBuffer
  ) -> Range<Int>? {
    let units = buffer.units
    var stack: [Int] = []
    var pairs: [(open: Int, close: Int)] = []
    for index in 0..<units.count {
      let unit = units[index]
      if unit == open {
        stack.append(index)
      } else if unit == close, let start = stack.popLast() {
        pairs.append((start, index))
      }
    }
    guard !pairs.isEmpty else { return nil }
    var enclosing = pairs.filter { $0.open <= cursor && cursor <= $0.close }
    if enclosing.isEmpty {
      let line = buffer.line(containing: cursor)
      guard
        let forward =
          pairs
          .filter({ $0.open > cursor && $0.open < line.end })
          .min(by: { $0.open < $1.open })
      else { return nil }
      enclosing = pairs.filter { $0.open <= forward.open && forward.close <= $0.close }
    }
    // Innermost pair first (highest opening offset).
    enclosing.sort { $0.open > $1.open }
    let targetIndex = count - 1
    guard targetIndex < enclosing.count else { return nil }
    let chosen = enclosing[targetIndex]
    if includeDelimiters {
      return chosen.open..<(chosen.close + 1)
    }
    let innerStart = chosen.open + 1
    let innerEnd = chosen.close
    guard innerStart < innerEnd else { return nil }
    return innerStart..<innerEnd
  }

  // MARK: - HTML/XML tag blocks (`it`/`at`)

  private struct TagPair {
    let openStart: Int
    let openEnd: Int
    let closeStart: Int
    let closeEnd: Int
  }

  private static func isTagNameStart(_ unit: UInt16) -> Bool {
    (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit) || unit == 0x5F || unit == 0x3A
  }

  private static func isTagNameChar(_ unit: UInt16) -> Bool {
    isTagNameStart(unit) || (0x30...0x39).contains(unit) || unit == 0x2D || unit == 0x2E
  }

  private static func lowercaseASCII(_ slice: ArraySlice<UInt16>) -> [UInt16] {
    slice.map { (0x41...0x5A).contains($0) ? $0 + 32 : $0 }
  }

  private static func tagRange(
    around cursor: Int, count: Int, includeTags: Bool, in buffer: TextBuffer
  ) -> Range<Int>? {
    let units = buffer.units
    let n = units.count
    var openStack: [(name: [UInt16], start: Int, end: Int)] = []
    var pairs: [TagPair] = []
    var i = 0
    while i < n {
      guard units[i] == 0x3C else {
        i += 1
        continue
      }
      // HTML comment `<!-- ... -->`.
      if i + 3 < n, units[i + 1] == 0x21, units[i + 2] == 0x2D, units[i + 3] == 0x2D {
        var j = i + 4
        while j + 2 < n, !(units[j] == 0x2D && units[j + 1] == 0x2D && units[j + 2] == 0x3E) {
          j += 1
        }
        i = j + 2 < n ? j + 3 : n
        continue
      }
      // Skip declarations `<!...>` and processing instructions `<?...>`.
      if i + 1 < n, units[i + 1] == 0x21 || units[i + 1] == 0x3F {
        var j = i + 2
        while j < n, units[j] != 0x3E { j += 1 }
        i = j < n ? j + 1 : n
        continue
      }
      let isClosing = i + 1 < n && units[i + 1] == 0x2F
      let nameStart = isClosing ? i + 2 : i + 1
      guard nameStart < n, isTagNameStart(units[nameStart]) else {
        i += 1
        continue
      }
      var nameEnd = nameStart + 1
      while nameEnd < n, isTagNameChar(units[nameEnd]) { nameEnd += 1 }
      // Scan to matching `>`, respecting single/double-quoted attribute values.
      var j = nameEnd
      var quote: UInt16 = 0
      while j < n {
        let u = units[j]
        if quote != 0 {
          if u == quote { quote = 0 }
        } else if u == 0x22 || u == 0x27 {
          quote = u
        } else if u == 0x3E {
          break
        } else if u == 0x3C {
          // Unterminated `<` before another `<`; abort this candidate tag.
          break
        }
        j += 1
      }
      guard j < n, units[j] == 0x3E else {
        i = nameStart
        continue
      }
      let tagEnd = j + 1
      let name = lowercaseASCII(units[nameStart..<nameEnd])
      if isClosing {
        if let matchIndex = openStack.lastIndex(where: { $0.name == name }) {
          let opened = openStack[matchIndex]
          openStack.removeSubrange(matchIndex..<openStack.count)
          pairs.append(
            TagPair(openStart: opened.start, openEnd: opened.end, closeStart: i, closeEnd: tagEnd))
        }
      } else {
        // Ignore self-closing `<tag .../>`.
        var lastNonSpace = j - 1
        while lastNonSpace >= nameEnd, isWhitespaceUnit(units[lastNonSpace]) { lastNonSpace -= 1 }
        if !(lastNonSpace >= nameEnd && units[lastNonSpace] == 0x2F) {
          openStack.append((name: name, start: i, end: tagEnd))
        }
      }
      i = tagEnd
    }
    guard !pairs.isEmpty else { return nil }
    var enclosing = pairs.filter { $0.openStart <= cursor && cursor < $0.closeEnd }
    if enclosing.isEmpty {
      let line = buffer.line(containing: cursor)
      guard
        let forward =
          pairs
          .filter({ $0.openStart > cursor && $0.openStart < line.end })
          .min(by: { $0.openStart < $1.openStart })
      else { return nil }
      enclosing = pairs.filter {
        $0.openStart <= forward.openStart && forward.closeEnd <= $0.closeEnd
      }
    }
    enclosing.sort { $0.openStart > $1.openStart }
    let targetIndex = count - 1
    guard targetIndex < enclosing.count else { return nil }
    let chosen = enclosing[targetIndex]
    if includeTags {
      return chosen.openStart..<chosen.closeEnd
    }
    guard chosen.openEnd < chosen.closeStart else { return nil }
    return chosen.openEnd..<chosen.closeStart
  }

  // MARK: - Paragraphs (`ip`/`ap`)

  private static func vimLines(in buffer: TextBuffer) -> [TextBuffer.Line] {
    var lines: [TextBuffer.Line] = []
    var current = buffer.lineStarting(at: 0)
    while true {
      lines.append(current)
      guard let next = buffer.line(after: current) else { break }
      // A single trailing line break ends the last line rather than opening
      // a phantom empty line (matching TextMotionEngine).
      if next.start == buffer.length { break }
      current = next
    }
    return lines
  }

  private static func isBlankLine(_ line: TextBuffer.Line, in buffer: TextBuffer) -> Bool {
    buffer.firstNonBlank(of: line) == line.end
  }

  private struct LineBlock {
    let start: Int
    let end: Int
    let isBlank: Bool
  }

  private static func paragraphRange(
    around cursor: Int, count: Int, includeBlanks: Bool, in buffer: TextBuffer
  ) -> Range<Int>? {
    let lines = vimLines(in: buffer)
    guard !lines.isEmpty else { return nil }
    var blocks: [LineBlock] = []
    var blockStart = lines[0].start
    var blockEnd = lines[0].next
    var blockBlank = isBlankLine(lines[0], in: buffer)
    for line in lines.dropFirst() {
      let blank = isBlankLine(line, in: buffer)
      if blank == blockBlank {
        blockEnd = line.next
      } else {
        blocks.append(LineBlock(start: blockStart, end: blockEnd, isBlank: blockBlank))
        blockStart = line.start
        blockEnd = line.next
        blockBlank = blank
      }
    }
    blocks.append(LineBlock(start: blockStart, end: blockEnd, isBlank: blockBlank))
    let index =
      blocks.firstIndex { cursor >= $0.start && cursor < $0.end } ?? (blocks.count - 1)
    if !includeBlanks {
      let endIndex = min(index + count - 1, blocks.count - 1)
      return blocks[index].start..<blocks[endIndex].end
    }
    var startIndex = index
    var endIndex = index
    var remaining = count
    if blocks[index].isBlank {
      if endIndex + 1 < blocks.count {
        endIndex += 1
      }
      remaining -= 1
    } else {
      if endIndex + 1 < blocks.count, blocks[endIndex + 1].isBlank {
        endIndex += 1
      } else if startIndex > 0, blocks[startIndex - 1].isBlank, remaining == 1 {
        startIndex -= 1
      }
      remaining -= 1
    }
    while remaining > 0, endIndex + 1 < blocks.count {
      endIndex += 1
      if !blocks[endIndex].isBlank, endIndex + 1 < blocks.count, blocks[endIndex + 1].isBlank {
        endIndex += 1
      }
      remaining -= 1
    }
    return blocks[startIndex].start..<blocks[endIndex].end
  }

  // MARK: - Sentences (`is`/`as`)

  private static func isSentenceEnd(_ unit: UInt16) -> Bool {
    unit == 0x2E || unit == 0x21 || unit == 0x3F  // `.`, `!`, `?`
  }

  private static func isSentenceCloser(_ unit: UInt16) -> Bool {
    unit == 0x29 || unit == 0x5D || unit == 0x22 || unit == 0x27  // `)`, `]`, `"`, `'`
  }

  private static func isWhitespaceUnit(_ unit: UInt16) -> Bool {
    TextBuffer.isBlank(unit) || TextBuffer.isLineBreak(unit)
  }

  private struct SentenceSpan {
    let start: Int
    let end: Int
  }

  private static func sentences(in range: Range<Int>, buffer: TextBuffer) -> [SentenceSpan] {
    let units = buffer.units
    var result: [SentenceSpan] = []
    var pos = range.lowerBound
    while pos < range.upperBound {
      while pos < range.upperBound, isWhitespaceUnit(units[pos]) { pos += 1 }
      guard pos < range.upperBound else { break }
      let start = pos
      var end = range.upperBound
      var scan = pos
      while scan < range.upperBound {
        if isSentenceEnd(units[scan]) {
          var after = scan + 1
          while after < range.upperBound, isSentenceCloser(units[after]) { after += 1 }
          if after == range.upperBound || isWhitespaceUnit(units[after]) {
            end = after
            break
          }
        }
        scan += 1
      }
      while end > start, isWhitespaceUnit(units[end - 1]) { end -= 1 }
      result.append(SentenceSpan(start: start, end: end))
      pos = end
    }
    return result
  }

  private static func sentenceRange(
    around cursor: Int, count: Int, includeSpace: Bool, in buffer: TextBuffer
  ) -> Range<Int>? {
    let currentLine = buffer.line(containing: cursor)
    guard !isBlankLine(currentLine, in: buffer) else { return nil }
    // Restrict sentence scanning to the enclosing non-blank paragraph.
    var paraStart = currentLine.start
    var prev = buffer.line(before: currentLine)
    while let line = prev, !isBlankLine(line, in: buffer) {
      paraStart = line.start
      prev = buffer.line(before: line)
    }
    var paraEnd = currentLine.end
    var next = buffer.line(after: currentLine)
    while let line = next, !isBlankLine(line, in: buffer) {
      paraEnd = line.end
      next = buffer.line(after: line)
    }
    let spans = sentences(in: paraStart..<paraEnd, buffer: buffer)
    guard !spans.isEmpty else { return nil }
    // Cursor sitting on whitespace between sentences (or leading indentation).
    if let inside = spans.firstIndex(where: { cursor >= $0.start && cursor < $0.end }) {
      let last = min(inside + count - 1, spans.count - 1)
      var lower = spans[inside].start
      var upper = spans[last].end
      if includeSpace {
        let trailingEnd = last + 1 < spans.count ? spans[last + 1].start : paraEnd
        if trailingEnd > upper {
          upper = trailingEnd
        } else {
          let leadingStart = inside > 0 ? spans[inside - 1].end : paraStart
          if leadingStart < lower { lower = leadingStart }
        }
      }
      return lower..<upper
    }
    // Cursor in whitespace before `following` (or trailing whitespace after last).
    if let following = spans.firstIndex(where: { $0.start > cursor }) {
      let gapStart = following > 0 ? spans[following - 1].end : paraStart
      let gapEnd = spans[following].start
      if !includeSpace {
        if count == 1 { return gapStart..<gapEnd }
        let last = min(following + (count - 2), spans.count - 1)
        return gapStart..<spans[last].end
      }
      let last = min(following + count - 1, spans.count - 1)
      return gapStart..<spans[last].end
    }
    // Trailing whitespace after the last sentence of the paragraph.
    let lastSpan = spans[spans.count - 1]
    return includeSpace ? lastSpan.start..<paraEnd : lastSpan.end..<paraEnd
  }
}

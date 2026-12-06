import AppKit
import CFlashTerminal
import FlashCore
import Foundation

public struct TerminalColor: Equatable, Hashable, Sendable {
  public let red: UInt8
  public let green: UInt8
  public let blue: UInt8
  init(_ rgb: FlashRGB) {
    red = rgb.r
    green = rgb.g
    blue = rgb.b
  }
  init(packed: UInt32) {
    red = UInt8((packed >> 16) & 0xFF)
    green = UInt8((packed >> 8) & 0xFF)
    blue = UInt8(packed & 0xFF)
  }
  public var nsColor: NSColor {
    NSColor(
      srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
      blue: CGFloat(blue) / 255, alpha: 1)
  }
}

/// One cell as consumers read it, materialized on access from the compact
/// row storage (`FlashVTCell`: 20 bytes, byte-sized width and underline, a
/// per-row link index instead of a string).
public struct TerminalCell: Equatable, Sendable {
  public let text: String
  public let foreground: TerminalColor
  public let background: TerminalColor
  public let underlineColor: TerminalColor
  public let flags: UInt16
  public let width: Int
  public let underline: Int
  public let hyperlink: String?
}

/// One viewport row: plain 20-byte cells plus the few strings they refer to
/// (grapheme clusters, one entry per hyperlink run). Rows are copy-on-write
/// values, so a snapshot shares every unchanged row with its predecessor and
/// equal storage compares by identity before contents.
struct TerminalRow: Equatable, Sendable {
  var cells: [FlashVTCell]
  var clusters: [String]
  var links: [String]
  var wrapped: Bool
  /// Union of the cells' flags; a row without the blink bit has no blinking cell.
  var flags: UInt16

  static let blinkFlag: UInt16 = 8
  var hasBlinkingCells: Bool { flags & Self.blinkFlag != 0 }

  private static func arraysEqual(_ lhs: [String], _ rhs: [String]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    if lhs.isEmpty { return true }
    let sameStorage = lhs.withUnsafeBufferPointer { left in
      rhs.withUnsafeBufferPointer { right in
        left.baseAddress == right.baseAddress
      }
    }
    if sameStorage { return true }
    return lhs == rhs
  }

  static func == (lhs: TerminalRow, rhs: TerminalRow) -> Bool {
    guard lhs.wrapped == rhs.wrapped, lhs.flags == rhs.flags, lhs.cells.count == rhs.cells.count
    else { return false }
    let cellsEqual = lhs.cells.withUnsafeBytes { left in
      rhs.cells.withUnsafeBytes { right in
        if left.baseAddress == right.baseAddress { return true }
        return left.count == 0 || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0
      }
    }
    guard cellsEqual else { return false }
    return arraysEqual(lhs.clusters, rhs.clusters) && arraysEqual(lhs.links, rhs.links)
  }

  /// Whether every cell on this row is empty or whitespace, without
  /// materializing cell strings.
  var isBlank: Bool {
    for cell in cells {
      let content = cell.content
      if content == 0 || content == 0x20 || content == 0x09 { continue }
      if content < 128 {
        if content == 0x0A || content == 0x0B || content == 0x0C || content == 0x0D { continue }
        return false
      }
      if content & FLASH_VT_CLUSTER != 0 {
        let index = Int(content & ~FLASH_VT_CLUSTER)
        if index < clusters.count, clusters[index].allSatisfy(\.isWhitespace) { continue }
        return false
      }
      if let scalar = Unicode.Scalar(content), scalar.properties.isWhitespace { continue }
      return false
    }
    return true
  }

  /// Single-byte cells share these immutable strings instead of decoding.
  private static let asciiText: [String] = (0..<128).map { String(UnicodeScalar(UInt8($0))) }

  func text(at column: Int) -> String {
    let cell = cells[column]
    let content = cell.content
    if content == 0 { return cell.width > 0 ? " " : "" }
    if content < 128 { return Self.asciiText[Int(content)] }
    if content & FLASH_VT_CLUSTER != 0 { return clusters[Int(content & ~FLASH_VT_CLUSTER)] }
    return Unicode.Scalar(content).map { String($0) } ?? "\u{FFFD}"
  }

  func hyperlink(at column: Int) -> String? {
    let link = Int(cells[column].link)
    return link > 0 && link <= links.count ? links[link - 1] : nil
  }

  func cell(at column: Int) -> TerminalCell {
    let cell = cells[column]
    return TerminalCell(
      text: text(at: column), foreground: TerminalColor(cell.foreground),
      background: TerminalColor(cell.background),
      underlineColor: TerminalColor(cell.underline_color),
      flags: cell.flags, width: Int(cell.width), underline: Int(cell.underline),
      hyperlink: hyperlink(at: column))
  }
}

/// Row-major cells of a frame, materialized one at a time from its rows.
public struct TerminalCells: RandomAccessCollection, Sendable {
  let grid: [TerminalRow]
  let columns: Int
  public var startIndex: Int { 0 }
  public var endIndex: Int { grid.count * columns }
  public subscript(position: Int) -> TerminalCell {
    grid[position / columns].cell(at: position % columns)
  }
}

public struct TerminalFrame: Equatable, Sendable {
  public let columns: Int
  public let rows: Int
  let grid: [TerminalRow]
  public let foreground: TerminalColor
  public let background: TerminalColor
  public let cursorX: Int
  public let cursorY: Int
  public let cursorVisible: Bool
  public let cursorBlinking: Bool
  public let cursorStyle: Int
  public let mouseTracking: Bool
  /// Whether any cell carries the blink attribute, from the per-row flag
  /// unions, so a view never rescans the cells per frame.
  public let hasBlinkingCells: Bool
  /// Position in the owning buffer's snapshot sequence; consecutive values
  /// mean `changedRows` describes the difference from the previous frame.
  public let generation: UInt64
  /// Rows whose contents differ from the previous snapshot, or nil when there
  /// is no comparable predecessor (first frame or a resize).
  public let changedRows: Set<Int>?
  /// The background a full-screen program paints itself (btop, tokscale):
  /// the colour of at least half the cells when it is not the terminal's
  /// default. Precomputed off-main during `TerminalBuffer.snapshot()` so
  /// surfaces read it in O(1) without scanning cells on the main thread.
  public let paintedBackground: TerminalColor?

  public var cells: TerminalCells { TerminalCells(grid: grid, columns: columns) }

  /// Whether any cell in the frame carries non-whitespace content, scanned
  /// directly over raw cell storage with zero string allocations.
  public var hasNonWhitespaceContent: Bool {
    grid.contains { !$0.isBlank }
  }

  /// Number of blank rows at the bottom of the frame, scanned directly over
  /// raw cell storage with zero string allocations.
  public var trailingBlankRowCount: Int {
    var count = 0
    for row in grid.reversed() {
      guard row.isBlank else { break }
      count += 1
    }
    return count
  }

  func link(atColumn column: Int, row: Int) -> URL? {
    guard (0..<columns).contains(column), (0..<rows).contains(row) else { return nil }
    let cells = self.cells
    var index = row * columns + column
    while index > row * columns && cells[index].width == 0 { index -= 1 }
    guard cells[index].flags & 32 == 0 else { return nil }
    if let hyperlink = cells[index].hyperlink { return Self.webURL(hyperlink) }
    var firstRow = row
    var lastRow = row
    while firstRow > 0 && grid[firstRow - 1].wrapped { firstRow -= 1 }
    while lastRow + 1 < rows && grid[lastRow].wrapped { lastRow += 1 }
    let logicalStart = firstRow * columns
    let logicalEnd = (lastRow + 1) * columns
    guard !Self.linkBoundary(cells[index]) else { return nil }
    var lower = index
    var upper = index + 1
    var byteCount = cells[index].text.utf8.count
    guard byteCount <= 8192 else { return nil }
    while lower > logicalStart && !Self.linkBoundary(cells[lower - 1]) {
      lower -= 1
      byteCount += cells[lower].text.utf8.count
      guard byteCount <= 8192, upper - lower <= 16384 else { return nil }
    }
    while upper < logicalEnd && !Self.linkBoundary(cells[upper]) {
      byteCount += cells[upper].text.utf8.count
      upper += 1
      guard byteCount <= 8192, upper - lower <= 16384 else { return nil }
    }
    let text = cells[lower..<upper].map(\.text).joined()
    let hitOffset = cells[lower..<index].reduce(0) { $0 + $1.text.utf16.count }
    let fullRange = NSRange(location: 0, length: text.utf16.count)
    for match in Self.webLinkPattern.matches(in: text, range: fullRange) {
      guard let range = Range(match.range, in: text) else { continue }
      let candidate = Self.trimLinkPunctuation(String(text[range]))
      let linkRange = NSRange(location: match.range.location, length: candidate.utf16.count)
      if NSLocationInRange(hitOffset, linkRange) { return Self.webURL(candidate) }
    }
    return nil
  }

  private static let webLinkPattern = try! NSRegularExpression(
    pattern: #"(?i)https?://[^\s<>\"'`]+"#)

  private static func linkBoundary(_ cell: TerminalCell) -> Bool {
    cell.flags & 32 != 0
      || cell.text.unicodeScalars.contains {
        CharacterSet.whitespacesAndNewlines.contains($0) || "<>\"'`".unicodeScalars.contains($0)
      }
  }

  private static func trimLinkPunctuation(_ text: String) -> String {
    var characters = Array(text)
    let pairs: [Character: Character] = [")": "(", "]": "[", "}": "{"]
    var balance: [Character: Int] = [:]
    for character in characters {
      if pairs[character] != nil { balance[character, default: 0] += 1 }
      if let closing = pairs.first(where: { $0.value == character })?.key {
        balance[closing, default: 0] -= 1
      }
    }
    while let last = characters.last {
      if ".,;:!?".contains(last) {
        characters.removeLast()
      } else if balance[last, default: 0] > 0 {
        balance[last, default: 0] -= 1
        characters.removeLast()
      } else {
        break
      }
    }
    return String(characters)
  }

  private static func webURL(_ text: String) -> URL? {
    guard text.utf8.count <= 8192,
      !text.unicodeScalars.contains(where: {
        CharacterSet.whitespacesAndNewlines.contains($0)
          || CharacterSet.controlCharacters.contains($0)
      }),
      let url = URLParsing.url(text),
      ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
      let host = url.host, !host.isEmpty, url.user == nil, url.password == nil
    else { return nil }
    return url
  }

  public var text: String {
    grid.map { row in
      (0..<row.cells.count).map { row.text(at: $0) }.joined()
        .replacingOccurrences(of: " +$", with: "", options: .regularExpression)
    }.joined(separator: "\n")
  }
}

/// All terminal access, including input encoding, stays on the owning worker queue.
final class TerminalBuffer {
  let handle: OpaquePointer
  var output: ((Data) -> Void)?
  /// `scrollbackLines` caps the history above the screen; 0 keeps none.
  init(columns: Int, rows: Int, scrollbackLines: Int) {
    let callback: FlashVTWrite = { context, bytes, length in
      guard let context, let bytes else { return }
      Unmanaged<TerminalBuffer>.fromOpaque(context).takeUnretainedValue().output?(
        Data(bytes: bytes, count: length))
    }
    // Allocate without a callback until self is fully initialized.
    guard
      let created = flash_vt_new(
        UInt16(clamping: max(1, columns)),
        UInt16(clamping: max(1, rows)), UInt32(clamping: max(0, scrollbackLines)), nil, nil)
    else {
      preconditionFailure("Could not allocate terminal")
    }
    handle = created
    self.callback = callback
  }
  private let callback: FlashVTWrite
  deinit { flash_vt_free(handle) }
  func connectOutput() {
    flash_vt_output(handle, callback, Unmanaged.passUnretained(self).toOpaque())
  }
  func write(_ data: Data) {
    data.withUnsafeBytes { bytes in
      flash_vt_write(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
    }
  }

  func write(_ bytes: UnsafePointer<UInt8>, count: Int) {
    flash_vt_write(handle, bytes, count)
  }
  /// Forces the next snapshot to reread every row regardless of dirty flags.
  func invalidate() { forceFullSnapshot = true }
  private var forceFullSnapshot = true
  private var previous: TerminalFrame?
  private var generation: UInt64 = 0

  /// Extracts the viewport. Only rows libghostty reports dirty are reread,
  /// and a reread row equal to its predecessor keeps the previous storage, so
  /// cursor motion and redundant dirty flags publish no changed rows. Returns
  /// the previous frame unchanged when nothing visible moved.
  func snapshot() -> TerminalFrame? {
    var header = FlashVTFrame()
    guard flash_vt_frame(handle, &header) else { return nil }
    let columns = Int(header.columns)
    let rows = Int(header.rows)
    let base = previous.flatMap { $0.columns == columns && $0.rows == rows ? $0 : nil }
    var grid = base?.grid ?? Array(repeating: Self.blankRow, count: rows)
    var changedRows = Set<Int>()
    var y: UInt16 = 0
    while flash_vt_next_row(handle, forceFullSnapshot || base == nil, &y) {
      let row = Int(y)
      guard row < rows, let built = readRow(columns: columns) else { return nil }
      if base != nil, grid[row] == built { continue }
      grid[row] = built
      changedRows.insert(row)
    }
    flash_vt_clean(handle)
    forceFullSnapshot = false
    let background = TerminalColor(header.background)
    let paintedBackground: TerminalColor?
    if let base, changedRows.isEmpty, base.background == background {
      paintedBackground = base.paintedBackground
    } else {
      paintedBackground = Self.computePaintedBackground(grid: grid, background: background)
    }
    let frame = TerminalFrame(
      columns: columns, rows: rows, grid: grid,
      foreground: TerminalColor(header.foreground), background: background,
      cursorX: Int(header.cursor_x), cursorY: Int(header.cursor_y),
      cursorVisible: header.cursor_visible,
      cursorBlinking: header.cursor_blinking, cursorStyle: Int(header.cursor_style),
      mouseTracking: header.mouse_tracking,
      hasBlinkingCells: grid.contains(where: \.hasBlinkingCells), generation: generation + 1,
      changedRows: base == nil ? nil : changedRows,
      paintedBackground: paintedBackground)
    if let base, changedRows.isEmpty, frame.sameViewport(as: base) { return base }
    generation += 1
    previous = frame
    return frame
  }

  /// Finds any non-default background colour covering at least half the cells
  /// using two stack-allocated Misra-Gries candidates (zero heap allocations).
  /// Any colour with count >= total / 2 (> total / 3) is guaranteed to survive
  /// pass 1, and uniform grids finish in a single pass.
  private static func computePaintedBackground(
    grid: [TerminalRow], background: TerminalColor
  ) -> TerminalColor? {
    var c1: UInt32 = 0
    var v1 = 0
    var c2: UInt32 = 0
    var v2 = 0
    var total = 0
    for row in grid {
      let cells = row.cells
      total += cells.count
      for cell in cells {
        let key =
          UInt32(cell.background.r) << 16 | UInt32(cell.background.g) << 8
          | UInt32(cell.background.b)
        if v1 > 0 && key == c1 {
          v1 += 1
        } else if v2 > 0 && key == c2 {
          v2 += 1
        } else if v1 == 0 {
          c1 = key
          v1 = 1
        } else if v2 == 0 {
          c2 = key
          v2 = 1
        } else {
          v1 -= 1
          v2 -= 1
        }
      }
    }
    guard total > 0, v1 > 0 || v2 > 0 else { return nil }
    let defaultKey =
      UInt32(background.red) << 16 | UInt32(background.green) << 8 | UInt32(background.blue)
    let hasCandidate1 = v1 > 0
    let hasCandidate2 = v2 > 0
    if (!hasCandidate1 || c1 == defaultKey) && (!hasCandidate2 || c2 == defaultKey) {
      return nil
    }
    if v1 == total && v2 == 0 {
      return TerminalColor(packed: c1)
    }
    var count1 = 0
    var count2 = 0
    for row in grid {
      for cell in row.cells {
        let key =
          UInt32(cell.background.r) << 16 | UInt32(cell.background.g) << 8
          | UInt32(cell.background.b)
        if hasCandidate1 && key == c1 {
          count1 += 1
        } else if hasCandidate2 && key == c2 {
          count2 += 1
        }
      }
    }
    let winnerKey: UInt32
    let winnerCount: Int
    if count1 > count2 {
      winnerKey = c1
      winnerCount = count1
    } else if count2 > count1 {
      winnerKey = c2
      winnerCount = count2
    } else if count1 > 0 {
      if c1 == defaultKey || c2 == defaultKey { return nil }
      winnerKey = min(c1, c2)
      winnerCount = count1
    } else {
      return nil
    }
    guard winnerKey != defaultKey, winnerCount * 2 >= total else { return nil }
    return TerminalColor(packed: winnerKey)
  }

  private static let blankRow = TerminalRow(
    cells: [], clusters: [], links: [], wrapped: false, flags: 0)

  private func readRow(columns: Int) -> TerminalRow? {
    var info = FlashVTRow()
    var filled = false
    let cells = [FlashVTCell](unsafeUninitializedCapacity: columns) { buffer, count in
      filled = flash_vt_row_cells(handle, buffer.baseAddress, &info)
      count = filled ? columns : 0
    }
    guard filled else { return nil }
    func strings(_ spans: UnsafePointer<FlashVTSpan>?, _ count: UInt16) -> [String] {
      guard let spans, let arena = info.arena, count > 0 else { return [] }
      return (0..<Int(count)).map {
        String(
          decoding: UnsafeBufferPointer(
            start: arena + Int(spans[$0].offset), count: Int(spans[$0].length)),
          as: UTF8.self)
      }
    }
    return TerminalRow(
      cells: cells, clusters: strings(info.clusters, info.cluster_count),
      links: strings(info.links, info.link_count), wrapped: info.wrapped, flags: info.flags)
  }
}

extension TerminalFrame {
  /// Everything a view draws besides the cells.
  fileprivate func sameViewport(as other: TerminalFrame) -> Bool {
    foreground == other.foreground && background == other.background
      && cursorX == other.cursorX && cursorY == other.cursorY
      && cursorVisible == other.cursorVisible && cursorBlinking == other.cursorBlinking
      && cursorStyle == other.cursorStyle && mouseTracking == other.mouseTracking
  }
}

extension NSColor {
  var terminalRGB: FlashRGB {
    let color = usingColorSpace(.sRGB) ?? .white
    return FlashRGB(
      r: UInt8(clamping: Int(color.redComponent * 255)),
      g: UInt8(clamping: Int(color.greenComponent * 255)),
      b: UInt8(clamping: Int(color.blueComponent * 255)))
  }
}

/// Reusable in-memory VT emulator for read-only text previews: feeds ANSI VT
/// bytes directly into Ghostty VT (`flash_vt_write`) and produces a
/// `TerminalFrame` with incremental `changedRows` diffs — zero temp file, zero
/// `forkpty`, zero `/usr/bin/less`.
public final class TerminalPreviewBuffer {
  private static let previewScrollbackLines = 512
  private let buffer: TerminalBuffer
  private var columns: Int
  private var rows: Int
  private var appliedForeground: TerminalColor?
  private var appliedBackground: TerminalColor?
  private var lastData: Data?
  private var lastFrame: TerminalFrame?

  public init(columns: Int = 80, rows: Int = 24) {
    let clampedColumns = max(1, min(1000, columns))
    let clampedRows = max(1, min(1000, rows))
    self.columns = clampedColumns
    self.rows = clampedRows
    self.buffer = TerminalBuffer(
      columns: clampedColumns, rows: clampedRows, scrollbackLines: Self.previewScrollbackLines)
  }

  /// Renders ANSI VT `data` into the grid at `(columns, rows)` using
  /// `foreground` and `background`, keeping the top of the document in view
  /// (matching a pager opened at line 1). Unchanged inputs return the cached
  /// frame; content updates at the same grid size diff each row via `memcmp` so
  /// `TerminalView` repaints only modified rows.
  public func render(
    data: Data, columns: Int, rows: Int, foreground: NSColor, background: NSColor
  ) -> TerminalFrame? {
    let cols = max(1, min(1000, columns))
    let rows = max(1, min(1000, rows))
    let fgRGB = foreground.terminalRGB
    let bgRGB = background.terminalRGB
    let fgColor = TerminalColor(fgRGB)
    let bgColor = TerminalColor(bgRGB)
    let sizeChanged = self.columns != cols || self.rows != rows
    let colorsChanged = appliedForeground != fgColor || appliedBackground != bgColor
    if !sizeChanged, !colorsChanged, lastData == data, let lastFrame {
      return lastFrame
    }
    if sizeChanged {
      self.columns = cols
      self.rows = rows
      flash_vt_resize(buffer.handle, UInt16(cols), UInt16(rows))
      buffer.invalidate()
    }
    appliedForeground = fgColor
    appliedBackground = bgColor
    flash_vt_reset(buffer.handle)
    flash_vt_colors(buffer.handle, fgRGB, bgRGB)
    let visible = Self.prefixForViewport(data, maxRows: rows)
    buffer.write(visible)
    // A long line that soft-wraps past `rows` pushes row 0 into scrollback;
    // scroll back to the top so previews always open at the start of the text.
    flash_vt_scroll(buffer.handle, -Int32(Self.previewScrollbackLines + rows))
    if colorsChanged { buffer.invalidate() }
    let frame = buffer.snapshot()
    lastData = data
    lastFrame = frame
    return frame
  }

  /// Clears cached document state before a new popup reuses this buffer.
  public func reset() {
    lastData = nil
    lastFrame = nil
    buffer.invalidate()
  }

  /// Returns the prefix of `data` covering at most `maxRows` newline-delimited
  /// lines, stopping before the `maxRows`-th `\n` (and its preceding `\r`) so
  /// a tall document never scrolls past line 1 or wastes VT parsing on lines
  /// below the viewport.
  static func prefixForViewport(_ data: Data, maxRows: Int) -> Data {
    guard maxRows > 0, !data.isEmpty else { return Data() }
    var newlines = 0
    return data.withUnsafeBytes { raw in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return data }
      for index in 0..<raw.count where base[index] == 0x0A {
        newlines += 1
        if newlines == maxRows {
          let end = index > 0 && base[index - 1] == 0x0D ? index - 1 : index
          return data.prefix(end)
        }
      }
      return data
    }
  }
}

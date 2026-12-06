import AppKit
import CoreGraphics
import FlashCore
import FlashProviders
import XCTest

@testable import flash

final class BigramMatchTests: XCTestCase {
  func testADigitAndItsShiftedSymbolMatchTheSameGlyphs() {
    let text = "3 # 3# #"
    let digit = BigramMatcher.occurrences(in: text, query: "3").map(\.location)
    XCTAssertEqual(digit, [0, 2, 4, 5, 7])
    XCTAssertEqual(BigramMatcher.occurrences(in: text, query: "#").map(\.location), digit)
    XCTAssertEqual(BigramMatcher.occurrences(in: "3$", query: "3").map(\.location), [0])
    XCTAssertTrue(BigramMatcher.sliceMatches(text: "#", location: 0, length: 1, query: "3"))
    XCTAssertTrue(BigramMatcher.sliceMatches(text: "3", location: 0, length: 1, query: "#"))
    XCTAssertFalse(BigramMatcher.sliceMatches(text: "$", location: 0, length: 1, query: "3"))
  }

  /// The pairs are the ones printed on a US key, so a layout change that
  /// moves `#` off Shift-3 fails here instead of in a session.
  func testShiftPartnersFollowTheUSKeyboard() {
    let layout = KeyboardLayout.usANSI
    for code in UInt16(0)..<UInt16(KeyboardLayout.keyCodeCount) {
      guard let plain = layout.character(keyCode: code, shift: false),
        let shifted = layout.character(keyCode: code, shift: true),
        plain.count == 1, shifted.count == 1, plain != shifted,
        let plainChar = plain.first, let shiftedChar = shifted.first,
        !plainChar.isLetter, !shiftedChar.isLetter
      else { continue }
      let text = plain + shifted
      let fromPlain = BigramMatcher.occurrences(in: text, query: plain).map(\.location)
      XCTAssertEqual(
        fromPlain, BigramMatcher.occurrences(in: text, query: shifted).map(\.location),
        "\(plain) and \(shifted)")
      XCTAssertEqual(fromPlain, [0, (plain as NSString).length], "\(plain) and \(shifted)")
    }
  }

  func testEitherCaseMatchesTheSameLetters() {
    let folded = "Vv vV"
    let lower = BigramMatcher.occurrences(in: folded, query: "v").map(\.location)
    XCTAssertEqual(lower, [0, 1, 3, 4])
    XCTAssertEqual(
      BigramMatcher.occurrences(in: folded, query: "V").map(\.location), lower)
    XCTAssertEqual(
      BigramMatcher.occurrences(in: "Aaa a", query: "a").map(\.location),
      [0, 1, 2, 4])
    XCTAssertEqual(
      BigramMatcher.occurrences(in: "Aaa a", query: "A").map(\.location),
      [0, 1, 2, 4])
    XCTAssertEqual(
      BigramMatcher.occurrences(in: "th Th tH TH", query: "T").map(\.location),
      BigramMatcher.occurrences(in: "th Th tH TH", query: "t").map(\.location))
  }

  func testAQueryThatIsNotOneCharacterMatchesNothing() {
    XCTAssertTrue(BigramMatcher.occurrences(in: "the", query: "").isEmpty)
    XCTAssertTrue(BigramMatcher.occurrences(in: "the", query: "th").isEmpty)
    XCTAssertTrue(BigramMatcher.occurrences(in: "the", query: "the").isEmpty)
  }

  func testOneEmojiIsACompleteQuery() {
    let mark = "👍"
    XCTAssertEqual(mark.count, 1)
    let hits = BigramMatcher.occurrences(in: "👍👍👍", query: mark)
    XCTAssertEqual(hits.map(\.location), [0, 2, 4])
    XCTAssertEqual(hits.map(\.length), [2, 2, 2])
  }

  func testSliceMatchFoldsCase() {
    XCTAssertTrue(BigramMatcher.sliceMatches(text: " The", location: 1, length: 2, query: "th"))
    XCTAssertTrue(BigramMatcher.sliceMatches(text: "the", location: 0, length: 2, query: "Th"))
    XCTAssertTrue(BigramMatcher.sliceMatches(text: "TH", location: 0, length: 2, query: "th"))
    XCTAssertFalse(BigramMatcher.sliceMatches(text: "th", location: 0, length: 3, query: "th"))
    XCTAssertFalse(BigramMatcher.sliceMatches(text: "th", location: -1, length: 2, query: "th"))
  }

  func testACommonLetterUsesTheSameLineBoxesAsARareOne() {
    let line = BigramMatcher.BigramLineBox(
      location: 0, length: 5, bounds: CGRect(x: 10, y: 30, width: 50, height: 12))
    let text = "eevee"
    let e = BigramMatcher.glyphRects(in: text, query: "e", lines: [line])
    let v = BigramMatcher.glyphRects(in: text, query: "v", lines: [line])
    XCTAssertEqual(e.map(\.occurrence.location), [0, 1, 3, 4])
    XCTAssertEqual(v.map(\.occurrence.location), [2])
    XCTAssertEqual(e.map(\.rect.minY), [30, 30, 30, 30])
    XCTAssertEqual(v.map(\.rect.minY), [30])
    XCTAssertGreaterThan(v[0].rect.minX, e[1].rect.minX)
    XCTAssertLessThan(v[0].rect.minX, e[2].rect.minX)
  }

  // MARK: Measured glyphs

  /// A run's frame can be far wider than its text (a list cell), so a label
  /// sits where the app says the glyph is drawn, not where the frame puts it.
  func testAMatchSitsOnTheGlyphTheAppReports() {
    let clip = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    let estimate = CGRect(x: 726, y: 300, width: 14, height: 17)
    let exact = CGRect(x: 623, y: 301, width: 6, height: 15)
    let placed = BigramMatcher.placeMeasured(
      [(estimate: estimate, exact: exact, group: 0, value: "s")], clip: clip)
    XCTAssertEqual(placed.map(\.rect), [exact])
    XCTAssertEqual(placed.map(\.value), ["s"])
  }

  func testAnAppWithoutGlyphBoundsKeepsTheEstimate() {
    let clip = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    let estimate = CGRect(x: 10, y: 10, width: 8, height: 16)
    let placed = BigramMatcher.placeMeasured(
      [(estimate: estimate, exact: nil, group: 0, value: 1)], clip: clip)
    XCTAssertEqual(placed.map(\.rect), [estimate])
  }

  /// Characters cut off by an ellipsis all report the ellipsis glyph; none of
  /// them is visible, so none is labelled. Another run's glyph is unaffected.
  func testMatchesCollapsedUnderAnEllipsisAreNotLabelled() {
    let clip = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    let ellipsis = CGRect(x: 729, y: 335, width: 9, height: 15)
    let visible = CGRect(x: 672, y: 335, width: 6, height: 15)
    let estimate = CGRect(x: 1, y: 1, width: 4, height: 4)
    let placed = BigramMatcher.placeMeasured(
      [
        (estimate: estimate, exact: visible, group: 0, value: "a26"),
        (estimate: estimate, exact: ellipsis, group: 0, value: "a52"),
        (estimate: estimate, exact: ellipsis, group: 0, value: "a77"),
        (estimate: estimate, exact: ellipsis, group: 1, value: "other run"),
      ], clip: clip)
    XCTAssertEqual(placed.map(\.value), ["a26", "other run"])
  }

  func testAGlyphDrawnOutsideTheWindowIsNotLabelled() {
    let clip = CGRect(x: 0, y: 0, width: 100, height: 100)
    let placed = BigramMatcher.placeMeasured(
      [
        (
          estimate: CGRect(x: 10, y: 10, width: 4, height: 4),
          exact: CGRect(x: 300, y: 10, width: 6, height: 12), group: 0, value: 1
        )
      ], clip: clip)
    XCTAssertTrue(placed.isEmpty)
  }

  /// The commit re-reads the glyph's bounds and keeps the landing the caller
  /// chose on the captured rect: one point left of centre in NORMAL, one
  /// point right in HOLD.
  func testTheCommitKeepsTheCallersLandingOnTheReReadGlyph() {
    let captured = CGRect(x: 10, y: 0, width: 8, height: 10)
    let reread = CGRect(x: 100, y: 20, width: 6, height: 10)
    XCTAssertEqual(
      BigramMatcher.clickPoint(
        in: reread,
        keeping: BigramMatcher.clickPoint(in: captured, selectingThrough: true), from: captured),
      CGPoint(x: 104, y: 25))
    XCTAssertEqual(
      BigramMatcher.clickPoint(
        in: reread,
        keeping: BigramMatcher.clickPoint(in: captured, selectingThrough: false), from: captured),
      CGPoint(x: 102, y: 25))
  }

  func testATrailingNewlineDoesNotTakeAColumn() {
    let line = BigramMatcher.BigramLineBox(
      location: 0, length: 3, bounds: CGRect(x: 0, y: 0, width: 20, height: 10))
    XCTAssertEqual(
      BigramMatcher.glyphRects(in: "ab\n", query: "b", lines: [line]).map(\.rect),
      [CGRect(x: 10, y: 0, width: 10, height: 10)])
  }

  func testNewlineBoxesStackFromTheTopOfTheFrame() {
    let frame = CGRect(x: 0, y: 0, width: 30, height: 20)
    let boxes = BigramMatcher.newlineBoxes(text: "ee\nv", frame: frame)
    XCTAssertEqual(boxes.map(\.location), [0, 3])
    XCTAssertEqual(boxes.map(\.bounds.minY), [10, 0])
    let hits = BigramMatcher.glyphRects(in: "ee\nv", query: "e", lines: boxes)
    XCTAssertEqual(hits.map(\.occurrence.location), [0, 1])
    XCTAssertEqual(hits.map(\.rect.minY), [10, 10])
  }

  func testWrappedBoxesFollowTheSampleGlyph() {
    let frame = CGRect(x: 0, y: 0, width: 20, height: 20)
    let glyph = CGRect(x: 0, y: 10, width: 10, height: 10)
    let boxes = BigramMatcher.wrappedBoxes(text: "eeee", frame: frame, glyph: glyph)
    XCTAssertEqual(boxes.map(\.location), [0, 2])
    XCTAssertEqual(boxes.map(\.length), [2, 2])
    XCTAssertEqual(boxes.map(\.bounds.minY), [10, 0])
  }

  func testASecondLineKeepsItsOwnBounds() {
    let lines = [
      BigramMatcher.BigramLineBox(
        location: 0, length: 4, bounds: CGRect(x: 0, y: 20, width: 30, height: 10)),
      BigramMatcher.BigramLineBox(
        location: 4, length: 1, bounds: CGRect(x: 0, y: 0, width: 10, height: 10)),
    ]
    let hits = BigramMatcher.glyphRects(in: "eve\nv", query: "v", lines: lines)
    XCTAssertEqual(hits.map(\.occurrence.location), [1, 4])
    XCTAssertEqual(hits.map(\.rect.minY), [20, 0])
  }

  func testProportionalFallbackIsSingleLineOnly() {
    let line = CGRect(x: 0, y: 0, width: 100, height: 64)
    XCTAssertTrue(BigramMatcher.allowsProportionalFallback(text: "hello", frame: line))
    XCTAssertFalse(
      BigramMatcher.allowsProportionalFallback(
        text: "hello", frame: CGRect(x: 0, y: 0, width: 100, height: 65)))
    XCTAssertFalse(BigramMatcher.allowsProportionalFallback(text: "hel\nlo", frame: line))
    XCTAssertFalse(
      BigramMatcher.allowsProportionalFallback(
        text: "hello", frame: CGRect(x: 0, y: 0, width: 100, height: 0)))
  }

  func testProportionalRectStaysInsideTheFrame() {
    let frame = CGRect(x: 10, y: 20, width: 100, height: 16)
    let head = BigramMatcher.proportionalRect(frame: frame, location: 0, length: 2, totalUTF16: 10)
    XCTAssertEqual(head, CGRect(x: 10, y: 20, width: 20, height: 16))
    let tail = BigramMatcher.proportionalRect(frame: frame, location: 8, length: 2, totalUTF16: 10)
    XCTAssertEqual(tail?.maxX, frame.maxX)
    XCTAssertEqual(tail?.width, 20)
    let thin = BigramMatcher.proportionalRect(
      frame: frame, location: 0, length: 1, totalUTF16: 1000)
    XCTAssertEqual(thin?.width, 4)
    XCTAssertNil(
      BigramMatcher.proportionalRect(frame: frame, location: 0, length: 2, totalUTF16: 0))
  }

  func testDedupeKeepsTheFirstOfTwoCloseCenters() {
    let first = CGRect(x: 0, y: 0, width: 10, height: 10)
    let same = CGRect(x: 1, y: 1, width: 10, height: 10)
    let other = CGRect(x: 30, y: 0, width: 10, height: 10)
    let kept = BigramMatcher.dedupe([
      (rect: first, value: "a"),
      (rect: same, value: "b"),
      (rect: other, value: "c"),
    ])
    XCTAssertEqual(kept.map(\.value), ["a", "c"])

    // Centers straddling a 4 pt spatial-grid boundary still dedupe when <= 2 pt apart:
    // (3.5, 3.5) and (4.5, 4.5) are ~1.41 pt apart; (8.0, 3.5) stays distinct.
    let leftOfBoundary = CGRect(x: 1.5, y: 1.5, width: 4, height: 4)
    let rightOfBoundary = CGRect(x: 2.5, y: 2.5, width: 4, height: 4)
    let separated = CGRect(x: 6.0, y: 1.5, width: 4, height: 4)
    let boundary = BigramMatcher.dedupe([
      (rect: leftOfBoundary, value: "left"),
      (rect: rightOfBoundary, value: "right"),
      (rect: separated, value: "far"),
    ])
    XCTAssertEqual(boundary.map(\.value), ["left", "far"])
  }

  func testOwnStringPrefersTheVisibleAttributeAndKeepsRawText() {
    XCTAssertEqual(
      BigramText.ownString(
        role: "AXStaticText", title: "title", value: "  th  ", descendantEmitted: false),
      "  th  ")
    XCTAssertEqual(
      BigramText.ownString(
        role: "AXButton", title: "OK", value: "value", descendantEmitted: false),
      "OK")
    XCTAssertEqual(
      BigramText.ownString(role: "AXButton", title: "x", value: "Go", descendantEmitted: false),
      "x")
    XCTAssertEqual(
      BigramText.ownString(role: "AXStaticText", title: nil, value: "a", descendantEmitted: false),
      "a")
    XCTAssertNil(
      BigramText.ownString(role: "AXButton", title: "OK", value: nil, descendantEmitted: true))
    XCTAssertNil(
      BigramText.ownString(role: "AXImage", title: "icon", value: nil, descendantEmitted: false))
    XCTAssertNil(
      BigramText.ownString(role: "AXStaticText", title: " ", value: " ", descendantEmitted: false))
  }

  func testEasyMotionUsesTheSameWindowFrameAsTargetHints() {
    let window = CGRect(x: 10, y: 20, width: 800, height: 400)
    XCTAssertEqual(BigramSearch.hintWindow(window, fallback: .zero), window)
    XCTAssertEqual(BigramSearch.hintWindow(.null, fallback: window), window)
    XCTAssertEqual(BigramSearch.hintWindow(.zero, fallback: window), window)
  }

  func testTerminalGridPlacesALetterOnItsCell() {
    let window = CGRect(x: 10, y: 20, width: 800, height: 400)
    let cells = TerminalTextGrid.evenCell(window: window, columns: 80, rows: 20)
    let grid = TerminalTextGrid.Grid(
      cellWidth: cells.width,
      cellHeight: cells.height,
      padX: cells.padX,
      padY: cells.padY,
      origin: CGPoint(x: window.minX, y: window.minY),
      windowHeight: window.height,
      lines: [TerminalTextGrid.contentLine("v", row: 0, origin: 0)])
    let targets = grid.targets(matching: "v", pid: 7)
    XCTAssertEqual(targets.count, 1)
    XCTAssertEqual(
      targets[0].resolvedClickPoint(preferred: .zero),
      BigramMatcher.clickPoint(in: targets[0].frame))
    // HOLD lands one point right instead, so a held button's selection
    // ends on the letter rather than before it.
    let frame = targets[0].frame
    XCTAssertEqual(
      BigramMatcher.clickPoint(in: frame, selectingThrough: true),
      CGPoint(x: frame.midX + 1, y: frame.midY))
    XCTAssertEqual(
      BigramMatcher.clickPoint(in: frame, selectingThrough: false),
      CGPoint(x: frame.midX - 1, y: frame.midY))
    XCTAssertEqual(targets[0].frame.minX, window.minX, accuracy: 0.01)
    XCTAssertEqual(
      targets[0].frame.maxY, window.maxY, accuracy: 0.01,
      "row 0 sits on the top edge of the window")
  }

  /// The tmux plugin's grid for a top status, a centred top-border title
  /// and a pane below both: the formats lay out on their own cells.
  func testTerminalLetterSearchIncludesTheStatusLineAndCentredPaneTitles() throws {
    let reply = PluginTextGrid(
      columns: 20, rows: 6,
      lines: [
        .format(row: 0, column: 0, width: 20, format: "#[fg=colour178 bold]za"),
        .format(row: 1, column: 10, width: 9, format: "#[align=centre] a"),
        .text(row: 2, column: 10, text: "xa"),
      ])
    let placed = TerminalTextGrid.placedLines(reply)
    XCTAssertEqual(placed.count, 3)
    let status = placed[0]
    XCTAssertEqual(status.row, 0)
    XCTAssertFalse(status.text.contains("#"))
    XCTAssertFalse(status.text.contains("colour"))
    XCTAssertEqual(status.span(location: 1, length: 1)?.column, 1)
    let title = placed[1]
    XCTAssertEqual(title.row, 1)
    XCTAssertFalse(title.text.contains("#"))
    let titleHit = try XCTUnwrap(BigramMatcher.occurrences(in: title.text, query: "a").first)
    XCTAssertEqual(title.span(location: titleHit.location, length: 1)?.column, 14)

    let window = CGRect(x: 0, y: 0, width: 200, height: 60)
    let grid = try XCTUnwrap(TerminalTextGrid.grid(reply, window: window))
    XCTAssertEqual(grid.cellWidth, 10, accuracy: 0.01)
    XCTAssertEqual(grid.cellHeight, 10, accuracy: 0.01)
    let hits = grid.targets(matching: "a", pid: 3)
    XCTAssertEqual(hits.count, 3)
    XCTAssertEqual(hits.map(\.frame.maxY).sorted(by: >), [60, 50, 40])
    let content = try XCTUnwrap(hits.first { $0.frame.maxY == 40 })
    XCTAssertEqual(content.frame.minX, 110, accuracy: 0.01)
    XCTAssertTrue(content.isTextInput, "pane text cells are terminal text inputs")
    let statusHit = try XCTUnwrap(hits.first { $0.frame.maxY == 60 })
    XCTAssertEqual(statusHit.frame.minX, 10, accuracy: 0.01)
    XCTAssertFalse(statusHit.isTextInput, "tmux status bar format line is not a text input")
    let titleHitFrame = try XCTUnwrap(hits.first { $0.frame.maxY == 50 })
    XCTAssertEqual(titleHitFrame.frame.minX, 140, accuracy: 0.01)
    XCTAssertFalse(titleHitFrame.isTextInput, "pane border title format line is not a text input")
    XCTAssertEqual(hits.map(\.accessibilityLabel), ["a", "a", "a"])

    // A grid whose only line lays out blank has nothing to search.
    let blank = PluginTextGrid(
      columns: 4, rows: 1, lines: [.format(row: 0, column: 0, width: 4, format: "#[fg=red]  ")])
    XCTAssertNil(TerminalTextGrid.grid(blank, window: window))
  }

  /// A terminal that centres its grid says where the cells are; the host
  /// places a letter there and reads no terminal's configuration.
  func testAMeasuredCellPlacesTheGridWhereThePluginSays() throws {
    let window = CGRect(x: 100, y: 50, width: 803, height: 603)
    let reply = PluginTextGrid(
      columns: 80, rows: 30, lines: [.text(row: 2, column: 4, text: "a")],
      cell: PluginTextGrid.Cell(width: 10, height: 20, padX: 1.5, padY: 1.5))
    let hit = try XCTUnwrap(
      TerminalTextGrid.grid(reply, window: window)?.targets(matching: "a", pid: 9).first)
    XCTAssertEqual(
      hit.frame,
      CGRect(x: 100 + 1.5 + 4 * 10, y: 50 + 603 - 1.5 - 3 * 20, width: 10, height: 20))

    // Without one, the window is divided evenly.
    let even = PluginTextGrid(
      columns: 80, rows: 30, lines: [.text(row: 2, column: 4, text: "a")])
    let evenHit = try XCTUnwrap(
      TerminalTextGrid.grid(even, window: window)?.targets(matching: "a", pid: 9).first)
    XCTAssertEqual(evenHit.frame.width, 803.0 / 80, accuracy: 0.001)
    XCTAssertEqual(evenHit.frame.minX, 100 + 4 * 803.0 / 80, accuracy: 0.001)
  }

  func testATextGridReplyDecodesItsCellOrIsRefusedWhole() {
    let base = ProtocolV1.HintsTextGridReply(
      columns: 80, rows: 24, lines: [.text(row: 0, column: 0, text: "a")], cell: nil)
    XCTAssertNil(PluginWireCodec.textGrid(from: .ok(base.encodeBinary()))?.cell)

    var measured = base
    measured.cell = ProtocolV1.TextGridCell(width: 9, height: 18.5, padX: 0, padY: 5.5)
    XCTAssertEqual(
      PluginWireCodec.textGrid(from: .ok(measured.encodeBinary()))?.cell,
      PluginTextGrid.Cell(width: 9, height: 18.5, padX: 0, padY: 5.5))

    for badCell in [
      ProtocolV1.TextGridCell(width: 0, height: 18, padX: 0, padY: 0),
      ProtocolV1.TextGridCell(width: 9, height: 18, padX: -1, padY: 0),
      ProtocolV1.TextGridCell(width: 9, height: -1, padX: 0, padY: 0),
      ProtocolV1.TextGridCell(width: .nan, height: 18, padX: 0, padY: 0),
    ] {
      var refused = base
      refused.cell = badCell
      XCTAssertNil(PluginWireCodec.textGrid(from: .ok(refused.encodeBinary())), "\(badCell)")
    }
    // Truncated, invalid, and trailing-byte binary payloads are refused too.
    XCTAssertNil(PluginWireCodec.textGrid(from: .ok(Data([0xFF, 0x00]))))
    var trailing = base.encodeBinary()
    trailing.append(0x00)
    XCTAssertNil(PluginWireCodec.textGrid(from: .ok(trailing)))
  }

  func testStatusFormatsLayOutWithoutStyleMarkers() throws {
    let statusLine = try XCTUnwrap(
      TerminalTextGrid.placedLine(
        format:
          "#[align=left] #[fg=colour178 bold][scratch@macbook]#[fg=colour245 nobold]  #[range=user|3 fg=colour245]3:flash#[norange fg=colour245]  ",
        width: 256, row: 0, origin: 0))
    XCTAssertFalse(statusLine.text.contains("#"))
    XCTAssertTrue(statusLine.text.contains("[scratch@macbook]"))
    XCTAssertTrue(statusLine.text.contains("3:flash"))
    XCTAssertEqual(statusLine.units.first?.column, 0)

    let live = try XCTUnwrap(
      TerminalTextGrid.placedLine(
        format: "#[align=centre] [codex busy] Mirror | tma-monorepo ",
        width: 128, row: 1, origin: 0))
    XCTAssertFalse(live.text.contains("#"))
    XCTAssertTrue(live.text.contains("tma-monorepo"))
    XCTAssertTrue(live.text.contains("[codex busy]"))
    let hits = BigramMatcher.occurrences(in: live.text, query: "a")
    XCTAssertFalse(hits.isEmpty)
    for hit in hits {
      let column = try XCTUnwrap(live.span(location: hit.location, length: hit.length)).column
      XCTAssertGreaterThanOrEqual(column, 0)
      XCTAssertLessThan(column, 128)
    }
  }

  /// Providers answer in hint order, one at a time; an empty or missing grid
  /// passes to the next and the first grid with a line ends the search.
  func testTheFirstHintProviderWithAGridWins() {
    let grid = PluginTextGrid(columns: 1, rows: 1, lines: [.text(row: 0, column: 0, text: "a")])
    let replies: [String: PluginTextGrid?] = [
      "missing": nil,
      "empty": PluginTextGrid(columns: 0, rows: 0, lines: []),
      "grid": grid,
      "later": grid,
    ]
    var asked: [String] = []
    var answers: [PluginTextGrid?] = []
    TerminalTextGrid.firstGrid(
      from: ["missing", "empty", "grid", "later"][...],
      request: { name, reply in
        asked.append(name)
        reply(replies[name] ?? nil)
      },
      completion: { answers.append($0) })
    XCTAssertEqual(asked, ["missing", "empty", "grid"])
    XCTAssertEqual(answers, [grid])

    answers = []
    TerminalTextGrid.firstGrid(
      from: ["missing", "empty"][...],
      request: { name, reply in reply(replies[name] ?? nil) },
      completion: { answers.append($0) })
    XCTAssertEqual(answers, [nil])
  }

  /// A null front window collects no Accessibility text, as a terminal that
  /// draws its own glyphs does, so the search asks for a text grid.
  private func gridlessTerminal() -> AppContext {
    AppContext(
      bundleIdentifier: "com.example.term", processID: 4242,
      runningApp: NSRunningApplication.current, frontWindowFrame: .null,
      allScreensFrame: .null)
  }

  /// Run every block main has queued so far.
  private func drainMain() {
    let drained = expectation(description: "main drained")
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 5)
  }

  /// Replies the test answers by hand, recorded on the search queue.
  private final class OwedGrids {
    var replies: [(PluginTextGrid?) -> Void] = []
  }

  private func startGridSearch(
    _ search: BigramSearch, owed: OwedGrids,
    deliver: @escaping (BigramSearch.Result) -> Void
  ) {
    search.start(
      context: gridlessTerminal(), screenH: 900,
      discoverFrame: { _ in CGRect(x: 0, y: 0, width: 200, height: 60) },
      requestTextGrid: { _, reply in owed.replies.append(reply) },
      deliver: deliver)
  }

  /// The grid arrives after the letter: the search waits for it rather than
  /// answering from an empty corpus, and the AX queue is free meanwhile.
  func testALetterTypedBeforeItsTextGridArrivesWaitsForIt() throws {
    let queue = DispatchQueue(label: "flash.tests.bigram")
    let search = BigramSearch(queue: queue)
    let owed = OwedGrids()
    var results: [BigramSearch.Result] = []
    let generation = search.invalidate()
    startGridSearch(search, owed: owed) { results.append($0) }
    search.setQuery("a")
    queue.sync {}
    drainMain()
    XCTAssertTrue(results.isEmpty)
    XCTAssertEqual(owed.replies.count, 1)

    owed.replies[0](
      PluginTextGrid(columns: 20, rows: 6, lines: [.text(row: 2, column: 10, text: "xa")]))
    queue.sync {}
    drainMain()
    let result = try XCTUnwrap(results.first)
    XCTAssertEqual(results.count, 1)
    XCTAssertEqual(result.generation, generation)
    XCTAssertEqual(result.runCount, 1)
    let target = try XCTUnwrap(result.targets.first)
    XCTAssertEqual(result.targets.count, 1)
    XCTAssertEqual(target.frame.minX, 110, accuracy: 0.01)
    XCTAssertEqual(target.frame.maxY, 40, accuracy: 0.01)
  }

  /// A replaced session never presents the previous session's grid: its
  /// late reply is dropped, and the new one answers from its own.
  func testALateTextGridOfAReplacedSessionIsDropped() throws {
    let queue = DispatchQueue(label: "flash.tests.bigram")
    let search = BigramSearch(queue: queue)
    let owed = OwedGrids()
    var results: [BigramSearch.Result] = []
    search.invalidate()
    startGridSearch(search, owed: owed) { results.append($0) }
    queue.sync {}
    let current = search.invalidate()
    startGridSearch(search, owed: owed) { results.append($0) }
    search.setQuery("a")
    queue.sync {}
    XCTAssertEqual(owed.replies.count, 2)

    let stale = PluginTextGrid(
      columns: 20, rows: 6, lines: [.text(row: 0, column: 0, text: "aaaa")])
    owed.replies[0](stale)
    queue.sync {}
    drainMain()
    XCTAssertTrue(results.isEmpty, "the current session still waits for its own grid")

    owed.replies[1](nil)
    queue.sync {}
    drainMain()
    let result = try XCTUnwrap(results.first)
    XCTAssertEqual(results.count, 1)
    XCTAssertEqual(result.generation, current)
    XCTAssertTrue(result.targets.isEmpty)
    XCTAssertEqual(result.runCount, 0)
  }

  func testABigramCommitAimsOnePointLeftOfTheMatchCenter() {
    let frame = CGRect(x: 10, y: 20, width: 30, height: 10)
    XCTAssertEqual(
      BigramMatcher.clickPoint(in: frame),
      CGPoint(x: frame.midX - 1, y: frame.midY))
    let hint = AssignedHint(
      target: JumpTarget(id: "bigram-1-0", frame: frame, providerID: "bigram"),
      label: "a")
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: hint, fontSize: 14),
      BigramMatcher.clickPoint(in: frame))
  }

  /// The text jump is `s`, one of Flash's three targeting primitives with `f` and `F`.
  func testDefaultSClicksText() {
    let config = Config.default
    let key = NormalModeInterpreter.canonicalizeMappingKey("s")
    let mapping = config.mode.normal.first { $0.key == key }
    XCTAssertEqual(
      mapping?.action,
      .flashCommand(.mouseText(.click(.leftClick, modifiers: []))))
  }

  /// Pressing Space inside `mouse text` labels word starts over the already
  /// collected text grid or AX corpus with zero extra AX walks or IPC requests,
  /// and typing a character afterwards still reuses the same collected tokens.
  func testMouseTextWordStartsReusesCollectedTokensWithZeroExtraWalk() throws {
    let queue = DispatchQueue(label: "flash.tests.bigram.wordstarts")
    let search = BigramSearch(queue: queue)
    let owed = OwedGrids()
    var axWalks = 0
    var results: [BigramSearch.Result] = []
    let emptyCorpus = BigramTextCollector.collect(in: gridlessTerminal(), screenH: 900)

    search.invalidate()
    search.start(
      context: gridlessTerminal(), screenH: 900,
      discoverFrame: { _ in CGRect(x: 0, y: 0, width: 200, height: 60) },
      requestTextGrid: { _, reply in owed.replies.append(reply) },
      isTerminalEmulator: { $0 == "com.example.term" },
      collectCorpus: { _, _ in
        axWalks += 1
        return emptyCorpus
      },
      deliver: { results.append($0) })
    search.setWordStarts()
    queue.sync {}
    XCTAssertEqual(owed.replies.count, 1)
    XCTAssertEqual(axWalks, 0)

    owed.replies[0](
      PluginTextGrid(
        columns: 20, rows: 6, lines: [.text(row: 0, column: 0, text: "alpha beta gamma")]))
    queue.sync {}
    drainMain()

    let wordResult = try XCTUnwrap(results.first)
    XCTAssertTrue(wordResult.isWordStarts)
    XCTAssertEqual(wordResult.targets.count, 3)
    XCTAssertEqual(wordResult.targets.map(\.accessibilityLabel), ["alpha", "beta", "gamma"])
    XCTAssertTrue(
      wordResult.targets.allSatisfy { $0.providerID == BigramTextCollector.wordProviderID })
    XCTAssertEqual(axWalks, 0, "word starts must reuse collected tokens without extra AX walk")

    // Word hints commit at the leading edge (`WordMatcher.clickPoint`).
    let firstWord = AssignedHint(target: wordResult.targets[0], label: "a")
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: firstWord, fontSize: 14),
      WordMatcher.clickPoint(in: wordResult.targets[0].frame))

    // Switching from word starts to a character query still performs zero extra collection.
    results.removeAll()
    search.setQuery("b")
    queue.sync {}
    drainMain()
    let charResult = try XCTUnwrap(results.first)
    XCTAssertFalse(charResult.isWordStarts)
    XCTAssertEqual(charResult.targets.count, 1)
    XCTAssertEqual(owed.replies.count, 1, "must not re-request text_grid")
    XCTAssertEqual(axWalks, 0, "must not re-walk AX")
  }

  /// For declared terminal emulators, `BigramSearch` queries plugin `text_grid`
  /// FIRST without wasting an empty AX walk, falling back to AX only if the
  /// plugin declines.
  func testDeclaredTerminalQueriesTextGridBeforeAXWalk() throws {
    let queue = DispatchQueue(label: "flash.tests.bigram.terminal")
    let search = BigramSearch(queue: queue)
    let owed = OwedGrids()
    var axWalks = 0
    var results: [BigramSearch.Result] = []
    let emptyCorpus = BigramTextCollector.collect(in: gridlessTerminal(), screenH: 900)

    search.invalidate()
    search.start(
      context: gridlessTerminal(), screenH: 900,
      discoverFrame: { _ in CGRect(x: 0, y: 0, width: 200, height: 60) },
      requestTextGrid: { _, reply in owed.replies.append(reply) },
      isTerminalEmulator: { $0 == "com.example.term" },
      collectCorpus: { _, _ in
        axWalks += 1
        return emptyCorpus
      },
      deliver: { results.append($0) })
    search.setQuery("x")
    queue.sync {}
    XCTAssertEqual(axWalks, 0, "terminal must ask text_grid before running an AX walk")
    XCTAssertEqual(owed.replies.count, 1)

    owed.replies[0](
      PluginTextGrid(columns: 20, rows: 6, lines: [.text(row: 0, column: 2, text: "xyz")]))
    queue.sync {}
    drainMain()
    XCTAssertEqual(axWalks, 0, "when text_grid succeeds, AX walk is never run")
    XCTAssertEqual(results.first?.targets.count, 1)

    // When text_grid declines (nil), AX fallback runs once.
    results.removeAll()
    owed.replies.removeAll()
    search.invalidate()
    search.start(
      context: gridlessTerminal(), screenH: 900,
      discoverFrame: { _ in CGRect(x: 0, y: 0, width: 200, height: 60) },
      requestTextGrid: { _, reply in owed.replies.append(reply) },
      isTerminalEmulator: { $0 == "com.example.term" },
      collectCorpus: { _, _ in
        axWalks += 1
        return emptyCorpus
      },
      deliver: { results.append($0) })
    search.setQuery("x")
    queue.sync {}
    XCTAssertEqual(axWalks, 0)
    owed.replies[0](nil)
    queue.sync {}
    drainMain()
    XCTAssertEqual(axWalks, 1, "declined text_grid falls back to AX corpus")
  }

  func testBigramSearchFiltersTextGridAgainstVisibleRegionsAndShortCircuitsOccludedWindow() throws {
    let window = CGRect(x: 0, y: 0, width: 200, height: 60)
    let visibleLeftHalf = [CGRect(x: 0, y: 0, width: 100, height: 60)]
    let queue = DispatchQueue(label: "flash.tests.bigram.occlusion")
    let search = BigramSearch(queue: queue)
    let owed = OwedGrids()
    var results: [BigramSearch.Result] = []

    // Line has 'a' at col 2 (x=20..30, visible) and col 15 (x=150..160, occluded).
    search.invalidate()
    search.start(
      context: gridlessTerminal(), screenH: 900,
      discoverFrame: { _ in window },
      discoverDiscoveryFrame: { ctx in
        let clipped = AppContext(
          bundleIdentifier: ctx.bundleIdentifier, processID: ctx.processID,
          runningApp: ctx.runningApp, frontWindowFrame: window,
          allScreensFrame: window, visibleRegions: visibleLeftHalf)
        return AppMonitor.DiscoveryFrame(
          providerContext: clipped, visibleRegions: visibleLeftHalf, occlusion: nil)
      },
      requestTextGrid: { _, reply in owed.replies.append(reply) },
      isTerminalEmulator: { _ in true },
      deliver: { results.append($0) })
    search.setQuery("a")
    queue.sync {}
    owed.replies[0](
      PluginTextGrid(
        columns: 20, rows: 6, lines: [.text(row: 0, column: 0, text: "..a............a")]))
    queue.sync {}
    drainMain()
    let partial = try XCTUnwrap(results.first)
    XCTAssertEqual(partial.targets.count, 1, "occluded right-half match must be filtered out")
    XCTAssertLessThan(partial.targets[0].frame.midX, 100)

    // Fully occluded window (visibleRegions == []) short-circuits without IPC or AX walk.
    results.removeAll()
    var gridRequests = 0
    var axWalks = 0
    search.invalidate()
    search.start(
      context: gridlessTerminal(), screenH: 900,
      discoverFrame: { _ in window },
      discoverDiscoveryFrame: { ctx in
        AppMonitor.DiscoveryFrame(providerContext: ctx, visibleRegions: [], occlusion: nil)
      },
      requestTextGrid: { _, reply in
        gridRequests += 1
        reply(nil)
      },
      isTerminalEmulator: { _ in true },
      collectCorpus: { ctx, h in
        axWalks += 1
        return BigramTextCollector.collect(in: ctx, screenH: h)
      },
      deliver: { results.append($0) })
    search.setQuery("a")
    queue.sync {}
    drainMain()
    XCTAssertEqual(gridRequests, 0)
    XCTAssertEqual(axWalks, 0)
    XCTAssertEqual(results.first?.targets.count, 0)

    // Pure point visibility helper respects both narrowed scroll clip and WindowServer visibleRegions.
    let scrollClip = CGRect(x: 0, y: 0, width: 150, height: 60)
    XCTAssertTrue(
      BigramTextCollector.isPointVisible(
        CGPoint(x: 50, y: 30), inClip: scrollClip, visibleRegions: visibleLeftHalf))
    XCTAssertFalse(
      BigramTextCollector.isPointVisible(
        CGPoint(x: 120, y: 30), inClip: scrollClip, visibleRegions: visibleLeftHalf))
    XCTAssertFalse(
      BigramTextCollector.isPointVisible(
        CGPoint(x: 180, y: 30), inClip: scrollClip, visibleRegions: nil))
  }

  func testBigramTextCollectorTextInputClassificationRespectsEditableAncestry() {
    // Plain static text outside an input is not a text input.
    XCTAssertFalse(
      BigramTextCollector.isTextInputNode(
        role: "AXStaticText", subrole: nil, editable: nil, insideTextInput: false))
    // Static text inside a contenteditable composer inherits text-input status.
    XCTAssertTrue(
      BigramTextCollector.isTextInputNode(
        role: "AXStaticText", subrole: nil, editable: nil, insideTextInput: true))
    // Contenteditable AXGroup itself is a text input.
    XCTAssertTrue(
      BigramTextCollector.isTextInputNode(
        role: "AXGroup", subrole: nil, editable: true, insideTextInput: false))
    // Standard editable fields are text inputs; explicit AXEditable == false opts out.
    XCTAssertTrue(
      BigramTextCollector.isTextInputNode(
        role: "AXTextArea", subrole: nil, editable: nil, insideTextInput: false))
    XCTAssertFalse(
      BigramTextCollector.isTextInputNode(
        role: "AXTextArea", subrole: nil, editable: false, insideTextInput: false))
    XCTAssertFalse(
      BigramTextCollector.isTextInputNode(
        role: "AXStaticText", subrole: nil, editable: false, insideTextInput: true))
    // Links and plain buttons never inherit text-input status from an editable ancestor,
    // while search-field subrole triggers remain text inputs.
    XCTAssertFalse(
      BigramTextCollector.isTextInputNode(
        role: "AXLink", subrole: nil, editable: true, insideTextInput: true))
    XCTAssertFalse(
      BigramTextCollector.isTextInputNode(
        role: "AXButton", subrole: nil, editable: true, insideTextInput: true))
    XCTAssertTrue(
      BigramTextCollector.isTextInputNode(
        role: "AXButton", subrole: "AXSearchField", editable: nil, insideTextInput: false))
  }
}

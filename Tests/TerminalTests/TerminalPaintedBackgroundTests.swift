import XCTest

@testable import FlashTerminal

/// A full-screen program that paints its own background (btop, tokscale)
/// names it, so the surface around the grid can match; text on the
/// terminal's default background names nothing.
final class TerminalPaintedBackgroundTests: XCTestCase {
  func testAProgramPaintingMostCellsNamesItsBackground() throws {
    // Erasing with a background set fills the screen with it.
    let painted = try frameFromPTY(
      "\u{1B}[48;2;10;20;30m\u{1B}[2J\u{1B}[Hbtop", columns: 20, rows: 6)
    XCTAssertEqual(painted.paintedBackground?.red, 10)
    XCTAssertEqual(painted.paintedBackground?.green, 20)
    XCTAssertEqual(painted.paintedBackground?.blue, 30)
    XCTAssertNotEqual(painted.paintedBackground, painted.background)
  }

  func testTextOnTheDefaultBackgroundNamesNothing() throws {
    XCTAssertNil(try frameFromPTY("plain text", columns: 20, rows: 6).paintedBackground)
    // One painted row of six is a panel, not the program's background.
    let panel = try frameFromPTY("\u{1B}[48;2;10;20;30m\u{1B}[2K\u{1B}[0m", columns: 20, rows: 6)
    XCTAssertNil(panel.paintedBackground)
  }

  func testPrecomputedPaintedBackgroundHandlesExactHalfThreeColorSplitAndCursorReuse() throws {
    let buffer = TerminalBuffer(columns: 4, rows: 1, scrollbackLines: 0)
    // Order [B, A, C, A]: A covers exactly 50% alongside two other colours.
    buffer.write(
      Data(
        ("\u{1B}[48;2;1;2;3m \u{1B}[48;2;10;20;30m \u{1B}[48;2;4;5;6m \u{1B}[48;2;10;20;30m \u{1B}[0m")
          .utf8))
    let first = try XCTUnwrap(buffer.snapshot())
    XCTAssertEqual(first.paintedBackground?.red, 10)
    XCTAssertEqual(first.paintedBackground?.green, 20)
    XCTAssertEqual(first.paintedBackground?.blue, 30)

    // Cursor-only movement produces empty changedRows and reuses paintedBackground.
    buffer.write(Data("\u{1B}[1;2H".utf8))
    let moved = try XCTUnwrap(buffer.snapshot())
    XCTAssertEqual(moved.changedRows, [])
    XCTAssertEqual(moved.paintedBackground, first.paintedBackground)

    // Exact 50/50 split with the terminal's own default background yields nil.
    buffer.write(Data("\u{1B}[0m\u{1B}[2J\u{1B}[H\u{1B}[48;2;10;20;30m  \u{1B}[0m".utf8))
    let halfDefault = try XCTUnwrap(buffer.snapshot())
    XCTAssertNil(halfDefault.paintedBackground)
  }

  func testZeroAllocFrameBlankAndContentInspection() throws {
    let buffer = TerminalBuffer(columns: 10, rows: 6, scrollbackLines: 0)
    let empty = try XCTUnwrap(buffer.snapshot())
    XCTAssertFalse(empty.hasNonWhitespaceContent)
    XCTAssertEqual(empty.trailingBlankRowCount, 6)

    buffer.write(Data("   \r\n   \u{00A0}  ".utf8))
    let spacesOnly = try XCTUnwrap(buffer.snapshot())
    XCTAssertFalse(spacesOnly.hasNonWhitespaceContent)
    XCTAssertEqual(spacesOnly.trailingBlankRowCount, 6)

    buffer.write(Data("\u{1B}[1;1Hrow0\u{1B}[3;1Hrow2".utf8))
    let report = try XCTUnwrap(buffer.snapshot())
    XCTAssertTrue(report.hasNonWhitespaceContent)
    XCTAssertEqual(report.trailingBlankRowCount, 3)

    buffer.write(Data("\u{1B}[6;1H👩‍💻".utf8))
    let clusterOnLastRow = try XCTUnwrap(buffer.snapshot())
    XCTAssertTrue(clusterOnLastRow.hasNonWhitespaceContent)
    XCTAssertEqual(clusterOnLastRow.trailingBlankRowCount, 0)
  }
}

import XCTest

@testable import flash

/// Segment budgets and where an overflow cut falls.
final class StatusBarOverflowTests: XCTestCase {
  private let cell: CGFloat = 8
  private let edge: CGFloat = 0
  private let margin: CGFloat = 8
  private let housing: CGFloat = 192  // 24 columns at cellWidth 8

  private func segments(
    for document: StatusFormatDocument, columns: Int, notchWidth: CGFloat? = nil,
    margin: CGFloat? = nil, minimumLaneColumns: Int = 8, physicalNotch: CGRect? = nil
  ) -> StatusBarSegments {
    func present(_ lane: StatusBarOverflow.Lane) -> Bool {
      document.runs.contains {
        !$0.isStyleBoundary && NativeStatusBarSurface.lane($0.alignment) == lane
      }
    }
    let centreColumns = document.runs.reduce(0) { total, run in
      guard !run.isStyleBoundary, NativeStatusBarSurface.lane(run.alignment) == .notch else {
        return total
      }
      return total + StatusFormatCells.width(run.text, styles: false)
    }
    return StatusBarSegments.make(
      barWidth: CGFloat(columns) * cell, cellWidth: cell, edgePadding: edge,
      notchMargin: margin ?? self.margin, notchWidth: notchWidth ?? housing,
      gutterColumns: 2, hasLeft: present(.left), hasRight: present(.right),
      hasNotch: present(.notch), centreContentColumns: centreColumns,
      physicalNotch: physicalNotch, minimumLaneColumns: minimumLaneColumns)
  }

  private func texts(
    _ source: String, columns: Int, notchWidth: CGFloat = 0, margin: CGFloat = 0,
    minimumLaneColumns: Int = 0
  ) -> [String] {
    let document = StatusFormatDocument.parse(source)
    let segs = segments(
      for: document, columns: columns, notchWidth: notchWidth, margin: margin,
      minimumLaneColumns: minimumLaneColumns)
    let fitted = NativeStatusBarSurface.fitted(document, budgets: segs.budgets(columns: columns))
    return fitted.runs.filter { !$0.isStyleBoundary }.map(\.text)
  }

  /// The centre slot is the housing. A longer label does not widen it, and a
  /// bar too narrow for the housing drops the slot.
  func testTheCentreMatchesTheHousingInsteadOfItsLabel() {
    for count in [6, 45, 200] {
      let doc = StatusFormatDocument.parse(
        "L#[align=notch]\(String(repeating: "C", count: count))#[align=right]R")
      let segs = segments(for: doc, columns: 100)
      XCTAssertEqual(segs.notch.width, housing, accuracy: 0.001)
      XCTAssertEqual(segs.notch.midX, 50 * cell, accuracy: 0.001)
    }
    let empty = StatusFormatDocument.parse("L#[align=right]R")
    XCTAssertEqual(segments(for: empty, columns: 100).notch.width, 0)

    let narrow = StatusFormatDocument.parse("L#[align=notch]CCCCCC#[align=right]R")
    XCTAssertEqual(segments(for: narrow, columns: 16).notch.width, 0)

    let hug = segments(for: narrow, columns: 100, notchWidth: 0)
    XCTAssertEqual(hug.notch.width, CGFloat(6 + 4) * cell, accuracy: 0.001)
  }

  /// `#[align=centre]` reserves the same housing as `#[align=notch]`. A longer
  /// label is cut, and the housing does not move to fit it.
  func testCentreReservesTheHousingAndCutsALongerLabel() {
    let source = "LEFT#[align=centre]\(String(repeating: "C", count: 40))#[align=right]RIGHT"
    let centreDoc = StatusFormatDocument.parse(source)
    let notchDoc = StatusFormatDocument.parse(
      source.replacingOccurrences(of: "align=centre", with: "align=notch"))
    let centreSegs = segments(for: centreDoc, columns: 100)
    let notchSegs = segments(for: notchDoc, columns: 100)
    XCTAssertEqual(centreSegs.notch, notchSegs.notch)
    let fittedCentre = NativeStatusBarSurface.fitted(
      centreDoc, budgets: centreSegs.budgets(columns: 100))
    let label = fittedCentre.runs.filter { $0.alignment == .centre }.map(\.text).joined()
    XCTAssertTrue(label.hasSuffix("…"), label)
    XCTAssertLessThan(label.count, 40)
  }

  /// Both side segments get the same column budget, including when the split
  /// leaves an odd column. That column stays unused.
  func testSideBudgetsAreEqual() {
    let doc = StatusFormatDocument.parse(
      "L#[align=notch]\(String(repeating: "C", count: 45))#[align=right]R")
    let plan = segments(for: doc, columns: 100)
    XCTAssertEqual(plan.leftColumns, 37)
    XCTAssertEqual(plan.rightColumns, 37)
    XCTAssertEqual(plan.centreColumns, 20, "the housing interior, after both gutters")
    let odd = segments(for: doc, columns: 101)
    XCTAssertEqual(odd.leftColumns, odd.rightColumns)
    XCTAssertEqual(odd.leftColumns, 37)
  }

  func testAFittingSegmentIsUnchanged() {
    XCTAssertEqual(
      texts("ABCDEFGHIJ#[align=notch]C#[align=right]abcdefghij", columns: 30, notchWidth: 64),
      ["ABCDEFGHIJ", "C", "abcdefghij"])
  }

  func testUnmarkedLeftAndCentreEndWithEllipsisAndTheRightStartsWithIt() {
    XCTAssertEqual(
      texts("ABCDEFGHIJ#[align=notch]C#[align=right]abcdefghij", columns: 20, notchWidth: 64),
      ["ABCDE…", "C", "…fghij"])
    XCTAssertEqual(
      texts(
        "L#[align=notch]\(String(repeating: "C", count: 20))#[align=right]R",
        columns: 40, notchWidth: 80)[1],
      "CCCCC…")
  }

  /// The last shrink span takes the ellipsis. An earlier shrink, and the text
  /// after the cut, stay at full width.
  func testTheLastShrinkIsCutInsteadOfTheSegmentEdge() {
    XCTAssertEqual(
      texts("KEEP #[shrink]FIRST#[noshrink] #[shrink]SECONDSECOND#[noshrink] TAIL", columns: 24)
        .joined(),
      "KEEP FIRST SECONDS… TAIL")
  }

  /// A marked right segment cuts its last shrink, so the tail stays. The
  /// leading ellipsis is only the fallback once that span is down to one cell.
  func testARightShrinkKeepsTheTailUntilItIsExhausted() {
    XCTAssertEqual(
      texts("#[align=right]HEAD #[shrink]CUTCUTCUTCUT#[noshrink] TAIL", columns: 20).joined(),
      "HEAD CUTCUTCUT… TAIL")
    XCTAssertEqual(
      texts("#[align=right]#[shrink]AB#[noshrink] 1234567890", columns: 10).joined(),
      "…234567890")
  }

  /// Point boxes, not the column grid. Both outer edges and both notch gaps
  /// are the configured padding, and a wider screen widens the sides only.
  func testPointSegmentsKeepEqualPaddingAndAFixedNotch() {
    let cell: CGFloat = 8
    let edge: CGFloat = 13
    let margin: CGFloat = 4
    let notch: CGFloat = 185
    func makeSegments(width: CGFloat, centre: Bool) -> StatusBarSegments {
      StatusBarSegments.make(
        barWidth: width, cellWidth: cell, edgePadding: edge, notchMargin: margin,
        notchWidth: notch, gutterColumns: 2, hasLeft: true, hasRight: true,
        hasNotch: centre, centreContentColumns: 40,
        physicalNotch: nil, minimumLaneColumns: 8)
    }
    var previous = makeSegments(width: 800, centre: true)
    for width in [800, 1200, 1728, 1920] as [CGFloat] {
      let made = makeSegments(width: width, centre: true)
      XCTAssertEqual(made.notch.width, notch)
      XCTAssertEqual(made.notch.midX, width / 2, accuracy: 0.001)
      XCTAssertEqual(made.left.minX, edge, accuracy: 0.001)
      XCTAssertEqual(made.left.maxX, made.notch.minX - margin, accuracy: 0.001)
      XCTAssertEqual(made.right.minX, made.notch.maxX + margin, accuracy: 0.001)
      XCTAssertEqual(made.right.maxX, width - edge, accuracy: 0.001)
      XCTAssertEqual(made.left.width, made.right.width, accuracy: 0.001)
      XCTAssertEqual(made.centre.minX - made.notch.minX, CGFloat(2) * cell, accuracy: 0.001)
      XCTAssertEqual(
        made.centre.minX - made.notch.minX, made.notch.maxX - made.centre.maxX, accuracy: 0.001)
      XCTAssertEqual(made.leftColumns, made.rightColumns)
      if width > previous.barWidth {
        XCTAssertGreaterThan(made.left.width, previous.left.width)
        XCTAssertEqual(made.notch.width, previous.notch.width)
      }
      previous = made
    }
    let split = makeSegments(width: 1000, centre: false)
    XCTAssertTrue(split.notch.isEmpty)
    XCTAssertEqual(split.left.minX, edge, accuracy: 0.001)
    XCTAssertEqual(split.right.maxX, 1000 - edge, accuracy: 0.001)
    XCTAssertEqual(split.left.width, split.right.width, accuracy: 0.001)
    let onlyLeft = StatusBarSegments.make(
      barWidth: 1000, cellWidth: cell, edgePadding: edge, notchMargin: margin,
      notchWidth: notch, gutterColumns: 2, hasLeft: true, hasRight: false,
      hasNotch: false, centreContentColumns: 0,
      physicalNotch: nil, minimumLaneColumns: 8)
    XCTAssertEqual(onlyLeft.left.minX, edge, accuracy: 0.001)
    XCTAssertEqual(onlyLeft.left.maxX, 1000 - edge, accuracy: 0.001)
    XCTAssertEqual(onlyLeft.rightColumns, 0)
    let physical = CGRect(x: 771, y: 0, width: 185, height: 32)
    let notched = StatusBarSegments.make(
      barWidth: 1728, cellWidth: cell, edgePadding: edge, notchMargin: margin,
      notchWidth: notch, gutterColumns: 2, hasLeft: true, hasRight: true,
      hasNotch: true, centreContentColumns: 12,
      physicalNotch: physical, minimumLaneColumns: 8)
    XCTAssertEqual(notched.left.maxX, physical.minX - margin, accuracy: 0.001)
    XCTAssertEqual(notched.right.minX, physical.maxX + margin, accuracy: 0.001)
    XCTAssertEqual(notched.left.minX, edge, accuracy: 0.001)
    XCTAssertEqual(notched.right.maxX, 1728 - edge, accuracy: 0.001)
    XCTAssertEqual(notched.centreColumns, 0)
    XCTAssertFalse(notched.drawsRecess)
  }

  func testAModePillIsNeverCut() {
    let fitted = texts("#[pill]NORMAL#[nopill] ABCDEFGHIJ", columns: 8).joined()
    XCTAssertTrue(fitted.contains("NORMAL"), fitted)
    XCTAssertTrue(fitted.hasSuffix("…"), fitted)
  }
}

import CoreGraphics
import FlashCore
import XCTest

@testable import flash

final class ScrollerChromeParkingTests: XCTestCase {
  func testNonScrollableChromeClassificationCoversChromeRolesAndTopBand() {
    let window = CGRect(x: 0, y: 0, width: 1200, height: 800)

    let chromeFlagged = JumpTarget(
      id: "btn", frame: CGRect(x: 100, y: 400, width: 40, height: 24),
      role: "AXButton", isWindowChrome: true, providerID: "ax")
    XCTAssertTrue(
      NormalModeDispatcher.isNonScrollableChrome(target: chromeFlagged, windowFrame: window))

    let tabButton = JumpTarget(
      id: "tab", frame: CGRect(x: 100, y: 500, width: 120, height: 28),
      role: "AXTabButton", providerID: "ax")
    XCTAssertTrue(
      NormalModeDispatcher.isNonScrollableChrome(target: tabButton, windowFrame: window))

    let toolbar = JumpTarget(
      id: "tb", frame: CGRect(x: 10, y: 500, width: 800, height: 36),
      role: "AXToolbar", providerID: "ax")
    XCTAssertTrue(
      NormalModeDispatcher.isNonScrollableChrome(target: toolbar, windowFrame: window))

    // Top 88pt band in NSScreen coordinates (near maxY = 800).
    let headerButton = JumpTarget(
      id: "hdr", frame: CGRect(x: 50, y: 740, width: 80, height: 24),
      role: "AXButton", providerID: "ax")
    XCTAssertTrue(
      NormalModeDispatcher.isNonScrollableChrome(target: headerButton, windowFrame: window))

    // Regular content link below top chrome band is not chrome.
    let contentLink = JumpTarget(
      id: "link", frame: CGRect(x: 200, y: 400, width: 140, height: 20),
      role: "AXLink", providerID: "ax")
    XCTAssertFalse(
      NormalModeDispatcher.isNonScrollableChrome(target: contentLink, windowFrame: window))
  }

  func testChromeParkedPointerDetectsStationaryVsUserMovedMouse() {
    let parked = NormalModeDispatcher.ChromeParkedPointer(
      point: CGPoint(x: 320, y: 760), pid: 77)
    XCTAssertTrue(parked.isStillParked(at: CGPoint(x: 320, y: 760), pid: 77))
    XCTAssertTrue(parked.isStillParked(at: CGPoint(x: 324, y: 757), pid: 77))
    XCTAssertFalse(parked.isStillParked(at: CGPoint(x: 340, y: 760), pid: 77))
    XCTAssertFalse(parked.isStillParked(at: CGPoint(x: 320, y: 760), pid: 88))
  }

  func testLineScrollPointRedirectsToolbarParkedPointerToScrollableViewport() throws {
    let window = CGRect(x: 0, y: 0, width: 1200, height: 800)
    let inner = window.insetBy(dx: 4, dy: 4)
    let contentScroll = CGRect(x: 240, y: 0, width: 960, height: 710)
    let clippedScroll = contentScroll.intersection(inner)
    let toolbarPoint = CGPoint(x: 300, y: 760)
    let contentPoint = CGPoint(x: 400, y: 500)
    let parked = NormalModeDispatcher.ChromeParkedPointer(point: toolbarPoint, pid: 42)

    // Pointer inside scrollable content returns nil (scroll at cursor).
    XCTAssertNil(
      NormalModeDispatcher.lineScrollPoint(
        pointer: contentPoint, window: window, scrollArea: contentScroll))

    // Pointer resting in the top chrome band above contentScroll redirects even without parking.
    XCTAssertEqual(
      NormalModeDispatcher.lineScrollPoint(
        pointer: toolbarPoint, window: window, scrollArea: contentScroll),
      CGPoint(x: clippedScroll.midX, y: clippedScroll.midY))

    // With toolbar parking, wheel routes to focusRegion.scrollFrame center!
    XCTAssertEqual(
      NormalModeDispatcher.lineScrollPoint(
        pointer: toolbarPoint,
        window: window,
        scrollArea: contentScroll,
        parkedInChrome: parked,
        pid: 42),
      CGPoint(x: clippedScroll.midX, y: clippedScroll.midY))

    // Without focusRegion.scrollFrame, falls back to largestViewport center.
    let largest = CGRect(x: 260, y: 20, width: 920, height: 680)
    XCTAssertEqual(
      NormalModeDispatcher.lineScrollPoint(
        pointer: toolbarPoint,
        window: window,
        scrollArea: nil,
        parkedInChrome: parked,
        pid: 42,
        largestViewport: largest),
      CGPoint(x: largest.midX, y: largest.midY))

    // Without either scroll area, falls back below the top chrome band inside the window.
    let fallback = try XCTUnwrap(
      NormalModeDispatcher.lineScrollPoint(
        pointer: toolbarPoint,
        window: window,
        scrollArea: nil,
        parkedInChrome: parked,
        pid: 42,
        largestViewport: nil))
    XCTAssertLessThan(fallback.y, window.maxY - NormalModeDispatcher.topChromeBandHeight)

    // If user moved mouse away from parked spot into content, return nil (use live pointer).
    XCTAssertNil(
      NormalModeDispatcher.lineScrollPoint(
        pointer: contentPoint,
        window: window,
        scrollArea: contentScroll,
        parkedInChrome: parked,
        pid: 42))
  }

  func testScrollablePaneCandidateAcceptsAriaLandmarksSplitPanesAndScrollableGroups() {
    let bigFrame = CGRect(x: 0, y: 0, width: 400, height: 600)
    let tinyFrame = CGRect(x: 0, y: 0, width: 120, height: 600)

    for subrole in [
      "AXLandmarkNavigation", "AXLandmarkMain", "AXLandmarkComplementary", "AXLandmarkRegion",
    ] {
      XCTAssertTrue(
        NormalModeDispatcher.isScrollablePaneCandidate(
          .init(
            role: "AXGroup", subrole: subrole, parentRole: "AXWebArea",
            hasScrollBar: false, frame: bigFrame, hidden: false)),
        subrole)
    }

    // Too small (< 150pt) is rejected.
    XCTAssertFalse(
      NormalModeDispatcher.isScrollablePaneCandidate(
        .init(
          role: "AXGroup", subrole: "AXLandmarkNavigation", parentRole: "AXWebArea",
          hasScrollBar: false, frame: tinyFrame, hidden: false)))

    // Direct child of AXSplitGroup is accepted (except AXSplitter).
    XCTAssertTrue(
      NormalModeDispatcher.isScrollablePaneCandidate(
        .init(
          role: "AXGroup", subrole: nil, parentRole: "AXSplitGroup",
          hasScrollBar: false, frame: bigFrame, hidden: false)))
    XCTAssertFalse(
      NormalModeDispatcher.isScrollablePaneCandidate(
        .init(
          role: "AXSplitter", subrole: nil, parentRole: "AXSplitGroup",
          hasScrollBar: false, frame: bigFrame, hidden: false)))

    // Scrollable AXGroup (>= 150x150) with scrollbar is accepted; without scrollbar rejected.
    XCTAssertTrue(
      NormalModeDispatcher.isScrollablePaneCandidate(
        .init(
          role: "AXGroup", subrole: nil, parentRole: "AXGroup",
          hasScrollBar: true, frame: bigFrame, hidden: false)))
    XCTAssertFalse(
      NormalModeDispatcher.isScrollablePaneCandidate(
        .init(
          role: "AXGroup", subrole: nil, parentRole: "AXGroup",
          hasScrollBar: false, frame: bigFrame, hidden: false)))

    // Ancestor scroll-frame qualification matches the same rules.
    XCTAssertTrue(
      NormalModeDispatcher.ancestorQualifiesAsScrollFrame(
        role: "AXGroup", subrole: "AXLandmarkMain", parentRole: "AXWebArea",
        hasScrollBar: false, frame: bigFrame))
    XCTAssertTrue(
      NormalModeDispatcher.ancestorQualifiesAsScrollFrame(
        role: "AXGroup", subrole: nil, parentRole: "AXGroup",
        hasScrollBar: true, frame: bigFrame))
    XCTAssertFalse(
      NormalModeDispatcher.ancestorQualifiesAsScrollFrame(
        role: "AXGroup", subrole: nil, parentRole: "AXGroup",
        hasScrollBar: false, frame: bigFrame))
  }

  func testDeduplicateFramesAndDirectionalPaneSelection() {
    let sidebar = CGRect(x: 0, y: 0, width: 280, height: 800)
    let sidebarWrapper = CGRect(x: 2, y: 2, width: 276, height: 796)
    let main = CGRect(x: 280, y: 0, width: 700, height: 800)
    let thread = CGRect(x: 980, y: 0, width: 320, height: 800)

    let kept = NormalModeDispatcher.deduplicateFrames([sidebar, sidebarWrapper, main, thread])
    XCTAssertEqual(kept, [0, 2, 3])

    let panes = kept.map { [sidebar, sidebarWrapper, main, thread][$0] }
    XCTAssertEqual(
      NormalModeDispatcher.containingPaneIndex(for: CGPoint(x: 120, y: 400), in: panes), 0)
    XCTAssertEqual(
      NormalModeDispatcher.directionalPaneIndex(direction: .right, from: 0, panes: panes), 1)
    XCTAssertEqual(
      NormalModeDispatcher.directionalPaneIndex(direction: .right, from: 1, panes: panes), 2)
    XCTAssertNil(
      NormalModeDispatcher.directionalPaneIndex(direction: .right, from: 2, panes: panes))
    XCTAssertEqual(
      NormalModeDispatcher.directionalPaneIndex(direction: .left, from: 2, panes: panes), 1)
    XCTAssertEqual(
      NormalModeDispatcher.directionalPaneIndex(direction: .left, from: 1, panes: panes), 0)
    XCTAssertNil(
      NormalModeDispatcher.directionalPaneIndex(direction: .left, from: 0, panes: panes))
  }
}

import CoreGraphics
import FlashCore
import XCTest

@testable import flash

final class HintWindowSnapshotTests: XCTestCase {
  func testMovedWindowKeepsItsIdentityAndUsesPrimaryHeight() throws {
    let original = try XCTUnwrap(
      HintWindowSnapshot.resolve(
        [entry(8, x: 40, y: 200, primaryHeight: 900)], pid: 42))
    let moved = try XCTUnwrap(
      HintWindowSnapshot.resolve(
        [entry(8, x: -300, y: 300, primaryHeight: 900)], pid: 42))
    XCTAssertEqual(original.number, moved.number)
    XCTAssertEqual(original.frame, CGRect(x: 40, y: 400, width: 600, height: 300))
    XCTAssertEqual(moved.frame, CGRect(x: -300, y: 300, width: 600, height: 300))
  }

  func testReplacementWindowAtIdenticalCoordinatesHasADifferentIdentity() throws {
    let original = try XCTUnwrap(
      HintWindowSnapshot.resolve(
        [entry(8, primaryHeight: 900)], pid: 42))
    let replacement = try XCTUnwrap(
      HintWindowSnapshot.resolve(
        [entry(9, primaryHeight: 900), entry(8, primaryHeight: 900)], pid: 42))
    XCTAssertEqual(original.frame, replacement.frame)
    XCTAssertNotEqual(original.number, replacement.number)
    XCTAssertNil(HintWindowSnapshot.resolve([], pid: 42))
  }

  private func entry(
    _ number: CGWindowID, x: CGFloat = 40, y: CGFloat = 200, primaryHeight: CGFloat
  ) -> WindowSnapshot.Entry {
    let ns = ScreenRect<AXSpace>(CGRect(x: x, y: y, width: 600, height: 300))
      .toNS(primaryHeight: primaryHeight).cgRect
    return WindowSnapshot.Entry(pid: 42, layer: 0, nsBounds: ns, windowNumber: number)
  }

  func testCapturedStatusWindowFollowsItsIDWhenSiblingItemsReorder() throws {
    let selected = try XCTUnwrap(
      HintWindowSnapshot.resolve(
        [entry(9, x: 100, primaryHeight: 900), entry(8, x: 250, primaryHeight: 900)],
        pid: 42, windowNumber: 8))
    XCTAssertEqual(selected.number, 8)
    XCTAssertEqual(selected.frame.minX, 250)
    XCTAssertNil(
      HintWindowSnapshot.resolve(
        [entry(9, x: 250, primaryHeight: 900)], pid: 42, windowNumber: 8))
    XCTAssertNil(
      HintWindowSnapshot.resolve(
        [entry(8, x: 250, primaryHeight: 900)], pid: 99, windowNumber: 8))
  }
}

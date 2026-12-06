import CoreGraphics
import XCTest

@testable import flash

final class WindowAutomationTests: XCTestCase {
  func testDirectionalFocusPrefersAlignedWindowOverCloserDiagonal() {
    let windows = [
      WindowFocusCandidate(id: 1, frame: CGRect(x: 500, y: 400, width: 200, height: 200)),
      WindowFocusCandidate(id: 2, frame: CGRect(x: 260, y: 420, width: 180, height: 160)),
      WindowFocusCandidate(id: 3, frame: CGRect(x: 450, y: 150, width: 100, height: 100)),
    ]
    XCTAssertEqual(WindowFocusPlanner.nearest(.left, from: 1, in: windows), 2)
    XCTAssertEqual(WindowFocusPlanner.nearest(.down, from: 1, in: windows), 3)
  }

  func testDirectionalFocusRejectsSameWindowAndWrongSide() {
    let windows = [
      WindowFocusCandidate(id: 1, frame: CGRect(x: 500, y: 400, width: 200, height: 200)),
      WindowFocusCandidate(id: 2, frame: CGRect(x: 800, y: 400, width: 200, height: 200)),
    ]
    XCTAssertNil(WindowFocusPlanner.nearest(.left, from: 1, in: windows))
    XCTAssertEqual(WindowFocusPlanner.nearest(.right, from: 1, in: windows), 2)
  }

  func testWindowRuleMatchesBundleAppTitleRoleAndSubrole() {
    let all = WindowRule(
      bundleID: "com.example.Editor", titleContains: nil,
      move: MoveWindowParams(layout: .position(.leftHalf), screen: 0))
    let titled = WindowRule(
      bundleID: "com.example.Editor", titleContains: "notes",
      move: MoveWindowParams(layout: .position(.rightHalf), screen: 0))
    let byAppAndSubrole = WindowRule(
      app: "Finder", role: "AXWindow", subrole: "AXDialog", floats: true)

    XCTAssertTrue(all.matches(bundleID: "com.example.Editor", title: "Anything"))
    XCTAssertFalse(all.matches(bundleID: "com.example.Other", title: "Anything"))
    XCTAssertTrue(titled.matches(bundleID: "com.example.Editor", title: "Meeting Notes"))
    XCTAssertFalse(titled.matches(bundleID: "com.example.Editor", title: "Inbox"))
    XCTAssertTrue(
      byAppAndSubrole.matches(
        bundleID: "com.apple.finder", appName: "finder", title: "Info", role: "AXWindow",
        subrole: "AXDialog"))
    XCTAssertFalse(
      byAppAndSubrole.matches(
        bundleID: "com.apple.finder", appName: "Finder", title: "Info", role: "AXWindow",
        subrole: "AXStandardWindow"))
  }

  func testDirectionalVerbRequiresValidDirection() {
    XCTAssertEqual(
      parseMappingCommand(argv: ["flash", "window", "focus", "--direction=left"])?.command,
      .focusWindow(.direction(.left)))
    XCTAssertEqual(
      parseMappingCommand(argv: ["flash", "window", "focus", "--direction=behind"])?.command,
      .focusWindow(.cycle(.behind)))
    XCTAssertNil(parseMappingCommand(argv: ["flash", "window", "focus"]))
    XCTAssertNil(parseMappingCommand(argv: ["flash", "window", "focus", "--direction=diagonal"]))
  }

  func testAppWindowCycleVerbsTakeNoArguments() {
    XCTAssertEqual(
      parseMappingCommand(argv: ["flash", "window", "next"])?.command, .focusWindow(.app(.next)))
    XCTAssertEqual(
      parseMappingCommand(argv: ["flash", "window", "previous"])?.command,
      .focusWindow(.app(.previous)))
    XCTAssertNil(parseMappingCommand(argv: ["flash", "window", "next", "--direction=left"]))
    XCTAssertNil(
      parseMappingCommand(argv: ["flash", "window", "focus", "--direction=app"]),
      "the app cycle is its own command, not a window focus direction")
  }
}

import CoreGraphics
import FlashCore
import XCTest

@testable import flash

final class CapturedHintContextTests: XCTestCase {
  func testOpaqueContextIdentitySurvivesWireDecode() throws {
    var raw = wireTarget
    raw.contextID = "[\"remote\",\"tty\",42,\"$1\",\"@3\",\"%1\"]"
    let target = try XCTUnwrap(PluginWireCodec.target(from: raw, sourceID: "plugin:tmux"))
    XCTAssertEqual(target.contextID, raw.contextID)
    XCTAssertEqual(target.capturedTarget(contextPID: 99).contextID, target.contextID)
    XCTAssertEqual(target.capturedTarget(contextPID: 99).pid, 42)
  }

  func testEmptyContextRejectsTheTarget() {
    var raw = wireTarget
    raw.contextID = ""
    XCTAssertNil(PluginWireCodec.target(from: raw, sourceID: "plugin:tmux"))
  }

  func testUnspecifiedContextRemainsUnspecified() throws {
    let target = try XCTUnwrap(PluginWireCodec.target(from: wireTarget, sourceID: "plugin:tmux"))
    XCTAssertNil(target.contextID)
  }

  func testSamePaneLabelInAnotherBackendCannotReplaceTheCapturedPane() {
    let captured = target(context: "server-a/pane-1")
    XCTAssertNil(
      captured.matchingClickPoint(
        preferred: CGPoint(x: 15, y: 15), among: [target(context: "server-b/pane-1")]))
    XCTAssertNil(
      captured.matchingClickPoint(
        preferred: CGPoint(x: 15, y: 15), among: [target(context: nil)]))
  }

  func testContextDisambiguatesIdenticalLinkLabelsInDifferentPanes() {
    let captured = target(context: "server-a/pane-1")
    XCTAssertEqual(
      captured.matchingClickPoint(
        preferred: CGPoint(x: 15, y: 15),
        among: [target(context: "server-a/pane-2"), target(context: "server-a/pane-1")]),
      CGPoint(x: 15, y: 15))
  }

  private func target(context: String?) -> JumpTarget {
    JumpTarget(
      id: "walk-1", frame: CGRect(x: 10, y: 10, width: 20, height: 20),
      role: "tmux-pane", accessibilityLabel: "%1", contextID: context,
      pid: 42, providerID: "plugin:tmux")
  }

  private var wireTarget: ProtocolV1.HintTarget {
    ProtocolV1.HintTarget(
      id: "walk-1",
      frame: ProtocolV1.Rect(x: 10, y: 10, width: 20, height: 20),
      role: "tmux-pane",
      label: "%1",
      pid: 42)
  }
}

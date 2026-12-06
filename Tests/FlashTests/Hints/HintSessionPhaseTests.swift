import AppKit
import FlashCore
import XCTest

@testable import flash

final class HintSessionPhaseTests: XCTestCase {
  private func hint(_ label: String) -> AssignedHint {
    AssignedHint(
      target: JumpTarget(
        id: label, frame: CGRect(x: 10, y: 10, width: 40, height: 20), role: "AXButton",
        pid: 42, providerID: "test"),
      label: label)
  }

  func testEachPhaseRoutesKeysToExactlyOneInterpreter() {
    var session = HintSession()
    XCTAssertEqual(session.keyRoute, .labels)
    session.phase = .search(.init())
    XCTAssertEqual(session.keyRoute, .search)
    session.phase = .pointer(.init())
    XCTAssertEqual(session.keyRoute, .pointer)
    session.phase = .bigram
    session.bigramQuery = "th"
    XCTAssertEqual(session.keyRoute, .bigram)
    XCTAssertNil(session.search, "entering one phase leaves the others")
    XCTAssertNil(session.anchor)
    let question = HintSession.Confirmation(prompt: "Close?", command: .tabClose, repeatCount: 2)
    session.phase = .confirming(question)
    XCTAssertEqual(session.keyRoute, .confirmation)
    XCTAssertEqual(session.confirmation, question)
    XCTAssertNil(session.pointer)
  }

  func testLabelTypingNeedsHintsWhileTheOtherPhasesOwnInputRegardless() {
    var session = HintSession()
    XCTAssertFalse(session.isActive)
    session.hints = [hint("a")]
    XCTAssertTrue(session.isActive)
    session.hints = []
    for phase: HintSession.Phase in [
      .search(.init()), .pointer(.init()), .bigram,
      .confirming(.init(prompt: "Close?", command: .tabClose)),
    ] {
      session.phase = phase
      XCTAssertTrue(session.isActive)
    }
  }

  func testInsertRoutingNeverOutlivesTheSessionOrWalkThatOwnedTheKeys() {
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.modeStore.dispatch(.startup(advancedEnabled: true))
    delegate.modeStore.dispatch(.enterInsert(.explicitCommand))
    delegate.refreshOverlayInputRouting()
    XCTAssertEqual(delegate.overlay.inputMode, .passive)

    // A discovery walk takes the keys, and gives them back when it ends —
    // whichever path ends it, with no re-render call.
    let token = delegate.activationLifecycle.begin()
    XCTAssertEqual(delegate.overlay.inputMode, .hints)
    delegate.activationLifecycle.complete(token: token)
    XCTAssertEqual(delegate.overlay.inputMode, .passive)

    delegate.hintSession.hints = [hint("a")]
    XCTAssertEqual(delegate.overlay.inputMode, .hints)
    delegate.hintSession = HintSession()
    XCTAssertEqual(delegate.overlay.inputMode, .passive, "a stale .hints swallows every key")
  }

  func testTheCapturePathIsFixedPerSessionAndPushedToTheOverlay() {
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    XCTAssertEqual(HintSession().capture, .tap)

    delegate.hintSession.capture = .keyWindow
    XCTAssertEqual(delegate.overlay.hintSessionCapture, .keyWindow)
    delegate.hintSession = HintSession()
    XCTAssertEqual(delegate.hintSession.capture, .tap, "the next session decides afresh")
    XCTAssertEqual(delegate.overlay.hintSessionCapture, .tap)
  }

  func testOverlayRoutingAndFocusBorderFollowTheSession() {
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    let window = CGRect(x: 100, y: 100, width: 400, height: 300)
    delegate.overlay.setActiveWindowBorder(around: window)
    defer { delegate.overlay.setActiveWindowBorder(around: nil) }

    delegate.hintSession.phase = .search(.init())
    XCTAssertEqual(delegate.overlay.hintKeyRoute, .search)
    XCTAssertNil(
      delegate.overlay.activeWindowBorderFrame,
      "the border never stays up under a hint session, whatever re-renders the overlay")
    var withSublayers: [CALayer] = []
    delegate.overlay.appendActiveWindowBorderLayerIfNeeded(to: &withSublayers)
    XCTAssertTrue(withSublayers.isEmpty)

    delegate.hintSession = HintSession()
    XCTAssertEqual(delegate.overlay.hintKeyRoute, .labels)
  }

  func testBigramCaptureCoversTheQueryAndItsLabels() {
    var session = HintSession()
    XCTAssertFalse(session.isBigramCapture)
    session.phase = .bigram
    XCTAssertTrue(session.isBigramCapture)
    session.phase = .labels(anchor: nil)
    session.bigramQuery = "t"
    XCTAssertTrue(session.isBigramCapture, "the hint labels of the jump still own the keyboard")
    session.bigramQuery = nil
    XCTAssertFalse(session.isBigramCapture)
  }

  func testEscapeStaysInTheJumpWhileAModeChangeOrTheLeaderEndsIt() {
    XCTAssertEqual(BigramCapture.exit(isLeader: false, chord: nil, typed: nil), .stay)
    XCTAssertEqual(BigramCapture.exit(isLeader: true, chord: nil, typed: nil), .leader)
    let insert = MappingCommand.flashCommand(.insertMode)
    XCTAssertEqual(
      BigramCapture.exit(isLeader: false, chord: insert, typed: nil), .mode(insert))
    let scroll = MappingCommand.flashCommand(.scroll(.left))
    XCTAssertEqual(
      BigramCapture.exit(isLeader: false, chord: scroll, typed: insert), .stay,
      "a chord that does not change mode is not read again as a bare key")
    XCTAssertEqual(
      BigramCapture.exit(isLeader: false, chord: nil, typed: insert), .mode(insert))
    XCTAssertFalse(URLCommand.mouseText(.click(.leftClick, modifiers: [])).changesMode)
    XCTAssertTrue(URLCommand.enterCommand(input: "", restoreMode: false).changesMode)
    XCTAssertTrue(URLCommand.terminalMode(name: nil).changesMode)
    XCTAssertTrue(URLCommand.leaveMode.changesMode)
  }

  func testBackspaceOnABigramLabelReturnsToTheQuery() {
    var session = HintSession()
    session.phase = .labels(anchor: nil)
    session.bigramQuery = "t"
    session.hints = [hint("as"), hint("ad")]
    XCTAssertTrue(session.retreatBigram())
    XCTAssertEqual(session.bigramQuery, "")
    XCTAssertTrue(session.hints.isEmpty)
    XCTAssertEqual(session.prefix, "")
    XCTAssertEqual(session.keyRoute, .bigram)
    XCTAssertTrue(session.isActive)

    // Word-start labels opened via Space retreat back to the empty bigram prompt too.
    session.phase = .labels(anchor: nil)
    session.bigramQuery = ""
    session.bigramWordStarts = true
    session.hints = [hint("a"), hint("s")]
    XCTAssertTrue(session.retreatBigram())
    XCTAssertFalse(session.bigramWordStarts)
    XCTAssertEqual(session.bigramQuery, "")
    XCTAssertTrue(session.hints.isEmpty)
    XCTAssertEqual(session.keyRoute, .bigram)

    session.bigramQuery = ""
    session.bigramWordStarts = false
    session.phase = .labels(anchor: nil)
    XCTAssertFalse(session.retreatBigram())
    session.phase = .bigram
    XCTAssertFalse(session.retreatBigram(), "retreat is only from the label phase")
  }
}

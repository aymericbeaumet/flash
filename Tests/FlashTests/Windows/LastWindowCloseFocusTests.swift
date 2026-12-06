import CoreGraphics
import XCTest

@testable import flash

final class LastWindowCloseFocusTests: XCTestCase {
  func testClosingLastWindowInNormalFocusesTopmostVisibleWindowAfterSettle() {
    var tracker = LastWindowCloseFocus()

    let generation = tracker.windowLeftScreen(pid: 100)
    XCTAssertEqual(tracker.phase, .settling(pid: 100, generation: generation))

    // Early pass may still see the closing window fading out of WindowServer.
    XCTAssertEqual(
      tracker.settledWindowCheck(
        pid: 100, generation: generation, hasWindow: true, inNormalMode: true, isFinal: false),
      .none)
    XCTAssertEqual(tracker.phase, .settling(pid: 100, generation: generation))

    // Once WindowServer confirms no window remains, NORMAL focuses the window underneath.
    XCTAssertEqual(
      tracker.settledWindowCheck(
        pid: 100, generation: generation, hasWindow: false, inNormalMode: true, isFinal: true),
      .focusTopmostVisibleWindow(excludingPID: 100))
    XCTAssertEqual(tracker.phase, .idle)
  }

  func testClosingOneOfMultipleWindowsLeavesFocusAlone() {
    var tracker = LastWindowCloseFocus()
    let generation = tracker.windowLeftScreen(pid: 100)

    XCTAssertEqual(
      tracker.settledWindowCheck(
        pid: 100, generation: generation, hasWindow: true, inNormalMode: true, isFinal: false),
      .none)
    XCTAssertEqual(
      tracker.settledWindowCheck(
        pid: 100, generation: generation, hasWindow: true, inNormalMode: true, isFinal: true),
      .none)
    XCTAssertEqual(tracker.phase, .idle)
  }

  func testClosingLastWindowInInsertWaitsUntilNormalEntry() {
    var tracker = LastWindowCloseFocus()
    let generation = tracker.windowLeftScreen(pid: 100)

    // Stay on the windowless app while in INSERT so Cmd-W -> Cmd-Q / Cmd-N keeps targeting it.
    XCTAssertEqual(
      tracker.settledWindowCheck(
        pid: 100, generation: generation, hasWindow: false, inNormalMode: false, isFinal: false),
      .none)
    XCTAssertEqual(tracker.phase, .pendingNormalEntry(pid: 100))

    // Later settle pass for the same generation is ignored once already confirmed windowless.
    XCTAssertEqual(
      tracker.settledWindowCheck(
        pid: 100, generation: generation, hasWindow: false, inNormalMode: false, isFinal: true),
      .none)
    XCTAssertEqual(tracker.phase, .pendingNormalEntry(pid: 100))

    // Entering NORMAL while the same app is still frontmost hands focus underneath.
    XCTAssertEqual(
      tracker.enteredNormal(frontmostPID: 100),
      .focusTopmostVisibleWindow(excludingPID: 100))
    XCTAssertEqual(tracker.phase, .idle)

    // Subsequent NORMAL entries do not fire again.
    XCTAssertEqual(tracker.enteredNormal(frontmostPID: 100), .none)
  }

  func testEnteringNormalBeforeSettleCompletesStillFocusesOnceSettled() {
    var tracker = LastWindowCloseFocus()
    let generation = tracker.windowLeftScreen(pid: 100)

    // User switches from INSERT to NORMAL before the 45 ms settle pass runs.
    XCTAssertEqual(tracker.enteredNormal(frontmostPID: 100), .none)
    XCTAssertEqual(tracker.phase, .settling(pid: 100, generation: generation))

    // The settle pass now observes NORMAL mode and focuses the visible window underneath.
    XCTAssertEqual(
      tracker.settledWindowCheck(
        pid: 100, generation: generation, hasWindow: false, inNormalMode: true, isFinal: false),
      .focusTopmostVisibleWindow(excludingPID: 100))
    XCTAssertEqual(tracker.phase, .idle)
  }

  func testNewWindowOrAppSwitchOrTerminationCancelsPendingRecovery() {
    // New window opened in INSERT (e.g. Cmd-N) cancels recovery.
    var tracker = LastWindowCloseFocus()
    let gen1 = tracker.windowLeftScreen(pid: 100)
    _ = tracker.settledWindowCheck(
      pid: 100, generation: gen1, hasWindow: false, inNormalMode: false, isFinal: false)
    tracker.windowCreated(pid: 100)
    XCTAssertEqual(tracker.phase, .idle)
    XCTAssertEqual(tracker.enteredNormal(frontmostPID: 100), .none)

    // Switching to another app cancels recovery.
    let gen2 = tracker.windowLeftScreen(pid: 100)
    _ = tracker.settledWindowCheck(
      pid: 100, generation: gen2, hasWindow: false, inNormalMode: false, isFinal: false)
    tracker.appActivated(pid: 200)
    XCTAssertEqual(tracker.phase, .idle)

    // Terminating the tracked app cancels recovery.
    let gen3 = tracker.windowLeftScreen(pid: 100)
    _ = tracker.settledWindowCheck(
      pid: 100, generation: gen3, hasWindow: false, inNormalMode: false, isFinal: false)
    tracker.appTerminated(pid: 100)
    XCTAssertEqual(tracker.phase, .idle)

    // Entering NORMAL when a different app is frontmost clears stale pending state.
    let gen4 = tracker.windowLeftScreen(pid: 100)
    _ = tracker.settledWindowCheck(
      pid: 100, generation: gen4, hasWindow: false, inNormalMode: false, isFinal: false)
    XCTAssertEqual(tracker.enteredNormal(frontmostPID: 200), .none)
    XCTAssertEqual(tracker.phase, .idle)

    // Explicit cancel (Space change / session suspend) clears pending state.
    let gen5 = tracker.windowLeftScreen(pid: 100)
    _ = tracker.settledWindowCheck(
      pid: 100, generation: gen5, hasWindow: false, inNormalMode: false, isFinal: false)
    tracker.cancel()
    XCTAssertEqual(tracker.phase, .idle)
  }

  func testStaleGenerationSettleIsIgnored() {
    var tracker = LastWindowCloseFocus()
    let gen1 = tracker.windowLeftScreen(pid: 100)
    tracker.appActivated(pid: 200)
    let gen2 = tracker.windowLeftScreen(pid: 200)

    XCTAssertEqual(
      tracker.settledWindowCheck(
        pid: 100, generation: gen1, hasWindow: false, inNormalMode: true, isFinal: true),
      .none)
    XCTAssertEqual(tracker.phase, .settling(pid: 200, generation: gen2))
  }

  func testHasVisibleWindowIgnoresStatusItemAndDesktopButRespectsLayer0AndModal() {
    let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
    let modalLayer = Int(CGWindowLevelForKey(.modalPanelWindow))
    let desktopLayer = Int(CGWindowLevelForKey(.desktopWindow))

    let nonWindowEntries = [
      WindowSnapshot.Entry(
        pid: 100, layer: statusLayer, nsBounds: CGRect(x: 1800, y: 1120, width: 28, height: 24)),
      WindowSnapshot.Entry(
        pid: 100, layer: desktopLayer, nsBounds: CGRect(x: 0, y: 0, width: 2048, height: 1152)),
      WindowSnapshot.Entry(
        pid: 100, layer: 0, nsBounds: CGRect(x: 100, y: 100, width: 400, height: 300), alpha: 0.0),
    ]
    XCTAssertFalse(LastWindowCloseFocus.hasVisibleWindow(for: 100, in: nonWindowEntries))

    let withLayer0 =
      nonWindowEntries + [
        WindowSnapshot.Entry(
          pid: 100, layer: 0, nsBounds: CGRect(x: 100, y: 100, width: 800, height: 600))
      ]
    XCTAssertTrue(LastWindowCloseFocus.hasVisibleWindow(for: 100, in: withLayer0))

    let withModal =
      nonWindowEntries + [
        WindowSnapshot.Entry(
          pid: 100, layer: modalLayer, nsBounds: CGRect(x: 600, y: 400, width: 420, height: 180))
      ]
    XCTAssertTrue(LastWindowCloseFocus.hasVisibleWindow(for: 100, in: withModal))
  }

  func testTopmostVisibleTargetPIDPicksHighestZOrderRegularApp() {
    let floatingLayer = Int(CGWindowLevelForKey(.floatingWindow))
    let entries = [
      // Flash's own overlay
      WindowSnapshot.Entry(
        pid: 10, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 2048, height: 1152)),
      // Floating non-layer-0 panel
      WindowSnapshot.Entry(
        pid: 200, layer: floatingLayer, nsBounds: CGRect(x: 100, y: 100, width: 300, height: 200)),
      // Transparent layer-0 helper
      WindowSnapshot.Entry(
        pid: 250, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 2048, height: 1122), alpha: 0.0),
      // Background agent (not regular)
      WindowSnapshot.Entry(
        pid: 300, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 500, height: 500)),
      // Excluded (closing) app
      WindowSnapshot.Entry(
        pid: 100, layer: 0, nsBounds: CGRect(x: 500, y: 400, width: 900, height: 500)),
      // Alacritty right underneath
      WindowSnapshot.Entry(
        pid: 683, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 2048, height: 1122)),
      // Firefox below Alacritty
      WindowSnapshot.Entry(
        pid: 700, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 1600, height: 1000)),
    ]

    let regularPIDs: Set<pid_t> = [100, 200, 250, 683, 700]
    let target = LastWindowCloseFocus.topmostVisibleTargetPID(
      in: entries,
      excludingPID: 100,
      selfPID: 10,
      isRegularApp: { regularPIDs.contains($0) })
    XCTAssertEqual(target, 683)

    // Empty Space (no other regular app windows visible) returns nil.
    let emptyTarget = LastWindowCloseFocus.topmostVisibleTargetPID(
      in: Array(entries.prefix(5)),
      excludingPID: 100,
      selfPID: 10,
      isRegularApp: { regularPIDs.contains($0) })
    XCTAssertNil(emptyTarget)
  }
}

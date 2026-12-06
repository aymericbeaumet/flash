import AppKit
import ApplicationServices
import FlashCore
import XCTest

@testable import flash

final class NormalModeWindowBorderTests: XCTestCase {
  private func makeDelegate() -> AppDelegate {
    _ = NSApplication.shared
    let delegate = AppDelegate()
    delegate.registry = SourceRegistry(descriptors: [], runningApplications: [])
    delegate.monitor = AppMonitor(registry: delegate.registry, config: delegate.config)
    delegate.overlay = OverlayPanel()
    return delegate
  }

  /// Off-main AX lookup is the primary path for active-window border updates:
  /// when AX yields a window frame, the border paints it and WindowServer's
  /// `activeWindowBorderFrameReader` is never called.
  func testOffMainAXReadPaintsBorderWithoutWindowServerFallback() {
    let delegate = makeDelegate()
    defer { delegate.overlay.setActiveWindowBorder(around: nil) }

    let expected = CGRect(x: 120, y: 80, width: 900, height: 600)
    let axRanOffMain = expectation(description: "AX read runs off main")
    var fallbackCalls = 0
    delegate.activeWindowBorder.axFrameReader = { pid, _ in
      XCTAssertFalse(Thread.isMainThread, "AX read must run off the main thread")
      XCTAssertEqual(pid, 4242)
      axRanOffMain.fulfill()
      return .frame(expected)
    }
    delegate.activeWindowBorderFrameReader = { _ in
      fallbackCalls += 1
      return CGRect(x: 1, y: 1, width: 10, height: 10)
    }

    delegate.paintActiveWindowBorder(pid: 4242, reason: "source_resolved", read: .nextTurn)
    wait(for: [axRanOffMain], timeout: 5)
    let applied = expectation(description: "border applied on main")
    DispatchQueue.main.async {
      delegate.monitor.geometryQueue.sync {}
      DispatchQueue.main.async { applied.fulfill() }
    }
    wait(for: [applied], timeout: 5)

    XCTAssertEqual(fallbackCalls, 0, "WindowServer fallback must not run when AX succeeds")
    XCTAssertEqual(delegate.overlay.activeWindowBorderFrame, expected)
    XCTAssertEqual(delegate.activeWindowBorder.frames[4242], expected)
    XCTAssertFalse(
      delegate.activeWindowBorder.needsRead(.unlessFresh, of: 4242),
      "AX read marks the cache fresh for the current event epoch")
  }

  /// A hidden app (`kAXHiddenAttribute == true`) clears the border without
  /// touching WindowServer.
  func testOffMainAXHiddenClearsBorderWithoutWindowServerFallback() {
    let delegate = makeDelegate()
    defer { delegate.overlay.setActiveWindowBorder(around: nil) }

    let oldFrame = CGRect(x: 10, y: 20, width: 300, height: 200)
    delegate.overlay.setActiveWindowBorder(around: oldFrame)
    delegate.activeWindowBorder.frames[4242] = oldFrame
    var fallbackCalls = 0
    let axRan = expectation(description: "AX hidden read ran")
    delegate.activeWindowBorder.axFrameReader = { _, _ in
      axRan.fulfill()
      return .hidden
    }
    delegate.activeWindowBorderFrameReader = { _ in
      fallbackCalls += 1
      return oldFrame
    }

    delegate.paintActiveWindowBorder(pid: 4242, reason: "AXApplicationHidden", read: .nextTurn)
    wait(for: [axRan], timeout: 5)
    let applied = expectation(description: "hide applied")
    DispatchQueue.main.async {
      delegate.monitor.geometryQueue.sync {}
      DispatchQueue.main.async { applied.fulfill() }
    }
    wait(for: [applied], timeout: 5)

    XCTAssertEqual(fallbackCalls, 0)
    XCTAssertNil(delegate.overlay.activeWindowBorderFrame)
    XCTAssertNil(delegate.activeWindowBorder.frames[4242])
  }

  /// When AX cannot read a window (e.g. a system surface without AX window
  /// exposure), the completion falls back to `activeWindowBorderFrameReader` on
  /// main.
  func testOffMainAXUnavailableFallsBackToWindowServerOnMain() {
    let delegate = makeDelegate()
    defer { delegate.overlay.setActiveWindowBorder(around: nil) }

    let fallbackFrame = CGRect(x: 50, y: 60, width: 400, height: 300)
    let fallbackRan = expectation(description: "fallback ran on main")
    delegate.activeWindowBorder.axFrameReader = { _, _ in .unavailable }
    delegate.activeWindowBorderFrameReader = { pid in
      XCTAssertTrue(Thread.isMainThread, "WindowServer fallback stays on main")
      XCTAssertEqual(pid, 4242)
      fallbackRan.fulfill()
      return fallbackFrame
    }

    delegate.paintActiveWindowBorder(pid: 4242, reason: "app_activated", read: .nextTurn)
    wait(for: [fallbackRan], timeout: 5)

    XCTAssertEqual(delegate.overlay.activeWindowBorderFrame, fallbackFrame)
    XCTAssertEqual(delegate.activeWindowBorder.frames[4242], fallbackFrame)
  }

  /// If a newer update supersedes an in-flight off-main AX read before it
  /// lands, its completion is dropped without invoking the WindowServer
  /// fallback or painting stale geometry.
  func testSupersededOffMainAXReadDoesNotPaintOrFallBack() {
    let delegate = makeDelegate()
    defer { delegate.overlay.setActiveWindowBorder(around: nil) }

    let enteredAX = DispatchSemaphore(value: 0)
    let releaseAX = DispatchSemaphore(value: 0)
    var fallbackCalls = 0
    delegate.activeWindowBorder.axFrameReader = { _, _ in
      enteredAX.signal()
      releaseAX.wait()
      return .unavailable
    }
    delegate.activeWindowBorderFrameReader = { _ in
      fallbackCalls += 1
      return CGRect(x: 1, y: 2, width: 300, height: 200)
    }

    delegate.paintActiveWindowBorder(pid: 4242, reason: "stale", read: .nextTurn)
    // Drain main so `performAsyncActiveWindowBorderRead` dispatches onto `geometryQueue`.
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    XCTAssertEqual(enteredAX.wait(timeout: .now() + 5), .success)

    // Supersede the read while AX is still running.
    delegate.hideActiveWindowBorder(reason: "superseded")
    releaseAX.signal()

    let drained = expectation(description: "queues drained")
    delegate.monitor.geometryQueue.async {
      DispatchQueue.main.async { drained.fulfill() }
    }
    wait(for: [drained], timeout: 5)

    XCTAssertEqual(fallbackCalls, 0, "superseded read must not run fallback")
    XCTAssertNil(delegate.overlay.activeWindowBorderFrame)
  }

  /// Focus-change AX notifications already read the new window via AX and need
  /// no delayed fan-out; other AX lifecycle notifications collapse to one tail
  /// pass; recovery schedules cap at 250 ms and end as soon as settled.
  func testReconciliationPlanEliminatesRedundantMultiPassFanOut() {
    let focused = AppDelegate.activeWindowBorderReconciliationPlan(
      delaysMs: [45, 150], reason: kAXFocusedWindowChangedNotification as String,
      endsWhenSettled: false)
    XCTAssertEqual(focused.delaysMs, [])

    let mainChanged = AppDelegate.activeWindowBorderReconciliationPlan(
      delaysMs: [45, 150], reason: kAXMainWindowChangedNotification as String,
      endsWhenSettled: false)
    XCTAssertEqual(mainChanged.delaysMs, [])

    let created = AppDelegate.activeWindowBorderReconciliationPlan(
      delaysMs: [45, 150], reason: kAXWindowCreatedNotification as String, endsWhenSettled: false)
    XCTAssertEqual(created.delaysMs, [150])
    XCTAssertTrue(created.endsWhenSettled)

    let destroyed = AppDelegate.activeWindowBorderReconciliationPlan(
      delaysMs: [45, 150], reason: kAXUIElementDestroyedNotification as String,
      endsWhenSettled: false)
    XCTAssertEqual(destroyed.delaysMs, [150])

    let activation = AppDelegate.activeWindowBorderReconciliationPlan(
      delaysMs: [80, 250, 750], reason: "app_activated", endsWhenSettled: true)
    XCTAssertEqual(activation.delaysMs, [80, 250])
    XCTAssertTrue(activation.endsWhenSettled)

    let space = AppDelegate.activeWindowBorderReconciliationPlan(
      delaysMs: [0, 80, 250, 750], reason: "space_changed", endsWhenSettled: false)
    XCTAssertEqual(space.delaysMs, [0, 80, 250])
    XCTAssertTrue(space.endsWhenSettled)
  }

  /// Chained reconciliation arms only the next pass on one `PollDeadline`, and
  /// cancelling or settling clears remaining passes and disarms the deadline.
  func testChainedSettlePassesArmOneDeadlineAtATimeAndCancelCleanly() {
    let delegate = makeDelegate()
    delegate.overlay.overlayConfig.windowBorder = true
    delegate.modeStore.dispatch(.startup(advancedEnabled: true))
    delegate.modeStore.perform = { _, _, _ in }
    defer {
      delegate.cancelActiveWindowBorderReconciliations(reason: "teardown")
      delegate.overlay.setActiveWindowBorder(around: nil)
    }

    delegate.scheduleActiveWindowBorderReconciliation(
      delaysMs: [80, 250, 750], reason: "app_activated", endsWhenSettled: true)
    XCTAssertEqual(delegate.activeWindowBorder.pendingSettlePasses?.remainingDelaysMs, [250])
    XCTAssertEqual(delegate.activeWindowBorder.settleDeadline?.isArmed, true)

    delegate.cancelActiveWindowBorderReconciliations(reason: "test_cancel")
    XCTAssertNil(delegate.activeWindowBorder.pendingSettlePasses)
    XCTAssertEqual(delegate.activeWindowBorder.settleDeadline?.isArmed, false)
  }

  /// Passing pre-captured `windowEntries` to `resolveDiscoveryFrame` computes
  /// the window frame, visible regions and occlusion signature directly from
  /// those entries (including occlusion subtraction and frontmost-layer lag
  /// repair) without a second `WindowSnapshot` read.
  func testResolveDiscoveryFrameReusesPreCapturedWindowEntries() {
    let registry = SourceRegistry(descriptors: [], runningApplications: [])
    let monitor = AppMonitor(registry: registry, config: Config.default)
    let terminalPID: pid_t = 55_123
    let windowFrame = CGRect(x: 100, y: 120, width: 1_000, height: 700)
    let occluderFrame = CGRect(x: 100, y: 120, width: 200, height: 700)
    let entries = [
      WindowSnapshot.Entry(pid: getpid(), layer: 100, nsBounds: windowFrame),
      WindowSnapshot.Entry(pid: 77_001, layer: 3, nsBounds: occluderFrame),
      WindowSnapshot.Entry(pid: terminalPID, layer: 0, nsBounds: windowFrame),
    ]
    let context = AppContext(
      bundleIdentifier: "org.alacritty",
      processID: terminalPID,
      runningApp: NSRunningApplication.current,
      frontWindowFrame: windowFrame,
      allScreensFrame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
      displays: [
        AppContext.Display(frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080), scale: 2)
      ],
      walkRoot: .elementsInFrame)

    let resolved = monitor.resolveDiscoveryFrame(
      for: context, primaryH: 1_080, windowEntries: entries, frontmostPID: terminalPID)

    XCTAssertEqual(resolved.providerContext.frontWindowFrame, windowFrame)
    XCTAssertEqual(
      resolved.visibleRegions,
      [CGRect(x: 300, y: 120, width: 800, height: 700)],
      "ignores Flash's own pid and subtracts the floating occluder from pre-captured entries")
    XCTAssertEqual(resolved.occlusion?.frame, windowFrame)
    XCTAssertEqual(resolved.occlusion?.fragments, [CGRect(x: 300, y: 120, width: 800, height: 700)])
  }

  /// The reveal probe band tracks the measured main-display status bar height
  /// plus 2 pt margin so browser tab strips sitting just below a 24 pt bar do
  /// not trigger the 12.5 Hz reveal probe, while a 37 pt notched bar still
  /// covers its entire height.
  func testMenuBarRevealBandUsesMeasuredStatusBarHeightPlusMargin() {
    let mainBounds = CGRect(x: 0, y: 0, width: 1_920, height: 1_080)

    // 24 pt external / non-notched bar -> band is [0, 26].
    XCTAssertTrue(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 500, y: 0), mainBounds: mainBounds, bandHeight: 24))
    XCTAssertTrue(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 500, y: 24), mainBounds: mainBounds, bandHeight: 24))
    XCTAssertTrue(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 500, y: 26), mainBounds: mainBounds, bandHeight: 24))
    XCTAssertFalse(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 500, y: 27), mainBounds: mainBounds, bandHeight: 24),
      "pointer below 24 + 2 pt is in app chrome / browser tabs, not the menu bar")
    XCTAssertFalse(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 500, y: 35), mainBounds: mainBounds, bandHeight: 24))

    // 37 pt notched MacBook Pro bar -> band is [0, 39].
    XCTAssertTrue(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 500, y: 37), mainBounds: mainBounds, bandHeight: 37))
    XCTAssertTrue(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 500, y: 39), mainBounds: mainBounds, bandHeight: 37))
    XCTAssertFalse(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 500, y: 40), mainBounds: mainBounds, bandHeight: 37))

    // Pointer on a display stacked above main (negative Y) or outside X bounds is excluded.
    XCTAssertFalse(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 500, y: -10), mainBounds: mainBounds, bandHeight: 24))
    XCTAssertFalse(
      OverlayPanel.pointerIsInMenuBarBand(
        pointer: CGPoint(x: 2_100, y: 5), mainBounds: mainBounds, bandHeight: 24))

    // Measured band height comes from ScreenSnapshot's main display statusBarHeight.
    let snapshot = OverlayPanel.makeScreenSnapshot(
      screens: [
        (
          scale: 2, frame: mainBounds,
          visibleFrame: CGRect(x: 0, y: 0, width: 1_920, height: 1_056), notch: nil
        )
      ],
      nativeStatusBarFallbackHeight: 24,
      nativeMenuBarHeights: [(screenFrame: mainBounds, height: 24)])
    XCTAssertEqual(OverlayPanel.mainDisplayMenuBarBandHeight(snapshot: snapshot), 24)
  }
}

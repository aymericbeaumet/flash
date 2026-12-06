import ApplicationServices
import XCTest

@testable import flash

final class AXEventBatchingTests: XCTestCase {
  func testObserverTeardownRevokesAlreadyQueuedEvents() throws {
    let monitor = AppMonitor(
      registry: SourceRegistry(descriptors: [], runningApplications: []), config: .default)
    let pid = getpid()
    var observer: AXObserver?
    XCTAssertEqual(AXObserverCreate(pid, AppMonitor.observerCallback, &observer), .success)
    let context = AppMonitor.ObserverContext(monitor: monitor, pid: pid, bundleIdentifier: nil)
    monitor.observers[pid] = AppMonitor.ObserverEntry(
      observer: try XCTUnwrap(observer), appElement: AXUIElementCreateApplication(pid),
      context: context, notifications: [])
    monitor.enqueueAXEvent(
      AppMonitor.PendingAXEvent(
        context: context, notification: "AXLayoutChanged",
        observedElementIsFocusedWindow: false, observedWindow: nil))

    monitor.teardownAllObservers()
    // A callback that had already started may enqueue after source removal.
    monitor.enqueueAXEvent(
      AppMonitor.PendingAXEvent(
        context: context, notification: "AXLayoutChanged",
        observedElementIsFocusedWindow: false, observedWindow: nil))
    monitor.drainAXEvents()

    XCTAssertNil(
      monitor.structuralDirtyTokens[pid], "a queued callback from a removed observer is obsolete")
    XCTAssertNil(monitor.churnDirtyTokens[pid])
    XCTAssertFalse(monitor.modelScheduler.hasRefresh(pid: pid))
  }

  /// Observer callbacks arrive on a background thread; every structural event
  /// still bumps the pid's structural dirty token exactly once, in order, on main.
  func testEnqueuedEventsDrainOnMainAndBumpDirtyTokens() {
    let registry = SourceRegistry(descriptors: [], runningApplications: [])
    let monitor = AppMonitor(registry: registry, config: .default)
    let pid: pid_t = 4242
    let context = AppMonitor.ObserverContext(monitor: monitor, pid: pid, bundleIdentifier: nil)
    let drained = expectation(description: "batch drained on main")

    DispatchQueue.global().async {
      for _ in 0..<3 {
        monitor.enqueueAXEvent(
          AppMonitor.PendingAXEvent(
            context: context, notification: "AXLayoutChanged",
            observedElementIsFocusedWindow: false, observedWindow: nil))
      }
      // Ordered behind the single drain the first enqueue armed.
      DispatchQueue.main.async { drained.fulfill() }
    }

    wait(for: [drained], timeout: 2)
    XCTAssertEqual(monitor.structuralDirtyTokens[pid], 3)
    XCTAssertNil(monitor.churnDirtyTokens[pid])
  }

  func testSecondBurstArmsANewDrain() {
    let registry = SourceRegistry(descriptors: [], runningApplications: [])
    let monitor = AppMonitor(registry: registry, config: .default)
    let pid: pid_t = 4243
    let context = AppMonitor.ObserverContext(monitor: monitor, pid: pid, bundleIdentifier: nil)
    for round in 1...2 {
      let drained = expectation(description: "round \(round)")
      DispatchQueue.global().async {
        monitor.enqueueAXEvent(
          AppMonitor.PendingAXEvent(
            context: context, notification: "AXValueChanged",
            observedElementIsFocusedWindow: false, observedWindow: nil))
        DispatchQueue.main.async { drained.fulfill() }
      }
      wait(for: [drained], timeout: 2)
      XCTAssertEqual(monitor.churnDirtyTokens[pid], UInt64(round))
      XCTAssertNil(
        monitor.structuralDirtyTokens[pid],
        "value/title churn must not bump the structural dirty token")
    }
  }

  /// Destroying a random DOM node during an AX storm must not re-resolve the
  /// focused window on `observerQueue`; only the focused window's own
  /// destruction (and explicit window lifecycle events) should.
  func testNotificationMayChangeObservedWindowGatesDestroyedOnFocusedWindow() {
    XCTAssertTrue(
      AppMonitor.notificationMayChangeObservedWindow(
        kAXFocusedWindowChangedNotification, observedElementIsFocusedWindow: false))
    XCTAssertTrue(
      AppMonitor.notificationMayChangeObservedWindow(
        kAXMainWindowChangedNotification, observedElementIsFocusedWindow: false))
    XCTAssertTrue(
      AppMonitor.notificationMayChangeObservedWindow(
        kAXWindowCreatedNotification, observedElementIsFocusedWindow: false))
    XCTAssertTrue(
      AppMonitor.notificationMayChangeObservedWindow(
        kAXWindowMiniaturizedNotification, observedElementIsFocusedWindow: false))
    XCTAssertTrue(
      AppMonitor.notificationMayChangeObservedWindow(
        kAXWindowDeminiaturizedNotification, observedElementIsFocusedWindow: false))
    XCTAssertTrue(
      AppMonitor.notificationMayChangeObservedWindow(
        kAXUIElementDestroyedNotification, observedElementIsFocusedWindow: true))
    XCTAssertFalse(
      AppMonitor.notificationMayChangeObservedWindow(
        kAXUIElementDestroyedNotification, observedElementIsFocusedWindow: false))
    XCTAssertFalse(
      AppMonitor.notificationMayChangeObservedWindow(
        kAXValueChangedNotification, observedElementIsFocusedWindow: false))
  }

  /// Tearing down an observer cancels any pending registration retry for that
  /// pid on the shared scheduler.
  func testObserverTeardownUnregistersRegistrationRetry() throws {
    let scheduler = PollScheduler()
    let monitor = AppMonitor(
      registry: SourceRegistry(descriptors: [], runningApplications: []), config: .default,
      pollScheduler: scheduler)
    let pid = getpid()
    let retryID = "core:ax_observer_retry:\(pid)"
    var observer: AXObserver?
    XCTAssertEqual(AXObserverCreate(pid, AppMonitor.observerCallback, &observer), .success)
    let context = AppMonitor.ObserverContext(monitor: monitor, pid: pid, bundleIdentifier: nil)
    monitor.observers[pid] = AppMonitor.ObserverEntry(
      observer: try XCTUnwrap(observer), appElement: AXUIElementCreateApplication(pid),
      context: context, notifications: [])

    scheduler.scheduleOnce(retryID, afterMs: 60_000, priority: .normal, on: monitor.observerQueue) {
    }
    let before = expectation(description: "retry registered")
    scheduler.registeredIDs { ids in
      XCTAssertTrue(ids.contains(retryID))
      before.fulfill()
    }
    wait(for: [before], timeout: 2)

    monitor.teardownAllObservers()
    monitor.observerQueue.sync {}

    let after = expectation(description: "retry unregistered")
    scheduler.registeredIDs { ids in
      XCTAssertFalse(ids.contains(retryID))
      after.fulfill()
    }
    wait(for: [after], timeout: 2)
  }

  /// Entering an AX event storm arms a 1 s settle wake on the shared scheduler.
  /// Once the app goes quiet, the settle wake exits suppression and schedules
  /// a fresh model refresh instead of leaving the pid suppressed forever.
  func testAXEventStormSettleWakeExitsSuppressionAndSchedulesRefresh() {
    let scheduler = PollScheduler()
    let monitor = AppMonitor(
      registry: SourceRegistry(descriptors: [], runningApplications: []), config: .default,
      pollScheduler: scheduler)
    defer { monitor.cancelAllRefreshWork() }
    let pid: pid_t = 4244
    let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    monitor.axEventStormWindowStart = start

    for _ in 0..<AppMonitor.axEventStormCountThreshold {
      _ = monitor.noteAXEventForStormDetection(
        pid: pid, notification: kAXLayoutChangedNotification as String,
        now: DispatchTime(uptimeNanoseconds: start.uptimeNanoseconds + 50_000_000))
    }
    XCTAssertTrue(monitor.axEventStormingPIDs.contains(pid))
    let settleID = AppMonitor.axEventStormSettleClientID(pid: pid)
    let armed = expectation(description: "storm settle wake armed")
    scheduler.registeredIDs { ids in
      XCTAssertTrue(ids.contains(settleID))
      armed.fulfill()
    }
    wait(for: [armed], timeout: 2)

    // First settle flush after the initial stormy window clears the burst
    // counter; if the burst rate exceeded threshold across the window, it
    // stays suppressed for one quiet window and re-arms.
    let afterFirst = DispatchTime(
      uptimeNanoseconds: start.uptimeNanoseconds
        + UInt64(AppMonitor.axEventStormWindowMs) * 1_000_000)
    monitor.settleAXEventStorm(for: pid, now: afterFirst)
    if monitor.axEventStormingPIDs.contains(pid) {
      let afterQuiet = DispatchTime(
        uptimeNanoseconds: afterFirst.uptimeNanoseconds
          + UInt64(AppMonitor.axEventStormWindowMs) * 1_000_000)
      monitor.settleAXEventStorm(for: pid, now: afterQuiet)
    }

    XCTAssertFalse(monitor.axEventStormingPIDs.contains(pid), "quiet window must clear storm")
    XCTAssertTrue(
      monitor.modelScheduler.hasRefresh(pid: pid),
      "exiting storm suppression must schedule a fresh model walk")
  }

  func testAXEventStormExitsOnShortQuietSettleWithoutWaitingFullWindow() {
    let scheduler = PollScheduler()
    let monitor = AppMonitor(
      registry: SourceRegistry(descriptors: [], runningApplications: []), config: .default,
      pollScheduler: scheduler)
    defer { monitor.cancelAllRefreshWork() }
    let pid: pid_t = 4245
    let start = DispatchTime(uptimeNanoseconds: 20_000_000_000)
    monitor.axEventStormWindowStart = start

    let burstAt = DispatchTime(uptimeNanoseconds: start.uptimeNanoseconds + 20_000_000)
    for _ in 0..<AppMonitor.axEventStormCountThreshold {
      _ = monitor.noteAXEventForStormDetection(
        pid: pid, notification: kAXLayoutChangedNotification as String, now: burstAt)
    }
    XCTAssertTrue(monitor.axEventStormingPIDs.contains(pid))

    // Quiet for axEventStormQuietSettleMs (250 ms) — far shorter than the 1 s storm window —
    // exits storm suppression immediately and schedules a fresh model rebuild.
    let quietAt = DispatchTime(
      uptimeNanoseconds: burstAt.uptimeNanoseconds
        + UInt64(AppMonitor.axEventStormQuietSettleMs) * 1_000_000)
    monitor.settleAXEventStorm(for: pid, now: quietAt)
    XCTAssertFalse(monitor.axEventStormingPIDs.contains(pid))
    XCTAssertTrue(monitor.modelScheduler.hasRefresh(pid: pid))
  }
}

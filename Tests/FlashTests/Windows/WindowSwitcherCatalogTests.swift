import ApplicationServices
import FlashCore
import XCTest

@testable import flash

/// `WindowLayoutManager`'s single prepared AX window catalog against a fake
/// Accessibility reader: no real app is read, and the window elements are
/// application elements of pids nothing runs as.
final class WindowSwitcherCatalogTests: XCTestCase {
  private let queue = DispatchQueue(label: "test.window-switcher-catalog")

  /// What the fake apps answer, and how often each was read.
  private final class FakeApps: @unchecked Sendable {
    private let lock = NSLock()
    /// What `kAXWindows` lists per app.
    private var listed: [pid_t: [AXUIElement]] = [:]
    /// Every live window's metadata, listed or not (another Space).
    private var alive: [AXUIElement: WindowMover.CatalogWindowRead] = [:]
    private var owned: [pid_t: [AXUIElement]] = [:]
    private var counts: [pid_t: Int] = [:]
    /// A read of this app waits until the test signals it.
    var gate: (pid: pid_t, semaphore: DispatchSemaphore)?

    /// `pid` lists `windows`; with `offSpace`, more windows stay alive
    /// unlisted. Every other window of the app is closed.
    func set(
      _ pid: pid_t,
      _ windows: [(AXUIElement, String)],
      offSpace: [(AXUIElement, String)] = []
    ) {
      lock.lock()
      for element in owned[pid] ?? [] { alive.removeValue(forKey: element) }
      listed[pid] = windows.map(\.0)
      owned[pid] = (windows + offSpace).map(\.0)
      for (index, (element, title)) in (windows + offSpace).enumerated() {
        alive[element] = WindowMover.CatalogWindowRead(
          title: title,
          minimized: false,
          switchable: true,
          frame: CGRect(x: CGFloat(index * 100), y: 0, width: 400, height: 300),
          windowNumber: CGWindowID(pid * 100 + Int32(index + 1)))
      }
      lock.unlock()
    }

    func reads(_ pid: pid_t) -> Int {
      lock.lock()
      defer { lock.unlock() }
      return counts[pid] ?? 0
    }

    func read(
      _ pid: pid_t, remembered: [AXUIElement], primaryHeight: CGFloat?
    ) -> [WindowLayoutManager.NavigationWindow]? {
      if let gate, gate.pid == pid { gate.semaphore.wait() }
      lock.lock()
      counts[pid, default: 0] += 1
      let windows = listed[pid] ?? []
      let metadata = alive
      lock.unlock()
      return WindowLayoutManager.catalogWindows(
        pid: pid, listed: windows, remembered: remembered,
        read: { element in metadata[element].map { .window($0) } ?? .gone })
    }
  }

  private func element(_ index: Int32) -> AXUIElement { AXApp.make(pid: 80_000 + index) }

  private func makeManager(_ apps: FakeApps) -> WindowLayoutManager {
    WindowLayoutManager(
      pollScheduler: PollScheduler(),
      catalogQueue: queue,
      catalogCoalescingMs: 1,
      catalogReader: { apps.read($0, remembered: $1, primaryHeight: $2) },
      appInfoLoader: { .init(name: "App \($0)", icon: nil) })
  }

  /// Every read queued so far has landed, and every follow-up read those
  /// installs queued too.
  private func settle(_ passes: Int = 2) {
    for _ in 0..<passes {
      let landed = expectation(description: "reads landed")
      queue.async { DispatchQueue.main.async { landed.fulfill() } }
      wait(for: [landed], timeout: 5)
    }
  }

  /// Long enough for a coalesced event read to be planned and land.
  private func settleEvents() {
    let planned = expectation(description: "coalescing elapsed")
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { planned.fulfill() }
    wait(for: [planned], timeout: 5)
    settle()
  }

  private func titles(_ manager: WindowLayoutManager) -> [String] {
    manager.switcherRows.map(\.title)
  }

  func testRefreshListsEveryAppAndFocusReordersThem() {
    let apps = FakeApps()
    apps.set(1, [(element(1), "a1"), (element(2), "a2")])
    apps.set(2, [(element(3), "b1")])
    let manager = makeManager(apps)
    manager.refreshWindowCatalog(
      pids: [1, 2], order: [2, 1],
      bundleIDs: [1: "com.example.one", 2: "com.example.two"])
    settle()
    XCTAssertEqual(titles(manager), ["b1", "a1", "a2"], "nothing focused yet: stacking order")
    XCTAssertEqual(manager.appName(for: 1), "App 1")

    manager.appActivated(pid: 1)
    manager.observedFocusResolved(pid: 1, window: element(2))
    XCTAssertEqual(titles(manager), ["a2", "a1", "b1"])
    XCTAssertEqual(
      manager.currentWindowKey, WindowLayoutManager.WindowKey(pid: 1, window: element(2)))

    let prepared = manager.preparedWindows
    XCTAssertEqual(prepared.map(\.title), ["a2", "a1", "b1"])
    XCTAssertEqual(prepared.map(\.mruRank), [0, 1, 2])
    XCTAssertEqual(prepared.map(\.isFocused), [true, false, false])
    XCTAssertEqual(prepared[0].bundleIdentifier, "com.example.one")
    XCTAssertEqual(prepared[0].appName, "App 1")
    XCTAssertNotNil(prepared[0].windowNumber)

    settle()
    XCTAssertEqual(apps.reads(1), 1, "a window the catalog has is not read again")
  }

  func testAWindowFocusedBeforeItsAppWasReadAgainIsReadAndListed() {
    let apps = FakeApps()
    apps.set(1, [(element(1), "a1")])
    let manager = makeManager(apps)
    manager.refreshWindowCatalog(pids: [1], order: [1])
    settle()
    apps.set(1, [(element(1), "a1"), (element(2), "new")])
    manager.appActivated(pid: 1)
    manager.observedFocusResolved(pid: 1, window: element(2))
    XCTAssertEqual(titles(manager), ["a1"], "listed once its app is read")
    settle()
    XCTAssertEqual(titles(manager), ["new", "a1"])
  }

  func testAClosedWindowLeavesTheListAndTheRecency() {
    let apps = FakeApps()
    apps.set(1, [(element(1), "a1"), (element(2), "a2")])
    let manager = makeManager(apps)
    manager.refreshWindowCatalog(pids: [1], order: [1])
    settle()
    manager.appActivated(pid: 1)
    manager.observedFocusResolved(pid: 1, window: element(2))
    manager.observedFocusResolved(pid: 1, window: element(1))
    apps.set(1, [(element(1), "a1")])
    manager.windowsMayHaveChanged(pid: 1)
    settleEvents()
    XCTAssertEqual(titles(manager), ["a1"])
    XCTAssertEqual(
      manager.windowRecency.windows, [WindowLayoutManager.WindowKey(pid: 1, window: element(1))])
  }

  func testAWindowItsAppStopsListingButStillReadsIsOnAnotherSpace() {
    let apps = FakeApps()
    apps.set(1, [(element(1), "here"), (element(2), "there")])
    let manager = makeManager(apps)
    manager.refreshWindowCatalog(pids: [1], order: [1])
    settle()
    XCTAssertEqual(manager.switcherRows.map(\.onActiveSpace), [true, true])
    // Another Space became active: Accessibility lists only `here`, and
    // `there` still answers.
    apps.set(1, [(element(1), "here")], offSpace: [(element(2), "there")])
    manager.refreshWindowCatalog(pids: [1], order: [1])
    settle()
    XCTAssertEqual(titles(manager), ["here", "there"])
    XCTAssertEqual(manager.switcherRows.map(\.onActiveSpace), [true, false])
    // It closed there.
    apps.set(1, [(element(1), "here")])
    manager.refreshWindowCatalog(pids: [1], order: [1])
    settle()
    XCTAssertEqual(titles(manager), ["here"])
  }

  func testBurstsOfWindowEventsCoalesceIntoOneReadPerApp() {
    let apps = FakeApps()
    apps.set(1, [(element(1), "a1")])
    apps.set(2, [(element(2), "b1")])
    let manager = makeManager(apps)
    manager.refreshWindowCatalog(pids: [1, 2], order: [1, 2])
    settle()
    for _ in 0..<50 { manager.windowsMayHaveChanged(pid: 1) }
    for _ in 0..<10 { manager.windowsMayHaveChanged(pid: 2) }
    settleEvents()
    XCTAssertEqual(apps.reads(1), 2)
    XCTAssertEqual(apps.reads(2), 2)
  }

  func testAReadRequestedWhileOneIsInFlightRunsOnceAfterIt() {
    let apps = FakeApps()
    apps.set(1, [(element(1), "a1")])
    let gate = DispatchSemaphore(value: 0)
    apps.gate = (1, gate)
    let manager = makeManager(apps)
    manager.refreshWindowCatalog(pids: [1], order: [1])
    manager.refreshWindowCatalog(pids: [1], order: [1])
    manager.refreshWindowCatalog(pids: [1], order: [1])
    apps.gate = nil
    gate.signal()
    settle(3)
    XCTAssertEqual(apps.reads(1), 2, "the in-flight read, then one for everything after it")
    XCTAssertEqual(titles(manager), ["a1"])
  }

  func testAReadInFlightForAnAppThatQuitInstallsNothing() {
    let apps = FakeApps()
    apps.set(1, [(element(1), "a1")])
    let gate = DispatchSemaphore(value: 0)
    apps.gate = (1, gate)
    let manager = makeManager(apps)
    manager.refreshWindowCatalog(pids: [1], order: [1])
    manager.appActivated(pid: 1)
    manager.observedFocusResolved(pid: 1, window: element(1))
    manager.appDidTerminate(pid: 1)
    apps.gate = nil
    gate.signal()
    settle()
    XCTAssertEqual(titles(manager), [])
    XCTAssertEqual(manager.windowRecency.windows, [])
    XCTAssertNil(manager.currentWindowKey)
  }

  func testOnlyListedAppsAreRead() {
    let apps = FakeApps()
    apps.set(9, [(element(9), "agent panel")])
    let manager = makeManager(apps)
    manager.refreshWindowCatalog(pids: [], order: [])
    manager.observedFocusResolved(pid: 9, window: element(9))
    manager.windowsMayHaveChanged(pid: 9)
    settleEvents()
    XCTAssertEqual(apps.reads(9), 0)
    XCTAssertEqual(titles(manager), [])
    manager.appLaunched(pid: 9)
    settleEvents()
    XCTAssertEqual(titles(manager), ["agent panel"])
  }

  func testAppsNoLongerRunningAtARefreshAreForgotten() {
    let apps = FakeApps()
    apps.set(1, [(element(1), "a1")])
    apps.set(2, [(element(2), "b1")])
    let manager = makeManager(apps)
    manager.refreshWindowCatalog(pids: [1, 2], order: [1, 2])
    settle()
    manager.refreshWindowCatalog(pids: [2], order: [2])
    settle()
    XCTAssertEqual(titles(manager), ["b1"])
  }
}

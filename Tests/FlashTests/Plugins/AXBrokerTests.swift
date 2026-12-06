import ApplicationServices
import Darwin
import XCTest

@testable import flash

final class AXBrokerTests: XCTestCase {
  /// Non-self PID used for stubbed `AXBroker` walks (Flash's own PID is blocked
  /// by `PluginSensitiveTarget`).
  private static let stubPID: pid_t = 42_001

  private final class SnapshotClock {
    private let lock = NSLock()
    private var nanoseconds: UInt64 = 1

    func read() -> DispatchTime {
      lock.lock()
      defer { lock.unlock() }
      return DispatchTime(uptimeNanoseconds: nanoseconds)
    }

    func expire() {
      lock.lock()
      nanoseconds += 5_000_000_000
      lock.unlock()
    }
  }

  private func standardRow(role: String = "AXGroup", children: [AXUIElement] = []) -> CFArray {
    // Standard columnar read: [AXRole, AXTitle, AXPosition, AXSize, AXEnabled] + follow
    [role, NSNull(), NSNull(), NSNull(), NSNull(), children] as CFArray
  }

  private func brokerOutcome(
    _ broker: AXBroker,
    _ params: ProtocolV1.HostAxParams,
    pluginID: String,
    scope: PluginHostRequestScope = PluginHostRequestScope(isCurrent: { true })
  ) -> ProtocolV1.ReplyOutcome {
    let encoded = params.encodeBinary()
    let request: PluginHostRequest.AX
    do {
      guard case .ax(let decoded) = try PluginHostRequest(.ax, params: encoded) else {
        return .error("unexpected request kind")
      }
      request = decoded
    } catch {
      return .error(error.message)
    }
    let lock = NSLock()
    var outcome: ProtocolV1.ReplyOutcome = .error("unanswered")
    let replied = expectation(description: "host.ax")
    broker.handle(request, pluginID: pluginID, scope: scope) { result in
      lock.lock()
      outcome = result
      lock.unlock()
      replied.fulfill()
    }
    wait(for: [replied], timeout: 10)
    lock.lock()
    defer { lock.unlock() }
    return outcome
  }

  private func decodeSnapshot(_ outcome: ProtocolV1.ReplyOutcome) throws
    -> ProtocolV1.AxColumnarSnapshot
  {
    guard case .ok(let data) = outcome else {
      throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(outcome)"])
    }
    return try ProtocolV1.AxColumnarSnapshot.decodeBinary(data)
  }

  private func errorMessage(_ outcome: ProtocolV1.ReplyOutcome) -> String? {
    if case .error(let msg) = outcome { return msg }
    return nil
  }

  private func headlessBroker() -> AXBroker {
    AXBroker(
      roots: { [$0] },
      readAttributes: { _, names in
        (.success, names.map { _ in NSNull() } as CFArray)
      })
  }

  private func snapshotRootHandle(
    _ broker: AXBroker, pid: pid_t, owner: String
  ) throws -> UInt64 {
    let outcome = brokerOutcome(
      broker,
      .snapshot(
        root: .windows, pid: pid, follow: ["FlashNoSuchChildren"],
        collect: ["FlashNoSuchAttribute"], pruneRoles: nil, maxNodes: 1),
      pluginID: owner)
    let snap = try decodeSnapshot(outcome)
    XCTAssertTrue(PluginWireCodec.isValidAxColumnarSnapshot(snap))
    XCTAssertEqual(snap.handles.count, 1)
    XCTAssertEqual(snap.parents, [-1])
    return try XCTUnwrap(snap.handles.first)
  }

  // MARK: - Failure, revocation, and deadline semantics

  func testSnapshotFailsAnUnreadableBatchWithoutReturningPartialNodes() {
    let second = AXUIElementCreateApplication(123_456)
    var reads = 0
    let broker = AXBroker(
      roots: { [$0, second] },
      readAttributes: { _, _ in
        reads += 1
        return reads == 1 ? (.success, self.standardRow()) : (.cannotComplete, nil)
      })
    let outcome = brokerOutcome(
      broker,
      .snapshot(
        root: .windows, pid: Self.stubPID, follow: ["FlashNoSuchChildren"], collect: nil,
        pruneRoles: nil, maxNodes: nil),
      pluginID: "a")
    XCTAssertEqual(errorMessage(outcome), "accessibility snapshot failed")
    XCTAssertEqual(reads, 2)
    XCTAssertEqual(
      errorMessage(brokerOutcome(broker, .perform(handle: 1, action: nil), pluginID: "a")),
      "stale ax handle")
  }

  func testSnapshotRevokedDuringReadDiscardsPartialNodesAndHandles() {
    let second = AXUIElementCreateApplication(123_456)
    let third = AXUIElementCreateApplication(123_457)
    let scopeLock = NSLock()
    var current = true
    var reads = 0
    let scope = PluginHostRequestScope {
      scopeLock.lock()
      defer { scopeLock.unlock() }
      return current
    }
    let broker = AXBroker(
      roots: { [$0, second, third] },
      readAttributes: { _, _ in
        reads += 1
        if reads == 2 {
          scopeLock.lock()
          current = false
          scopeLock.unlock()
        }
        return (.success, self.standardRow())
      })
    let outcome = brokerOutcome(
      broker,
      .snapshot(
        root: .windows, pid: Self.stubPID, follow: ["FlashNoSuchChildren"], collect: nil,
        pruneRoles: nil, maxNodes: nil),
      pluginID: "a", scope: scope)
    XCTAssertNotNil(errorMessage(outcome))
    XCTAssertEqual(reads, 2)
    XCTAssertEqual(
      errorMessage(brokerOutcome(broker, .perform(handle: 1, action: nil), pluginID: "a")),
      "stale ax handle")
  }

  func testSnapshotDeadlineDiscardsPartialNodesAndHandles() throws {
    let clock = SnapshotClock()
    let second = AXUIElementCreateApplication(123_456)
    let third = AXUIElementCreateApplication(123_457)
    var reads = 0
    let broker = AXBroker(
      roots: { [$0, second, third] }, now: clock.read,
      readAttributes: { _, _ in
        reads += 1
        if reads == 2 { clock.expire() }
        return (.success, self.standardRow())
      })
    let outcome = brokerOutcome(
      broker,
      .snapshot(
        root: .windows, pid: Self.stubPID, follow: ["FlashNoSuchChildren"], collect: nil,
        pruneRoles: nil, maxNodes: nil),
      pluginID: "a")
    XCTAssertEqual(errorMessage(outcome), "accessibility snapshot timed out")
    XCTAssertEqual(reads, 2)

    let recovered = try decodeSnapshot(
      brokerOutcome(
        broker,
        .snapshot(
          root: .windows, pid: Self.stubPID, follow: ["FlashNoSuchChildren"], collect: nil,
          pruneRoles: nil, maxNodes: nil),
        pluginID: "a"))
    XCTAssertEqual(recovered.handles.count, 3)
    XCTAssertEqual(recovered.parents, [-1, -1, -1])
    XCTAssertEqual(recovered.roles, ["AXGroup", "AXGroup", "AXGroup"])
  }

  func testQueuedSnapshotDeadlineIncludesTimeWaitingForTheBroker() {
    let clock = SnapshotClock()
    let entered = expectation(description: "first snapshot entered")
    let firstReply = expectation(description: "first snapshot replied")
    let secondReply = expectation(description: "queued snapshot replied")
    let release = DispatchSemaphore(value: 0)
    var rootReads = 0
    let broker = AXBroker(
      roots: { app in
        rootReads += 1
        if rootReads == 1 {
          entered.fulfill()
          _ = release.wait(timeout: .now() + 5)
        }
        return [app]
      }, now: clock.read,
      readAttributes: { _, _ in (.success, self.standardRow()) })
    let snapshot = PluginHostRequest.AX.snapshot(
      root: .windows, pid: Self.stubPID, follow: ["FlashNoSuchChildren"], collect: ["AXRole"],
      pruneRoles: [], maxNodes: nil)
    broker.handle(
      snapshot, pluginID: "a", scope: PluginHostRequestScope(isCurrent: { true })
    ) { _ in firstReply.fulfill() }
    wait(for: [entered], timeout: 2)
    broker.handle(
      snapshot, pluginID: "b", scope: PluginHostRequestScope(isCurrent: { true })
    ) { outcome in
      XCTAssertEqual(self.errorMessage(outcome), "accessibility snapshot timed out")
      secondReply.fulfill()
    }
    clock.expire()
    release.signal()
    wait(for: [firstReply, secondReply], timeout: 2)
    XCTAssertEqual(rootReads, 1)
  }

  func testElementIdentityDeduplicatesEquivalentAXHandles() {
    let first = AXUIElementCreateApplication(getpid())
    let equivalent = AXUIElementCreateApplication(getpid())
    var identities = AXElementIdentitySet()
    XCTAssertTrue(identities.insert(first))
    XCTAssertFalse(identities.insert(equivalent))
  }

  func testUnregisteredHandlesAreStale() {
    let broker = AXBroker()
    XCTAssertEqual(
      errorMessage(brokerOutcome(broker, .perform(handle: 12_345, action: nil), pluginID: "a")),
      "stale ax handle")
    XCTAssertEqual(
      errorMessage(
        brokerOutcome(
          broker, .set(handle: 12_345, attribute: "AXFocused", value: true), pluginID: "a")),
      "stale ax handle")
    XCTAssertEqual(
      errorMessage(brokerOutcome(broker, .selectChild(parent: 1, child: 2), pluginID: "a")),
      "stale ax handle")
  }

  func testAQuitAppsHandlesAreDropped() throws {
    let broker = headlessBroker()
    let first = try snapshotRootHandle(broker, pid: Self.stubPID, owner: "owner-a")
    let second = try snapshotRootHandle(broker, pid: Self.stubPID, owner: "owner-b")
    broker.appTerminated(pid: Self.stubPID)
    for (handle, owner) in [(first, "owner-a"), (second, "owner-b")] {
      XCTAssertEqual(
        errorMessage(brokerOutcome(broker, .perform(handle: handle, action: nil), pluginID: owner)),
        "stale ax handle", owner)
    }
  }

  func testHandlesAreScopedPerOwnerAndPurgedPerOwnerPidOnResnapshot() throws {
    let broker = headlessBroker()
    let mine = try snapshotRootHandle(broker, pid: Self.stubPID, owner: "owner-a")

    XCTAssertEqual(
      errorMessage(
        brokerOutcome(broker, .perform(handle: mine, action: nil), pluginID: "owner-b")),
      "stale ax handle")

    _ = try snapshotRootHandle(broker, pid: Self.stubPID, owner: "owner-b")
    let stillMine = brokerOutcome(
      broker, .perform(handle: mine, action: "FlashNoSuchAction"), pluginID: "owner-a")
    XCTAssertEqual(errorMessage(stillMine), "ax action failed")

    let fresh = try snapshotRootHandle(broker, pid: Self.stubPID, owner: "owner-a")
    XCTAssertNotEqual(fresh, mine)
    XCTAssertEqual(
      errorMessage(
        brokerOutcome(broker, .perform(handle: mine, action: nil), pluginID: "owner-a")),
      "stale ax handle")
  }

  /// Regression test for cross-tree `purge`: snapshotting `.windows` for the
  /// same `(owner, pid)` must NOT purge `.menuBar` handles, and snapshotting
  /// `.menuBar` for the same `(owner, pid)` must NOT purge `.windows` handles.
  func testWindowAndMenuBarSnapshotsDoNotPurgeEachOtherForSamePID() throws {
    let fixture = menuBar()
    let samePID = fixture.owner
    let broker = fixture.broker()

    let windowHandle = try snapshotRootHandle(broker, pid: samePID, owner: "a")
    let menuHandles = try menuBarSnapshot(broker, owner: "a").handles
    let menuItem = menuHandles[7]

    // Window handle MUST still be live after menuBar snapshot for the SAME pid!
    XCTAssertNil(
      errorMessage(
        brokerOutcome(
          broker, .perform(handle: windowHandle, action: "AXPress"), pluginID: "a")),
      "menu_bar snapshot must not purge windows handle of the same pid")

    // Re-snapshotting windows for the SAME pid MUST leave menuBar handle live!
    _ = try snapshotRootHandle(broker, pid: samePID, owner: "a")
    XCTAssertNil(
      errorMessage(
        brokerOutcome(
          broker, .perform(handle: menuItem, action: kAXPressAction as String), pluginID: "a")),
      "windows snapshot must not purge menu_bar handle of the same pid")
  }

  // MARK: - Menu bar walker (`host.ax` columnar `root: .menuBar`)

  private func menuBar() -> MenuBarFixture {
    let fixture = MenuBarFixture()
    fixture.set(fixture.bar, "AXMenuBar", nil, enabled: nil, [900_001, 900_002, 900_003])
    fixture.set(900_001, "AXMenuBarItem", "Apple", [900_010])
    fixture.set(900_002, "AXMenuBarItem", "File", [900_020])
    fixture.set(900_003, "AXMenuBarItem", "Edit", enabled: false)
    fixture.set(900_010, "AXMenu", nil, [900_011])
    fixture.set(900_011, "AXMenuItem", "About This Mac")
    fixture.set(900_020, "AXMenu", nil, [900_021])
    fixture.set(900_021, "AXMenuItem", "New Tab")
    return fixture
  }

  private func menuBarSnapshot(
    _ broker: AXBroker,
    owner: String = "a",
    maxNodes: UInt32? = nil
  ) throws -> ProtocolV1.AxColumnarSnapshot {
    try decodeSnapshot(
      brokerOutcome(
        broker,
        .snapshot(
          root: .menuBar, pid: nil, follow: ["AXChildren"], collect: nil,
          pruneRoles: nil, maxNodes: maxNodes),
        pluginID: owner))
  }

  func testMenuBarSnapshotWalksTheMenuBarOfTheAppThatOwnsIt() throws {
    let fixture = menuBar()
    let snapshot = try menuBarSnapshot(fixture.broker(), owner: "a")
    XCTAssertEqual(snapshot.pid, fixture.owner)
    XCTAssertEqual(
      snapshot.titles,
      [nil, "Apple", "File", "Edit", nil, nil, "About This Mac", "New Tab"])
    XCTAssertEqual(
      snapshot.enabled,
      [nil, true, true, false, true, true, true, true])
  }

  func testColumnarWireMenuBarSnapshotReturnsParallelArrays() throws {
    let fixture = menuBar()
    let snap = try menuBarSnapshot(fixture.broker(), owner: "a")
    XCTAssertTrue(PluginWireCodec.isValidAxColumnarSnapshot(snap))
    XCTAssertEqual(snap.pid, fixture.owner)
    XCTAssertEqual(snap.handles.count, 8)
    XCTAssertEqual(snap.parents, [-1, 0, 0, 0, 1, 2, 4, 5])
    XCTAssertEqual(snap.titles[7], "New Tab")
    XCTAssertEqual(snap.enabled[3], false)
  }

  func testTheMenuBarNeverWaitsOnAWindowWalk() throws {
    let fixture = menuBar()
    let entered = expectation(description: "window walk entered")
    let finished = expectation(description: "window walk finished")
    let release = DispatchSemaphore(value: 0)
    let broker = fixture.broker(roots: { app in
      entered.fulfill()
      _ = release.wait(timeout: .now() + 10)
      return [app]
    })
    broker.handle(
      .snapshot(
        root: .windows, pid: 1, follow: ["FlashNoSuchChildren"], collect: [], pruneRoles: [],
        maxNodes: nil),
      pluginID: "windows", scope: PluginHostRequestScope(isCurrent: { true })
    ) { _ in finished.fulfill() }
    wait(for: [entered], timeout: 2)

    let handles = try menuBarSnapshot(broker, owner: "a").handles
    XCTAssertEqual(handles.count, 8)
    XCTAssertNil(
      errorMessage(
        brokerOutcome(
          broker, .perform(handle: handles[7], action: kAXPressAction as String), pluginID: "a")))

    release.signal()
    wait(for: [finished], timeout: 2)
  }

  func testSelectChildRejectsHandlesFromDifferentProcesses() throws {
    let broker = headlessBroker()
    let mine = try snapshotRootHandle(broker, pid: Self.stubPID, owner: "owner-a")
    let launchd = try snapshotRootHandle(broker, pid: 1, owner: "owner-a")
    XCTAssertEqual(
      errorMessage(
        brokerOutcome(broker, .selectChild(parent: mine, child: launchd), pluginID: "owner-a")),
      "ax handles belong to different processes")
  }
}

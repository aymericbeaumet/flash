import EventKit
import Foundation
import XCTest

@testable import flash

/// `HostCalendarEvents` and `core:calendar.changed`: what the native `calendar`
/// plugin reads of the calendar, when macOS is asked, and how bursts of changes
/// are debounced. The calendar is a stub: no test here reads the Mac's
/// calendars or shows a prompt.
final class HostCalendarEventsTests: XCTestCase {
  private static let t0 = CalendarEventStub.t0
  private static let tEnd = CalendarEventStub.t0.addingTimeInterval(172_800)

  /// Counts the `core:calendar.changed` the host would send.
  private final class Changes {
    private let lock = NSLock()
    private var total = 0
    func note() {
      lock.lock()
      total += 1
      lock.unlock()
    }
    var count: Int {
      lock.lock()
      defer { lock.unlock() }
      return total
    }
  }

  private func host(
    _ stub: CalendarEventStub, changes: Changes = Changes()
  ) -> HostCalendarEvents {
    HostCalendarEvents(provider: stub, scheduler: PollScheduler(), changed: changes.note)
  }

  private func list(
    _ host: HostCalendarEvents, calendars: [String] = []
  ) -> HostCalendarEvents.Listing {
    let listed = expectation(description: "list calendar")
    var result: HostCalendarEvents.Listing = .failed("unanswered")
    host.queue.async {
      result = host.list(from: Self.t0, to: Self.tEnd, calendars: calendars)
      listed.fulfill()
    }
    wait(for: [listed], timeout: 5)
    return result
  }

  private func access(_ host: HostCalendarEvents) -> GrantAccess {
    let read = expectation(description: "access calendar")
    var result: GrantAccess = .denied
    host.queue.async {
      result = host.access()
      read.fulfill()
    }
    wait(for: [read], timeout: 5)
    return result
  }

  private func requestAccess(_ host: HostCalendarEvents) -> GrantAccess {
    let answered = expectation(description: "requestAccess")
    var result: GrantAccess = .denied
    host.queue.async {
      host.requestAccess { access in
        result = access
        answered.fulfill()
      }
    }
    wait(for: [answered], timeout: 5)
    return result
  }

  // MARK: - Reading

  func testTheAccessAndAListAreReadOffMain() throws {
    let stub = CalendarEventStub.corpus()
    let calendar = host(stub)
    XCTAssertEqual(access(calendar), .granted)
    guard case .events(let events, let truncated) = list(calendar) else {
      return XCTFail("expected events")
    }
    XCTAssertFalse(truncated)
    XCTAssertEqual(events.map(\.title), ["Standup", "Lunch"], "start order")
    XCTAssertEqual(events[0].id, "E1@1800000720")
    XCTAssertEqual(events[0].calendar, "Work")
    XCTAssertEqual(events[0].url, "https://example.com/standup")
    XCTAssertEqual(events[0].location, "Room 4")
    XCTAssertEqual(
      HostCalendarEvents.linkRuns(in: events[0].notes ?? ""), ["https://zoom.us/j/123?pwd=abc"])
    XCTAssertEqual(stub.ranges, [Self.t0...Self.tEnd])
    XCTAssertEqual(stub.calendars, [[]], "no title reads every calendar")

    guard case .events(let work, _) = list(calendar, calendars: ["Work"]) else {
      return XCTFail("expected work events")
    }
    XCTAssertEqual(work.map(\.title), ["Standup"])
    XCTAssertEqual(stub.calendars.last, ["Work"])
    XCTAssertFalse(stub.calledOnMain)
    XCTAssertEqual(stub.asks, 0, "a read never asks")
  }

  func testLinkRunsAreSchemesAndWhatALinkRunsTo() {
    func runs(_ text: String) -> [String] { HostCalendarEvents.linkRuns(in: text) }
    XCTAssertEqual(
      runs("Join Zoom Meeting (https://us02web.zoom.us/j/857?pwd=x&amp;uname=a).\nOr dial in."),
      ["https://us02web.zoom.us/j/857?pwd=x&amp;uname=a"],
      "the bracket ends it; the sentence's full stop is the plugin's to drop")
    XCTAssertEqual(
      runs("zoommtg://zoom.us/join?confno=1 msteams:/l/meetup-join/x facetime-audio://a@b.c"),
      ["zoommtg://zoom.us/join?confno=1", "msteams:/l/meetup-join/x", "facetime-audio://a@b.c"])
    XCTAssertEqual(runs("HTTPS://Zoom.us/j/1\u{00A0}Room"), ["HTTPS://Zoom.us/j/1"])
    XCTAssertEqual(runs("mailto:a@b.c, call 12:30, see example.com/agenda"), [])
    XCTAssertEqual(runs(""), [])
    let many = (1...40).map { "https://example.com/\($0)" }.joined(separator: " ")
    XCTAssertEqual(runs(many).count, HostCalendarEvents.maxLinks)
    XCTAssertEqual(runs(many).first, "https://example.com/1", "the earliest ones are kept")
    let long = "https://example.com/" + String(repeating: "a", count: PluginProtocol.maxURLBytes)
    XCTAssertEqual(runs("\(long) https://zoom.us/j/1"), ["https://zoom.us/j/1"], "never cut")
  }

  func testAListingHoldsTheEarliestEventsWithinItsBounds() {
    func event(_ index: Int, title: String = "Event") -> HostCalendarEvent {
      HostCalendarEvent(
        id: "E\(index)", title: title, start: Self.t0.addingTimeInterval(Double(index) * 60),
        end: Self.t0.addingTimeInterval(Double(index) * 60 + 30))
    }
    let exactStub = CalendarEventStub(
      access: .granted, events: (0..<HostCalendarEvents.maxEvents).map { event($0) })
    guard case .events(let exact, let exactTruncated) = list(host(exactStub)) else {
      return XCTFail("expected exact")
    }
    XCTAssertEqual(exact.count, HostCalendarEvents.maxEvents)
    XCTAssertFalse(exactTruncated)

    let overStub = CalendarEventStub(
      access: .granted, events: (0...HostCalendarEvents.maxEvents).reversed().map { event($0) })
    guard case .events(let over, let overTruncated) = list(host(overStub)) else {
      return XCTFail("expected over")
    }
    XCTAssertEqual(over.count, HostCalendarEvents.maxEvents)
    XCTAssertTrue(overTruncated)
    XCTAssertEqual(over.first?.id, "E0")
    XCTAssertEqual(over.last?.id, "E\(HostCalendarEvents.maxEvents - 1)")
  }

  func testAListWithoutTheGrantAnswersTheAccessAloneAndNeverAsks() {
    for access in [GrantAccess.denied, .undetermined] {
      let stub = CalendarEventStub(access: access, events: [])
      XCTAssertEqual(list(host(stub)), .noAccess(access))
      XCTAssertEqual(stub.asks, 0)
      XCTAssertEqual(stub.reads, 0)
    }
    XCTAssertEqual(GrantAccess.wireNames, ["granted", "denied", "undetermined"])
  }

  func testAFailedReadIsReported() {
    let stub = CalendarEventStub(access: .granted)
    stub.events = .failed("boom")
    XCTAssertEqual(list(host(stub)), .failed("boom"))
    // Access revoked between the check and the read.
    stub.events = .denied
    XCTAssertEqual(list(host(stub)), .noAccess(.denied))
  }

  // MARK: - Asking

  func testRequestAccessAsksOnceAndAnnouncesTheChange() {
    let stub = CalendarEventStub(access: .undetermined)
    let changes = Changes()
    let calendar = host(stub, changes: changes)
    XCTAssertEqual(access(calendar), .undetermined)
    XCTAssertEqual(requestAccess(calendar), .granted)
    XCTAssertEqual(stub.asks, 1)
    calendar.drain()
    XCTAssertEqual(changes.count, 1, "the answer is announced")

    // Answered once: nothing asks again.
    XCTAssertEqual(requestAccess(calendar), .granted)
    XCTAssertEqual(stub.asks, 1)
    XCTAssertFalse(stub.calledOnMain)
  }

  func testARefusalIsDeniedAndNeverAskedAgain() {
    let stub = CalendarEventStub(access: .undetermined, grants: false)
    let calendar = host(stub)
    for _ in 0..<2 {
      XCTAssertEqual(requestAccess(calendar), .denied)
    }
    XCTAssertEqual(stub.asks, 1)
  }

  func testRequestsMadeWhileThePromptIsOpenShareItsAnswer() {
    let stub = CalendarEventStub(access: .undetermined, holdsAnswer: true)
    let calendar = host(stub)
    let lock = NSLock()
    var replies: [GrantAccess] = []
    let answered = expectation(description: "both requests")
    answered.expectedFulfillmentCount = 2
    for _ in 0..<2 {
      calendar.queue.async {
        calendar.requestAccess { access in
          lock.lock()
          replies.append(access)
          lock.unlock()
          answered.fulfill()
        }
      }
    }
    calendar.drain()
    XCTAssertEqual(stub.asks, 1, "one prompt")
    // The queue stays free while the prompt is up.
    XCTAssertEqual(calendar.queue.sync { calendar.access() }, .undetermined)
    stub.answer()
    wait(for: [answered], timeout: 5)
    XCTAssertEqual(replies, [.granted, .granted])
  }

  // MARK: - Changes

  func testABurstOfChangesIsAnnouncedOnceAndOnlyWhileObserved() {
    let stub = CalendarEventStub(access: .granted)
    let changes = Changes()
    let events = HostCalendarEvents(
      provider: stub, scheduler: PollScheduler(), changed: changes.note)
    stub.change()
    events.drain()
    XCTAssertFalse(stub.observing, "nothing is observed until a plugin listens")

    let source = CalendarChangeSource { events }
    source.start()
    events.drain()
    XCTAssertTrue(stub.observing)
    for _ in 0..<3 { stub.change() }
    waitUntilTrue("the burst is announced") { changes.count == 1 }
    settleRunLoop(0.2)
    XCTAssertEqual(changes.count, 1)
    stub.change()
    waitUntilTrue("a later change opens a new window") { changes.count == 2 }

    source.stop()
    events.drain()
    XCTAssertFalse(stub.observing)
    stub.change()
    events.drain()
    settleRunLoop(Double(HostCalendarEvents.changeWindowMs) / 1_000 + 0.2)
    XCTAssertEqual(changes.count, 2)
  }

  /// `core:calendar.changed` requires the `calendar` capability: a plugin
  /// without it, a socket client and an event monitor hear nothing, while the
  /// sandboxed `calendar` plugin receives it.
  func testOnlyPluginsWithCalendarCapabilityHearTheCalendarChange() throws {
    XCTAssertEqual(HostEvent.calendarChanged.requiredCapability, .calendar)
    XCTAssertFalse(HostEvent.calendarChanged.isStreamed)
    XCTAssertTrue(HostEvent.calendarChanged.supersedesEarlier, "a payload-free signal")
    XCTAssertFalse(IPCProtocol.streamedEvents.contains(HostEvent.calendarChanged.rawValue))
    let capabilityGated: Set<HostEvent> = [
      .calendarChanged,
      .clipboardChanged,
      .windowsCatalog,
      .windowsFocused,
      .windowsRemoved,
      .windowsDragSettled,
      .windowsRulesChanged,
      .screensChanged,
    ]
    for event in HostEvent.allCases where !capabilityGated.contains(event) {
      XCTAssertNil(event.requiredCapability, event.rawValue)
    }
    let unprivileged = try PluginFixtureKit.make(
      id: "calother",
      manifest: PluginFixtureKit.manifest(
        id: "calother",
        extra: #""listen": ["core:calendar.changed", "core:space.changed"]"#),
      script: PluginFixtureKit.script())
    defer { unprivileged.cleanup() }
    XCTAssertThrowsError(try PluginManifest.load(from: unprivileged.root)) { error in
      XCTAssertTrue("\(error)".contains("calendar"), "\(error)")
    }

    let calendarRoot = TestPaths.repoRoot.appendingPathComponent("Plugins/calendar")
    let calendarProcess = PluginProcess(
      root: calendarRoot, manifest: try PluginManifest.load(from: calendarRoot),
      origin: .official, baseDataDir: unprivileged.baseDataDir, watchFiles: false)
    XCTAssertTrue(calendarProcess.listens(to: HostEvent.calendarChanged.rawValue))

    // A monitor naming the event keeps no source running and hears nothing.
    let delegate = AppDelegate()
    let monitors = ConfigLoader.parse(
      """
      [monitors.calendar]
      event = ["core:calendar.changed", "core:space.changed"]
      message = "changed"
      """
    ).eventMonitorWatches
    XCTAssertEqual(Array(monitors.keys), ["calendar"])
    delegate.eventMonitorWatches = monitors
    XCTAssertTrue(delegate.hostEventHasSubscriber(HostEvent.spaceChanged.rawValue))
    XCTAssertFalse(delegate.hostEventHasSubscriber(HostEvent.calendarChanged.rawValue))
  }

  // MARK: - Live mechanism and entitlements

  /// The resident's own mechanism reads nothing and asks nothing inside the
  /// test runner, whoever reaches it.
  func testTheLiveMechanismIsInertInsideTheTestRunner() {
    XCTAssertFalse(LiveCalendarEvents.mechanismsAllowed)
    let live = LiveCalendarEvents()
    XCTAssertEqual(live.access(), .denied)
    let answered = expectation(description: "no prompt")
    live.requestAccess { granted in
      XCTAssertFalse(granted)
      answered.fulfill()
    }
    wait(for: [answered], timeout: 5)
    XCTAssertEqual(
      live.events(from: Self.t0, to: Self.t0.addingTimeInterval(60), calendars: []),
      .failed(LiveCalendarEvents.inertReason))
    live.observeChanges {}
    live.stopObservingChanges()
  }

  func testEventKitAuthorizationReadsAsAccess() throws {
    XCTAssertEqual(EventKitAccess.access(.fullAccess), .granted)
    // macOS 13's `.authorized`, deprecated where the test bundle builds.
    let authorized = try XCTUnwrap(EKAuthorizationStatus(rawValue: 3))
    XCTAssertEqual(EventKitAccess.access(authorized), .granted)
    XCTAssertEqual(EventKitAccess.access(.notDetermined), .undetermined)
    XCTAssertEqual(EventKitAccess.access(.writeOnly), .denied)
    XCTAssertEqual(EventKitAccess.access(.denied), .denied)
    XCTAssertEqual(EventKitAccess.access(.restricted), .denied)
  }

  /// macOS kills an app that reads Calendar without saying why. macOS 14
  /// reads the full-access key, macOS 13 the original one.
  func testTheBundleExplainsTheRead() throws {
    let url = TestPaths.repoRoot
      .appendingPathComponent("Resources/Info.plist")
    let info = try XCTUnwrap(
      try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        as? [String: Any])
    XCTAssertNotNil(info["NSCalendarsFullAccessUsageDescription"] as? String)
    XCTAssertEqual(
      info["NSCalendarsUsageDescription"] as? String,
      info["NSCalendarsFullAccessUsageDescription"] as? String)
  }
}

import XCTest

@testable import flash

final class PollSchedulerTests: XCTestCase {
  private func client(
    _ id: String, every: Int, at: Int, busy: Bool = false
  ) -> PollScheduler.ClientState {
    PollScheduler.ClientState(id: id, intervalMs: every, nextAtMs: at, busy: busy)
  }

  func testClientsSharingAnIntervalShareAWakeup() {
    // The point of one clock is that twenty one-second pollers cost one
    // wake-up, so deadlines snap to a multiple of the interval instead of
    // landing wherever each client happened to register.
    let first = PollScheduler.nextDeadlineMs(afterNowMs: 10_123, intervalMs: 1000)
    let later = PollScheduler.nextDeadlineMs(afterNowMs: 10_876, intervalMs: 1000)
    XCTAssertEqual(first, 11_000)
    XCTAssertEqual(later, 11_000)
    // A deadline is always in the future, never the instant we asked.
    XCTAssertEqual(PollScheduler.nextDeadlineMs(afterNowMs: 11_000, intervalMs: 1000), 12_000)
    // Sub-floor registrations are clamped: below this a poll is a busy loop.
    XCTAssertEqual(
      PollScheduler.nextDeadlineMs(afterNowMs: 0, intervalMs: 1),
      PollScheduler.minimumIntervalMs)
  }

  func testPlanFiresDueClientsAndReschedulesThemOntoTheGrid() {
    let plan = PollScheduler.plan(
      nowMs: 5_000,
      clients: [
        client("a", every: 1000, at: 5_000),
        client("b", every: 1000, at: 4_900),
        client("c", every: 250, at: 6_000),
      ])
    XCTAssertEqual(plan.fire, ["a", "b"])
    XCTAssertTrue(plan.skipped.isEmpty)
    XCTAssertEqual(plan.rescheduled, ["a": 6_000, "b": 6_000])
    // The untouched client still owns the earliest deadline.
    XCTAssertEqual(plan.nextWakeupMs, 6_000)
  }

  func testAnOverrunningClientIsSkippedRatherThanQueued() {
    // A collector that has not returned must not have a second tick stacked
    // behind it; it loses this round and rejoins on the next deadline.
    let plan = PollScheduler.plan(
      nowMs: 3_000,
      clients: [
        client("slow", every: 1000, at: 3_000, busy: true),
        client("quick", every: 1000, at: 3_000),
      ])
    XCTAssertEqual(plan.fire, ["quick"])
    XCTAssertEqual(plan.skipped, ["slow"])
    XCTAssertEqual(plan.rescheduled, ["slow": 4_000, "quick": 4_000])
    XCTAssertEqual(plan.nextWakeupMs, 4_000)
  }

  /// Arming reads the registrations as they stand: one already due — a
  /// zero-delay deadline, or anything that fell due while the scheduler was
  /// held — wakes the timer now instead of waiting for the next deadline.
  func testTheTimerIsArmedForTheEarliestDeadlineEvenWhenItIsAlreadyDue() {
    XCTAssertNil(PollScheduler.wakeup(clients: []))
    let wakeup = PollScheduler.wakeup(clients: [
      PollScheduler.ClientState(
        id: "overdue", intervalMs: 1, nextAtMs: 900, busy: false, priority: .low, repeats: false),
      PollScheduler.ClientState(
        id: "probe", intervalMs: 80, nextAtMs: 900, busy: false, priority: .system),
      client("later", every: 1000, at: 2_000),
    ])
    XCTAssertEqual(wakeup?.atMs, 900)
    XCTAssertEqual(wakeup?.leewayMs, PollScheduler.Priority.system.leewayMs)
  }

  func testNothingRegisteredMeansNoTimerAtAll() {
    let plan = PollScheduler.plan(nowMs: 1_000, clients: [])
    XCTAssertTrue(plan.fire.isEmpty)
    XCTAssertNil(plan.nextWakeupMs)
  }

  func testRegisteredClientsRunOnTheSharedClock() {
    let scheduler = PollScheduler()
    let ticked = expectation(description: "both clients tick")
    ticked.expectedFulfillmentCount = 2
    // Both keep ticking until they are unregistered below.
    ticked.assertForOverFulfill = false
    let queue = DispatchQueue(label: "poll.tests")
    for id in ["core:one", "core:two"] {
      scheduler.register(id, everyMs: 50, priority: .normal, on: queue) { ticked.fulfill() }
    }
    wait(for: [ticked], timeout: 5)

    let listed = expectation(description: "registrations listed")
    scheduler.registeredIDs {
      XCTAssertEqual($0, ["core:one", "core:two"])
      listed.fulfill()
    }
    wait(for: [listed], timeout: 5)

    scheduler.unregister("core:one")
    scheduler.unregister("core:two")
    let empty = expectation(description: "registrations cleared")
    scheduler.registeredIDs {
      XCTAssertTrue($0.isEmpty)
      empty.fulfill()
    }
    wait(for: [empty], timeout: 5)
  }

  /// Priority is only the wake-up's slack; the thread that runs a handler
  /// is the registering queue's. A handler runs at that queue's QoS, and a
  /// queue with none inherits the clock's own user-initiated class — never
  /// a utility one that the kernel starves under load.
  func testHandlersRunAtTheirRegisteringQueuesQoS() {
    let scheduler = PollScheduler()
    let queues: [(String, DispatchQueue, PollScheduler.Priority, qos_class_t)] = [
      (
        "core:qos-user", DispatchQueue(label: "poll.qos.user", qos: .userInitiated), .system,
        QOS_CLASS_USER_INITIATED
      ),
      (
        "core:qos-utility", DispatchQueue(label: "poll.qos.utility", qos: .utility), .low,
        QOS_CLASS_UTILITY
      ),
      (
        "core:qos-inherited", DispatchQueue(label: "poll.qos.inherited"), .system,
        QOS_CLASS_USER_INITIATED
      ),
    ]
    for (id, queue, priority, expected) in queues {
      let ran = expectation(description: "\(id) ran")
      scheduler.scheduleOnce(id, afterMs: 0, priority: priority, on: queue) {
        XCTAssertEqual(qos_class_self(), expected, id)
        ran.fulfill()
      }
      wait(for: [ran], timeout: 5)
    }
  }

  /// The pairing every registration is held to: a wake-up the user waits on
  /// never rides a queue the kernel starves first. The queue's own class is
  /// what counts, so one without a class is served by the clock's.
  func testASystemOrHighRegistrationIsStarvedByAUtilityQueue() {
    typealias Priority = PollScheduler.Priority
    for priority in Priority.allCases {
      let waitedOn = priority == .system || priority == .high
      XCTAssertEqual(PollScheduler.starves(priority, on: .utility), waitedOn, "\(priority)")
      XCTAssertEqual(PollScheduler.starves(priority, on: .background), waitedOn, "\(priority)")
      for served: DispatchQoS.QoSClass in [
        .userInteractive, .userInitiated, .default, .unspecified,
      ] {
        XCTAssertFalse(PollScheduler.starves(priority, on: served), "\(priority) \(served)")
      }
    }
    XCTAssertTrue(
      PollScheduler.starves(.high, on: DispatchQueue(label: "poll.starved", qos: .utility)))
    XCTAssertFalse(PollScheduler.starves(.system, on: DispatchQueue(label: "poll.inherits")))
    // The main queue declares no class: the one it reports is how the process
    // was launched (a CI runner starts it at utility), which no registration
    // chose, so none on it is judged.
    XCTAssertFalse(PollScheduler.starves(.system, on: DispatchQueue.main))
    XCTAssertFalse(PollScheduler.starves(.high, on: DispatchQueue.main))
  }

  func testADeadlineRegistrationRunsOnceAndIsDropped() {
    // A client whose wake-ups are irregular — the status bar's next deadline
    // is the earliest of its job intervals, cycle rotations and pending
    // output — re-registers each time instead of owning a timer.
    let plan = PollScheduler.plan(
      nowMs: 2_000,
      clients: [
        PollScheduler.ClientState(
          id: "once", intervalMs: 500, nextAtMs: 2_000, busy: false, priority: .high,
          repeats: false),
        client("steady", every: 1000, at: 2_500),
      ])
    XCTAssertEqual(plan.fire, ["once"])
    XCTAssertEqual(plan.expired, ["once"])
    // A one-shot never re-arms itself.
    XCTAssertTrue(plan.rescheduled.isEmpty)
    XCTAssertEqual(plan.nextWakeupMs, 2_500)
  }

  func testTheTightestPriorityOnAWakeupSetsItsSlack() {
    // Slack is what lets unrelated wake-ups collapse into one, but a lax
    // client must never loosen a demanding one riding the same tick.
    let plan = PollScheduler.plan(
      nowMs: 0,
      clients: [
        PollScheduler.ClientState(
          id: "background", intervalMs: 1000, nextAtMs: 1_000, busy: false, priority: .low),
        PollScheduler.ClientState(
          id: "probe", intervalMs: 1000, nextAtMs: 1_000, busy: false, priority: .system),
      ])
    XCTAssertEqual(plan.nextWakeupMs, 1_000)
    XCTAssertEqual(plan.leewayMs, PollScheduler.Priority.system.leewayMs)

    // A later, laxer deadline keeps its own generous slack.
    let lax = PollScheduler.plan(
      nowMs: 0,
      clients: [
        PollScheduler.ClientState(
          id: "background", intervalMs: 1000, nextAtMs: 1_000, busy: false, priority: .low)
      ])
    XCTAssertEqual(lax.leewayMs, PollScheduler.Priority.low.leewayMs)
    XCTAssertLessThan(
      PollScheduler.Priority.system.leewayMs, PollScheduler.Priority.low.leewayMs)
    XCTAssertEqual(
      PollScheduler.Priority.allCases.sorted(),
      [.system, .high, .normal, .low])
  }

  func testDeadlineRegistrationsFireAndReplaceTheirPendingWakeup() {
    let scheduler = PollScheduler()
    let queue = DispatchQueue(label: "poll.once.tests")
    let fired = expectation(description: "deadline fires once")
    scheduler.scheduleOnce("core:once", afterMs: 60, priority: .high, on: queue) {
      fired.fulfill()
    }
    wait(for: [fired], timeout: 5)

    // Firing drops it, so nothing is left registered.
    let empty = expectation(description: "registration dropped")
    scheduler.registeredIDs {
      XCTAssertTrue($0.isEmpty)
      empty.fulfill()
    }
    wait(for: [empty], timeout: 5)

    // Re-arming the same id replaces the pending deadline rather than
    // stacking a second one.
    let again = expectation(description: "re-armed deadline fires once")
    again.expectedFulfillmentCount = 1
    again.assertForOverFulfill = true
    scheduler.scheduleOnce("core:once", afterMs: 5_000, priority: .normal, on: queue) {
      again.fulfill()
    }
    scheduler.scheduleOnce("core:once", afterMs: 60, priority: .normal, on: queue) {
      again.fulfill()
    }
    wait(for: [again], timeout: 5)
  }

  // MARK: - Re-armable deadlines

  private func registeredIDs(_ scheduler: PollScheduler) -> [String] {
    let listed = DispatchSemaphore(value: 0)
    var ids: [String] = []
    scheduler.registeredIDs {
      ids = $0
      listed.signal()
    }
    listed.wait()
    return ids
  }

  /// A debounce re-arms one registration per event; only the last arming
  /// runs, and it leaves nothing registered behind it.
  func testAPollDeadlineRunsOnlyItsLatestArming() {
    let scheduler = PollScheduler()
    let queue = DispatchQueue(label: "poll.deadline.tests")
    let deadline = PollDeadline("core:debounce", priority: .normal, on: queue, scheduler: scheduler)
    let fired = expectation(description: "the latest arming runs once")
    fired.assertForOverFulfill = true
    var runs: [Int] = []
    queue.sync {
      for arming in 1...3 {
        deadline.arm(afterMs: 40) {
          runs.append(arming)
          fired.fulfill()
        }
      }
    }
    wait(for: [fired], timeout: 5)
    queue.sync { XCTAssertEqual(runs, [3]) }
    XCTAssertEqual(registeredIDs(scheduler), [])
    queue.sync { XCTAssertFalse(deadline.isArmed) }
  }

  /// Two deadlines can carry one id across replacements of their owner — a
  /// watcher recreated under the same name. The old one's release, on cancel
  /// or deinit, must not drop the registration its successor armed.
  func testADeadlineReleasesOnlyItsOwnRegistration() {
    let scheduler = PollScheduler()
    let queue = DispatchQueue(label: "poll.owner.tests")
    let fired = expectation(description: "the successor's arming runs")
    var old: PollDeadline? = PollDeadline(
      "core:shared", priority: .normal, on: queue, scheduler: scheduler)
    let new = PollDeadline("core:shared", priority: .normal, on: queue, scheduler: scheduler)
    queue.sync {
      old?.arm(afterMs: 5_000) { XCTFail("the replaced deadline must not run") }
      new.arm(afterMs: 40) { fired.fulfill() }
    }
    XCTAssertEqual(registeredIDs(scheduler), ["core:shared"])
    queue.sync { old?.cancel() }
    XCTAssertEqual(registeredIDs(scheduler), ["core:shared"], "the successor keeps its wake-up")
    old = nil
    XCTAssertEqual(registeredIDs(scheduler), ["core:shared"], "and survives the old deinit")
    wait(for: [fired], timeout: 5)
    XCTAssertEqual(registeredIDs(scheduler), [])
  }

  /// Cancelling releases the registration, so a cancelled debounce costs no
  /// wake-up; a fire already on its way to the queue is dropped as stale.
  func testCancellingAPollDeadlineReleasesItsWakeup() {
    let scheduler = PollScheduler()
    let queue = DispatchQueue(label: "poll.deadline.cancel.tests")
    let deadline = PollDeadline("core:grace", priority: .low, on: queue, scheduler: scheduler)
    let dropped = expectation(description: "a cancelled deadline never runs")
    dropped.isInverted = true
    queue.sync { deadline.arm(afterMs: 5_000) { dropped.fulfill() } }
    XCTAssertEqual(registeredIDs(scheduler), ["core:grace"])
    queue.sync { deadline.cancel() }
    XCTAssertEqual(registeredIDs(scheduler), [])

    // Cancel from the handler queue while the zero-delay fire is in flight:
    // holding the queue, arm, wait until the scheduler fired (dropping the
    // one-shot registration and handing the fire to this very queue, where
    // it waits behind this block), then cancel. Ordering the race this way
    // is what made it deterministic; a cancel sent afterwards could lose it.
    queue.sync {
      deadline.arm(afterMs: 0) { dropped.fulfill() }
      let fired = Date().addingTimeInterval(5)
      while !registeredIDs(scheduler).isEmpty, Date() < fired { usleep(1_000) }
      XCTAssertEqual(registeredIDs(scheduler), [], "the fire is in flight")
      deadline.cancel()
    }
    wait(for: [dropped], timeout: 0.3)
  }

  // MARK: - Suspension

  func testTheGateHoldsWhileAnyReasonRemainsAndResumesOnTheLast() {
    var gate = PollScheduler.Gate()
    XCTAssertFalse(gate.isSuspended)
    XCTAssertEqual(gate.set(.screens, active: true), .suspended)
    // A second reason neither re-suspends nor lets a lone release resume.
    XCTAssertEqual(gate.set(.session, active: true), .unchanged)
    XCTAssertEqual(gate.set(.screens, active: true), .unchanged)
    XCTAssertEqual(gate.set(.screens, active: false), .unchanged)
    XCTAssertTrue(gate.isSuspended)
    // Releasing a reason that never held is not a transition.
    XCTAssertEqual(gate.set(.systemSleep, active: false), .unchanged)
    XCTAssertEqual(gate.set(.session, active: false), .resumed)
    XCTAssertFalse(gate.isSuspended)
    XCTAssertEqual(gate.set(.session, active: false), .unchanged)
  }

  func testResumeRunsEveryOverdueClientOnceAndReturnsItToTheGrid() {
    // A registration that missed forty ticks while the displays slept is
    // owed one catch-up tick, not forty.
    let plan = PollScheduler.plan(
      nowMs: 45_300,
      clients: [
        client("sampler", every: 1000, at: 5_000),
        PollScheduler.ClientState(
          id: "deadline", intervalMs: 20_000, nextAtMs: 20_000, busy: false, repeats: false),
        client("later", every: 60_000, at: 60_000),
      ])
    XCTAssertEqual(plan.fire, ["deadline", "sampler"])
    XCTAssertEqual(plan.rescheduled, ["sampler": 46_000])
    XCTAssertEqual(plan.expired, ["deadline"])
    XCTAssertEqual(plan.nextWakeupMs, 46_000)
  }

  func testASuspendedSchedulerFiresNothingUntilItResumes() {
    let scheduler = PollScheduler()
    let queue = DispatchQueue(label: "poll.suspend.tests")
    scheduler.setSuspended(true, reason: .screens)
    let held = expectation(description: "nothing fires while suspended")
    held.isInverted = true
    let resumed = expectation(description: "the catch-up tick fires after resuming")
    resumed.assertForOverFulfill = false
    let caughtUp = expectation(description: "the overdue deadline fires once after resuming")
    caughtUp.assertForOverFulfill = true
    var suspended = true
    scheduler.register("core:held", everyMs: 50, priority: .low, on: queue) {
      if suspended { held.fulfill() } else { resumed.fulfill() }
    }
    scheduler.scheduleOnce("core:held.once", afterMs: 60, priority: .low, on: queue) {
      if suspended { held.fulfill() } else { caughtUp.fulfill() }
    }
    wait(for: [held], timeout: 0.4)
    queue.sync { suspended = false }
    scheduler.setSuspended(false, reason: .screens)
    // Both overdue registrations run in the catch-up tick.
    wait(for: [resumed, caughtUp], timeout: 5)
    scheduler.unregister("core:held")
  }

  /// A deadline that is already due when it is registered — a zero delay, or
  /// an uptime deadline that passed while its arm was computed — fires at
  /// once rather than never.
  func testADeadlineAlreadyDueAtRegistrationFiresAtOnce() {
    let scheduler = PollScheduler()
    let queue = DispatchQueue(label: "poll.due.tests")
    let fired = expectation(description: "a zero-delay deadline fires")
    scheduler.scheduleOnce("core:due", afterMs: 0, priority: .normal, on: queue) {
      fired.fulfill()
    }
    wait(for: [fired], timeout: 2)
  }

  func testTheSharedClockUsesTheContinuousMonotonicClock() {
    // Compare readings of the same timebase; distinct macOS clocks need not
    // have comparable origins or adjustment histories.
    let before = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
    let now = PollScheduler.continuousNowMs()
    let after = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
    XCTAssertGreaterThanOrEqual(now, Int(before))
    XCTAssertLessThanOrEqual(now, Int(after))
  }

  // MARK: - The plugin-facing registration

  func testPluginPollRegistrationsDecodeKindPeriodAndPriority() throws {
    let registrations: [String: ProtocolV1.TimerSpec] = [
      "sample": .every(seconds: 1, priority: .high),
      "discover": .every(seconds: 30.5, priority: .low),
      "settle": .after(seconds: 0.3, priority: .normal),
    ]
    let encoded = ProtocolV1.StateSetPayload.timers(registrations: registrations).encodeBinary()
    guard case .timers(let decoded) = try ProtocolV1.StateSetPayload.decodeBinary(encoded) else {
      XCTFail("expected timers state payload")
      return
    }
    XCTAssertEqual(
      PluginWireCodec.timerRegistrations(from: decoded),
      [
        "sample": .init(kind: .every, ms: 1_000, priority: .high),
        "discover": .init(kind: .every, ms: 30_500, priority: .low),
        "settle": .init(kind: .after, ms: 300, priority: .normal),
      ])
    XCTAssertEqual(PluginWireCodec.timerRegistrations(from: [:]), [:])
    // Wire TimerPriority only allows high/normal/low (tags 0, 1, 2); an invalid tag
    // (e.g., claiming core-only system priority) fails binary decode.
    var badPriorityWriter = ProtocolV1.BinaryWriter()
    badPriorityWriter.writeU8(0)  // TimerSpec.every
    badPriorityWriter.writeF64(0.08)
    badPriorityWriter.writeU8(3)  // invalid TimerPriority tag
    XCTAssertThrowsError(try ProtocolV1.TimerSpec.decodeBinary(badPriorityWriter.finish()))
    XCTAssertNil(
      PluginWireCodec.timerRegistrations(from: [
        "d0": .after(seconds: 1e300, priority: .low)
      ]))
  }

  func testPluginDeadlinesFireOnceAndAreReArmedOnlyByANewOrChangedEntry() {
    typealias Process = PluginProcess
    typealias Registration = PluginProcess.PollRegistration
    let settle = Registration(kind: .after, ms: 300, priority: .normal)
    let sample = Registration(kind: .every, ms: 1_000, priority: .high)
    // A new set arms what is new or changed and releases what left.
    var plan = Process.pollPlan(
      current: [:], fired: [], next: ["d0": settle, "i0": sample])
    XCTAssertEqual(plan.arm, ["d0": settle, "i0": sample])
    XCTAssertEqual(plan.release, [])
    // Repeating a pending deadline unchanged keeps it pending.
    plan = Process.pollPlan(
      current: ["d0": settle, "i0": sample], fired: [], next: ["d0": settle, "i0": sample])
    XCTAssertEqual(plan.arm, [:])
    // Repeating a deadline that already fired does not fire it again.
    plan = Process.pollPlan(
      current: ["d0": settle, "i0": sample], fired: ["d0"], next: ["d0": settle, "i0": sample])
    XCTAssertEqual(plan.arm, [:])
    XCTAssertEqual(plan.fired, ["d0"])
    // A changed deadline arms afresh; a dropped one is released and forgotten.
    let later = Registration(kind: .after, ms: 500, priority: .normal)
    plan = Process.pollPlan(
      current: ["d0": settle, "i0": sample], fired: ["d0"], next: ["d0": later])
    XCTAssertEqual(plan.arm, ["d0": later])
    XCTAssertEqual(plan.release, ["i0"])
    XCTAssertEqual(plan.fired, [])
    // A changed priority re-registers the cadence.
    let lax = Registration(kind: .every, ms: 1_000, priority: .low)
    plan = Process.pollPlan(current: ["i0": sample], fired: [], next: ["i0": lax])
    XCTAssertEqual(plan.arm, ["i0": lax])
  }

  func testPollClientIDsAreNamespacedPerPluginAndTimer() {
    XCTAssertEqual(
      PluginProcess.pollClientID(pluginID: "cpu", name: "i0"), "plugin:cpu:i0")
    XCTAssertNotEqual(
      PluginProcess.pollClientID(pluginID: "cpu", name: "i0"),
      PluginProcess.pollClientID(pluginID: "memory", name: "i0"))
  }

  /// A later demanding client falling inside an earlier lax client's leeway
  /// window must tighten the armed wake-up's leeway so the lax registration
  /// can never delay the demanding one.
  func testLaterDemandingClientInsideLeewayWindowTightensWakeupAndPlan() {
    let low = PollScheduler.ClientState(
      id: "background", intervalMs: 2_000, nextAtMs: 1_000, busy: false, priority: .low)
    let high = PollScheduler.ClientState(
      id: "clock", intervalMs: 1_000, nextAtMs: 1_100, busy: false, priority: .high)
    let system = PollScheduler.ClientState(
      id: "probe", intervalMs: 80, nextAtMs: 1_080, busy: false, priority: .system)
    let farSystem = PollScheduler.ClientState(
      id: "far", intervalMs: 80, nextAtMs: 2_500, busy: false, priority: .system)

    // .low (1000 ms leeway) at 1000 + .high (25 ms) at 1100 -> must tighten to 25 ms.
    let lowAndHigh = PollScheduler.wakeup(clients: [low, high])
    XCTAssertEqual(lowAndHigh?.atMs, 1_000)
    XCTAssertEqual(lowAndHigh?.leewayMs, PollScheduler.Priority.high.leewayMs)
    let planLowAndHigh = PollScheduler.plan(nowMs: 0, clients: [low, high])
    XCTAssertEqual(planLowAndHigh.nextWakeupMs, 1_000)
    XCTAssertEqual(planLowAndHigh.leewayMs, PollScheduler.Priority.high.leewayMs)

    // .low at 1000 + .system (5 ms) at 1080 -> must tighten to 5 ms regardless of order.
    for order in [[low, system], [system, low]] {
      let wakeup = PollScheduler.wakeup(clients: order)
      XCTAssertEqual(wakeup?.atMs, 1_000)
      XCTAssertEqual(wakeup?.leewayMs, PollScheduler.Priority.system.leewayMs)
      let plan = PollScheduler.plan(nowMs: 0, clients: order)
      XCTAssertEqual(plan.nextWakeupMs, 1_000)
      XCTAssertEqual(plan.leewayMs, PollScheduler.Priority.system.leewayMs)
    }

    // A .system client outside the 1000 ms window (2500 > 1000 + 1000) does not tighten it.
    let outside = PollScheduler.wakeup(clients: [low, farSystem])
    XCTAssertEqual(outside?.atMs, 1_000)
    XCTAssertEqual(outside?.leewayMs, PollScheduler.Priority.low.leewayMs)
    let planOutside = PollScheduler.plan(nowMs: 0, clients: [low, farSystem])
    XCTAssertEqual(planOutside.leewayMs, PollScheduler.Priority.low.leewayMs)

    // When a .normal client shares the earliest tick (100 ms leeway), the window
    // is [1000, 1100], so a .system client at 1500 is outside it while one at 1050 is inside.
    let normalAtEarliest = PollScheduler.ClientState(
      id: "normal", intervalMs: 1_000, nextAtMs: 1_000, busy: false, priority: .normal)
    let systemAt1500 = PollScheduler.ClientState(
      id: "probe-far", intervalMs: 80, nextAtMs: 1_500, busy: false, priority: .system)
    let systemAt1050 = PollScheduler.ClientState(
      id: "probe-near", intervalMs: 80, nextAtMs: 1_050, busy: false, priority: .system)
    XCTAssertEqual(
      PollScheduler.wakeup(clients: [low, normalAtEarliest, systemAt1500])?.leewayMs,
      PollScheduler.Priority.normal.leewayMs)
    XCTAssertEqual(
      PollScheduler.wakeup(clients: [low, normalAtEarliest, systemAt1050])?.leewayMs,
      PollScheduler.Priority.system.leewayMs)
  }

  /// Registering a tighter-priority client at the same deadline (or inside the
  /// armed leeway window) must re-schedule the timer with the tighter leeway,
  /// and unregistering it relaxes the timer back.
  func testRearmReschedulesTimerWhenLeewayTightensAtSameDeadline() {
    // Fixed clock far in the future so the live timer never fires during assertions.
    let scheduler = PollScheduler(clock: { 10_000 })
    let queue = DispatchQueue(label: "poll.rearm.leeway.tests")
    func armed() -> (atMs: Int, leewayMs: Int)? {
      scheduler.armedScheduleForTesting
    }

    scheduler.register("core:lax", everyMs: 60_000, priority: .low, on: queue) {}
    let initial = armed()
    XCTAssertEqual(initial?.atMs, 60_000)
    XCTAssertEqual(initial?.leewayMs, PollScheduler.Priority.low.leewayMs)

    // Same deadline (60_000), much tighter priority (.system): timer must re-arm at 5 ms leeway.
    scheduler.register("core:tight", everyMs: 60_000, priority: .system, on: queue) {}
    let tightened = armed()
    XCTAssertEqual(tightened?.atMs, 60_000)
    XCTAssertEqual(tightened?.leewayMs, PollScheduler.Priority.system.leewayMs)

    // Dropping the tight client relaxes the timer back to .low leeway.
    scheduler.unregister("core:tight")
    let relaxed = armed()
    XCTAssertEqual(relaxed?.atMs, 60_000)
    XCTAssertEqual(relaxed?.leewayMs, PollScheduler.Priority.low.leewayMs)

    // A later .high client inside the .low leeway window (60_500 <= 60_000 + 1_000)
    // must also tighten the armed timer even though atMs stays 60_000.
    scheduler.scheduleOnce("core:soon", afterMs: 50_500, priority: .high, on: queue) {}
    let crossClientTightened = armed()
    XCTAssertEqual(crossClientTightened?.atMs, 60_000)
    XCTAssertEqual(crossClientTightened?.leewayMs, PollScheduler.Priority.high.leewayMs)

    scheduler.unregister("core:lax")
    scheduler.unregister("core:soon")
    XCTAssertNil(armed())
  }
}

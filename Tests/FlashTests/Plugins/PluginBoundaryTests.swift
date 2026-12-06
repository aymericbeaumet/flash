import Foundation
import XCTest

@testable import flash

final class PluginBoundaryTests: XCTestCase {
  func testFrameEnvelopeRejectsMalformedHeadersAndContradictoryShapes() throws {
    func rawHeaderBytes(
      payloadLength: UInt32 = 0, flags: UInt16 = 0, kind: UInt8, methodTag: UInt8 = 0,
      callID: UInt64 = 0
    ) -> [UInt8] {
      var writer = ProtocolV1.BinaryWriter(capacity: ProtocolV1.FrameHeader.byteCount)
      writer.writeU32(payloadLength)
      writer.writeU16(flags)
      writer.writeU8(kind)
      writer.writeU8(methodTag)
      writer.writeU64(callID)
      return writer.bytes
    }

    // Invalid 16-byte headers are rejected before any payload decode.
    for badHeader in [
      rawHeaderBytes(
        flags: 1, kind: ProtocolV1.FrameKind.call.rawValue,
        methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 1),
      rawHeaderBytes(kind: 99, callID: 1),
      rawHeaderBytes(
        kind: ProtocolV1.FrameKind.replyOk.rawValue,
        methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 0),
      rawHeaderBytes(
        kind: ProtocolV1.FrameKind.replyOk.rawValue, methodTag: 255, callID: 1),
      rawHeaderBytes(
        payloadLength: 1, kind: ProtocolV1.FrameKind.replyUnhandled.rawValue,
        methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 1),
      rawHeaderBytes(
        kind: ProtocolV1.FrameKind.cancel.rawValue,
        methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 1),
      rawHeaderBytes(
        payloadLength: 1, kind: ProtocolV1.FrameKind.cancel.rawValue, callID: 1),
      rawHeaderBytes(
        kind: ProtocolV1.FrameKind.stateSet.rawValue, callID: 1),
      rawHeaderBytes(
        kind: ProtocolV1.FrameKind.stateSet.rawValue,
        methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 0),
    ] {
      XCTAssertThrowsError(try ProtocolV1.FrameHeader.decodeBytes(badHeader))
    }

    func socketFrame(
      kind: ProtocolV1.FrameKind, methodTag: UInt8 = 0, callID: UInt64 = 0, payload: Data
    ) -> PluginSocketFrame {
      let header = ProtocolV1.FrameHeader(
        payloadLength: UInt32(payload.count), flags: 0, kind: kind, methodTag: methodTag,
        callID: callID)
      return PluginSocketFrame(header: header, payload: payload)
    }

    let zeroCallID = socketFrame(
      kind: .replyOk, methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 0,
      payload: ProtocolV1.PingReply(ok: true).encodeBinary())
    let zeroDeadline = socketFrame(
      kind: .call, methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 1,
      payload: ProtocolV1.CallPayload(deadlineMs: 0, trace: nil, params: Data()).encodeBinary())
    let badTrace = socketFrame(
      kind: .call, methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 1,
      payload: ProtocolV1.CallPayload(deadlineMs: 100, trace: "BAD TRACE!", params: Data())
        .encodeBinary())
    let truncatedCall = socketFrame(
      kind: .call, methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 1,
      payload: Data([0x01]))
    let blankError = socketFrame(
      kind: .replyError, methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 1,
      payload: ProtocolV1.ReplyErrorPayload(message: "   ").encodeBinary())
    let badPerformReply = socketFrame(
      kind: .replyOk, methodTag: ProtocolV1.MethodTag.perform.rawValue, callID: 1,
      payload: Data([0xFF]))
    let emptyCatalogSource = socketFrame(
      kind: .stateSet,
      payload: ProtocolV1.StateSetPayload.catalog(source: "", items: []).encodeBinary())
    let emptySubRule = socketFrame(
      kind: .sub,
      payload: ProtocolV1.SubPayload(rules: [ProtocolV1.EventRule(event: "")]).encodeBinary())
    let badSubPID = socketFrame(
      kind: .sub,
      payload: ProtocolV1.SubPayload(rules: [ProtocolV1.EventRule(event: "core:ax.changed", pid: 0)]
      )
      .encodeBinary())
    let unknownEvent = socketFrame(
      kind: .event,
      payload: ProtocolV1.EventPayload(name: "unknown:event", payload: .object([:])).encodeBinary())

    for badFrame in [
      zeroCallID, zeroDeadline, badTrace, truncatedCall, blankError, badPerformReply,
      emptyCatalogSource, emptySubRule, badSubPID, unknownEvent,
    ] {
      XCTAssertThrowsError(try PluginWireCodec.decodeFrame(badFrame, strictConformance: true))
    }

    let encoded = try PluginWireCodec.encodeFrame(
      .replyOk(id: 1, method: .ping, payload: ProtocolV1.PingReply(ok: true).encodeBinary()))
    let ok = try PluginWireCodec.decodeFrame(encoded, strictConformance: true)
    if case .replyOk(let id, let method, let payload) = ok {
      XCTAssertEqual(id, 1)
      XCTAssertEqual(method, .ping)
      XCTAssertTrue(try ProtocolV1.PingReply.decodeBinary(payload).ok)
    } else {
      XCTFail("expected replyOk, got \(ok)")
    }
  }

  func testStatusObservedPayloadsTheHostBuildsAreSortedUniqueAndDeclared() throws {
    for (observed, declared, expected) in [
      (Set(["", "b", "a", "x"]), ["", "a", "b"], ["a", "b"]),
      (Set<String>(), ["a"], []),
      (Set(["a"]), [], []),
      (Set(["b", "a", "undeclared"]), ["b", "a", "c"], ["a", "b"]),
    ] {
      let segments = PluginProcess.statusObservedSegments(observed, declared: declared)
      XCTAssertEqual(segments, expected)
      let payload = ProtocolV1.StatusObservedPayload(segments: segments).encodeBinary()
      let roundTrip = try ProtocolV1.StatusObservedPayload.decodeBinary(payload)
      XCTAssertEqual(roundTrip.segments, expected)
    }
  }

  func testAXChangedPayloadsAndCoalescingKeysMatchProtocolV1() throws {
    for notification in AppMonitor.observedNotifications {
      let event = PluginEvent.axChanged(pid: 42, notification: notification, bundleID: nil)
      XCTAssertEqual(event.name, "core:ax.changed")
      XCTAssertEqual(event.pid, 42)
      XCTAssertEqual(event.payload["notification"] as? String, notification)
      XCTAssertEqual(
        PluginProtocol.coalescingKey(
          eventName: event.name, pid: event.pid,
          notification: event.payload["notification"] as? String),
        "core:ax.changed\u{0}42\u{0}\(notification)")
    }
  }

  func testTimerRegistrationsValidateBoundsAndPriorities() throws {
    let valid: [String: ProtocolV1.TimerSpec] = [
      "refresh": .every(seconds: 0.5, priority: .normal),
      "once": .after(seconds: 0.05, priority: .high),
    ]
    let decoded = try XCTUnwrap(PluginWireCodec.timerRegistrations(from: valid))
    XCTAssertEqual(decoded.count, 2)
    XCTAssertEqual(decoded["refresh"]?.priority, .normal)
    XCTAssertEqual(decoded["once"]?.kind, .after)

    let belowFloor: [String: ProtocolV1.TimerSpec] = [
      "fast": .every(seconds: 0.01, priority: .low)
    ]
    XCTAssertNil(PluginWireCodec.timerRegistrations(from: belowFloor))
  }

  func testLifecycleRejectsOldAttemptEventsAndExpiresFailuresByClock() {
    var lifecycle = PluginLifecycle()
    func send(_ event: PluginLifecycle.Event, at now: TimeInterval = 0) -> [PluginLifecycle.Effect]
    {
      lifecycle.transition(
        event, now: now, restartLimit: 2, restartWindow: 10, restartDelay: { $0 + 1 })
    }
    XCTAssertEqual(send(.start(resident: true)), [.start(1)])
    XCTAssertEqual(send(.installed(1)), [])
    XCTAssertEqual(send(.initialized(1)), [])
    XCTAssertEqual(send(.interrupted(1)), [.teardown, .retry(1, 1)])
    XCTAssertEqual(send(.retry(1)), [.start(2)])
    XCTAssertEqual(send(.installed(1)), [])
    XCTAssertEqual(lifecycle.state, .installing)
    XCTAssertEqual(send(.installed(2)), [])
    XCTAssertEqual(send(.initialized(2)), [])
    XCTAssertEqual(send(.interrupted(2), at: 11), [.teardown, .retry(2, 1)])
    XCTAssertEqual(send(.stop), [.teardown])
    XCTAssertEqual(send(.retry(2)), [])
    XCTAssertEqual(send(.initialized(2)), [])
    XCTAssertEqual(lifecycle.state, .stopped)
  }

  func testReloadInvalidatesBackoffBeforeStartingReplacement() {
    var lifecycle = PluginLifecycle()
    func send(_ event: PluginLifecycle.Event) -> [PluginLifecycle.Effect] {
      lifecycle.transition(
        event, now: 0, restartLimit: 2, restartWindow: 10, restartDelay: { _ in 1 })
    }
    _ = send(.start(resident: true))
    _ = send(.interrupted(1))
    XCTAssertEqual(send(.reload(resident: true)), [.teardown, .start(3)])
    XCTAssertEqual(send(.retry(1)), [])
    XCTAssertEqual(lifecycle.generation, 3)
  }

  /// A `publish_then_exit` child that exits 0 while running completed its
  /// run: the reducer rests in `published`, keeps the catalog (no park) and
  /// records no failure, so there is no backoff and no budget to exhaust.
  func testACompletedRunRestsPublishedWithoutAFailure() {
    var lifecycle = PluginLifecycle()
    func send(_ event: PluginLifecycle.Event) -> [PluginLifecycle.Effect] {
      lifecycle.transition(
        event, now: 0, restartLimit: 2, restartWindow: 10, restartDelay: { _ in 1 })
    }
    XCTAssertEqual(send(.start(resident: true)), [.start(1)])
    XCTAssertEqual(send(.completed(1)), [], "a child that has not initialized has not run")
    _ = send(.installed(1))
    _ = send(.initialized(1))
    XCTAssertEqual(send(.completed(0)), [], "a stale token belongs to no attempt")
    XCTAssertEqual(send(.completed(1)), [.teardown, .rest])
    XCTAssertEqual(lifecycle.state, .published)
    XCTAssertEqual(lifecycle.runtimeState, .published)
    XCTAssertTrue(lifecycle.failures.isEmpty, "a completed run is not a failure")
    XCTAssertEqual(lifecycle.generation, 2, "the attempt is over: its late work is invalidated")
    XCTAssertEqual(send(.interrupted(2)), [], "nothing runs that could be interrupted")
    XCTAssertEqual(send(.activate), [], "only a reload runs a published plugin again")
    XCTAssertEqual(send(.start(resident: true)), [])
    XCTAssertEqual(lifecycle.state, .published)
    XCTAssertEqual(send(.reload(resident: true)), [.teardown, .start(4)])
    _ = send(.installed(4))
    _ = send(.initialized(4))
    XCTAssertEqual(send(.interrupted(4)), [.teardown, .retry(4, 1)], "a crash still backs off")
    XCTAssertEqual(send(.stop), [.teardown])
    XCTAssertEqual(send(.completed(5)), [], "stopped stays stopped")
    XCTAssertEqual(lifecycle.state, .stopped)
  }

  func testPublishedPluginsAnswerPerformsUnhandled() {
    for onDemand in [false, true] {
      XCTAssertEqual(
        PluginLifecycle.performRoute(state: .published, onDemand: onDemand), .unhandled)
    }
  }

  func testStderrFloodBeforeTheHandshakeReplyNeverWedgesTheTransport() throws {
    let fixture = try PluginFixtureKit.make(
      id: "stderrflood",
      manifest: PluginFixtureKit.manifest(id: "stderrflood"),
      script: PluginFixtureKit.script(
        onHandshake: """
          sys.stderr.write("x" * 262144)
          sys.stderr.flush()
          \(PluginFixtureKit.handshakeOK)
          """))
    defer { fixture.cleanup() }
    let process = PluginProcess(
      root: fixture.root,
      manifest: try PluginManifest.load(from: fixture.root),
      origin: .official,
      baseDataDir: fixture.baseDataDir,
      watchFiles: false)
    process.start()
    waitUntilTrue("running after a 256 KiB stderr flood") {
      process.runtimeStateSnapshot() == .running
    }
    process.stopAndWait(reason: "test")
  }

  /// A child that briefly stops reading its socket must not be restarted for a
  /// burst of pure state signals: while a replacement event waits unsent, a
  /// newer one with the same coalescing key replaces it.
  func testReplacementEventBurstToAStalledChildCoalescesInsteadOfOverflowing() throws {
    let fixture = try PluginFixtureKit.make(
      id: "stalled",
      manifest: PluginFixtureKit.manifest(id: "stalled", extra: #""listen": ["core:*"]"#),
      script: PluginFixtureKit.script(
        onHandshake: """
          \(PluginFixtureKit.handshakeOK)
          while not os.path.exists(os.path.join(D, "go")):
            time.sleep(0.02)
          """,
        onEvent: #"record("events", raw_json)"#))
    defer { fixture.cleanup() }
    let process = PluginProcess(
      root: fixture.root,
      manifest: try PluginManifest.load(from: fixture.root),
      origin: .official,
      baseDataDir: fixture.baseDataDir,
      watchFiles: false)
    process.start()
    defer { process.stopAndWait(reason: "test") }
    waitUntilTrue("running") { process.runtimeStateSnapshot() == .running }

    let burst = 4 * PluginProtocol.maxOutboundFrames * 8
    var latest: [String: Int] = [:]
    for sequence in 0..<burst {
      let pid = 100 + sequence % 3
      let notification = sequence % 2 == 0 ? "AXValueChanged" : "AXTitleChanged"
      latest["\(pid) \(notification)"] = sequence
      process.sendEvent(
        PluginEvent(
          name: "core:ax.changed",
          payload: ["notification": notification, "pid": pid, "sequence": sequence],
          bundleID: "dev.flash.stalled",
          pid: pid_t(pid)))
      if sequence % 1_000 == 0 {
        process.sendEvent(
          PluginEvent(
            name: "core:apps.launched", payload: ["sequence": sequence], bundleID: nil))
      }
    }
    process.sendEvent(
      PluginEvent(name: "core:apps.launched", payload: ["sequence": burst], bundleID: nil))
    process.drainLifecycleQueue()
    FileManager.default.createFile(
      atPath: fixture.dataDir.appendingPathComponent("go").path, contents: Data())

    func delivered() -> [[String: Any]] {
      guard
        let text = try? String(
          contentsOf: fixture.dataDir.appendingPathComponent("events"), encoding: .utf8)
      else { return [] }
      return text.split(separator: "\n").compactMap {
        try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
      }
    }
    func sequence(_ event: [String: Any]) -> Int? {
      (event["payload"] as? [String: Any])?["sequence"] as? Int
    }
    waitUntilTrue("the burst's final marker") {
      delivered().contains {
        $0["name"] as? String == "core:apps.launched" && sequence($0) == burst
      }
    }
    XCTAssertEqual(fixture.spawnCount(), 1, "the stalled child was never restarted")
    XCTAssertEqual(process.runtimeStateSnapshot(), .running)
    XCTAssertNil(process.statusSnapshot().lastError)

    let events = delivered()
    let ordered = events.compactMap(sequence)
    XCTAssertEqual(ordered, ordered.sorted(), "a subsequence of emission order")
    let markers = events.filter { $0["name"] as? String == "core:apps.launched" }
    XCTAssertEqual(
      markers.compactMap(sequence), Array(stride(from: 0, to: burst, by: 1_000)) + [burst],
      "non-replacement events are never coalesced")
    var received: [String: Int] = [:]
    for event in events where event["name"] as? String == "core:ax.changed" {
      let payload = try XCTUnwrap(event["payload"] as? [String: Any])
      let key = "\(payload["pid"] as? Int ?? 0) \(payload["notification"] as? String ?? "")"
      received[key] = sequence(event)
    }
    XCTAssertEqual(received, latest, "the latest event of every key arrives")
    XCTAssertLessThan(events.count, burst / 2, "superseded frames were dropped")
  }

  func testOnlyReplacementEventsCoalesceAndAXChangesKeyByAppAndNotification() {
    func key(_ name: String, pid: pid_t? = nil, notification: String? = nil) -> String? {
      PluginProtocol.coalescingKey(
        eventName: name, pid: pid, notification: notification)
    }
    for name in PluginProtocol.hostEvents
    where !PluginProtocol.replacementEvents.contains(name) {
      XCTAssertNil(key(name, pid: 1), name)
    }
    XCTAssertNil(key("core:poll:tick"))
    XCTAssertEqual(key("core:focus.changed", pid: 1), key("core:focus.changed", pid: 2))
    XCTAssertNotEqual(key("core:focus.changed"), key("core:power.changed"))
    let title = key("core:ax.changed", pid: 7, notification: "AXTitleChanged")
    XCTAssertNotEqual(title, key("core:ax.changed", pid: 7, notification: "AXValueChanged"))
    XCTAssertNotEqual(title, key("core:ax.changed", pid: 8, notification: "AXTitleChanged"))
  }

  func testTransportAdmissionRecoversCapacityWithoutAcceptingStaleReleases() throws {
    var budget = PluginTransportBudget()
    XCTAssertNil(budget.reserve(.readChunks, bytes: 1))
    budget.begin(1)
    let old = try XCTUnwrap(budget.reserve(.writeFrames, bytes: PluginProtocol.maxOutboundBytes))
    XCTAssertNil(budget.reserve(.writeFrames, bytes: 1))
    budget.begin(2)
    let current = try XCTUnwrap(
      budget.reserve(.writeFrames, bytes: PluginProtocol.maxOutboundBytes))
    budget.release(old)
    XCTAssertNil(
      budget.reserve(.writeFrames, bytes: 1), "old child cannot release new child's budget")
    budget.release(current)
    XCTAssertNotNil(budget.reserve(.writeFrames, bytes: PluginProtocol.maxOutboundBytes))
    for _ in 0..<PluginProtocol.maxInboundFrames {
      XCTAssertNotNil(budget.reserve(.readFrames, bytes: 1))
    }
    XCTAssertNil(budget.reserve(.readFrames, bytes: 1), "tiny frames must be bounded by count too")
    XCTAssertTrue(budget.fail(generation: 2))
    XCTAssertFalse(budget.fail(generation: 2), "overflow schedules only one teardown")
    XCTAssertNil(budget.reserve(.readChunks, bytes: 1), "failed transport cannot enqueue more work")
    budget.begin(3)
    XCTAssertFalse(budget.fail(generation: 2))
    XCTAssertNotNil(budget.reserve(.readChunks, bytes: 1))
  }
}

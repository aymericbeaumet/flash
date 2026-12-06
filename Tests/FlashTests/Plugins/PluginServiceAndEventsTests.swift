import Foundation
import XCTest

@testable import flash

final class PluginServiceAndEventsTests: XCTestCase {
  // MARK: - Pure ServiceRegistry security & routing invariants

  func testServiceRegistryEnforcesVisibilityCyclesDepthDeadlinesTaintAndConfirmation() {
    let providers: [ServiceRegistry.Provider] = [
      .init(
        pluginID: "llm",
        declaration: PluginServiceDeclaration(
          interface: "llm.v1", effect: .external, visibility: .public),
        priority: 10),
      .init(
        pluginID: "internal_svc",
        declaration: PluginServiceDeclaration(
          interface: "secret.v1", effect: .readOnly, visibility: .internal),
        priority: 0),
      .init(
        pluginID: "nuke",
        declaration: PluginServiceDeclaration(
          interface: "nuke.v1", effect: .destructive, visibility: .public),
        priority: 0),
      .init(
        pluginID: "reader",
        declaration: PluginServiceDeclaration(
          interface: "read.v1", effect: .readOnly, visibility: .public),
        priority: 0),
    ]
    let now: UInt64 = 1_000_000_000_000

    // 1. Visibility: peer plugin denied on internal service; host allowed.
    XCTAssertEqual(
      ServiceRegistry.evaluateCall(
        callerID: "caller", service: "secret.v1", requestedTimeoutMs: 500, parentContext: nil,
        providers: providers, nowNs: now),
      .failure(.internalService("secret.v1")))
    let hostInternal = ServiceRegistry.evaluateCall(
      callerID: ServiceRegistry.hostOrigin, service: "secret.v1", requestedTimeoutMs: 500,
      parentContext: nil, providers: providers, nowNs: now)
    XCTAssertEqual(try? hostInternal.get().targetPluginID, "internal_svc")

    // 2. Cycle detection: self-call and transitive A -> B -> A rejected.
    XCTAssertEqual(
      ServiceRegistry.evaluateCall(
        callerID: "reader", service: "read.v1", requestedTimeoutMs: 500, parentContext: nil,
        providers: providers, nowNs: now),
      .failure(.cycleDetected(["reader", "reader"])))
    let parentFromA = ProtocolV1.ServiceCallContext(
      origin: "alpha", callChain: ["alpha", "reader"], depth: 1,
      deadlineNs: now + 5_000_000_000, confirmedToken: nil, taint: [])
    XCTAssertEqual(
      ServiceRegistry.evaluateCall(
        callerID: "reader", service: "read.v1", requestedTimeoutMs: 500,
        parentContext: parentFromA, providers: providers, nowNs: now),
      .failure(.cycleDetected(["alpha", "reader", "reader"])))

    // 3. Max depth 4 enforced (depth 5 rejected).
    let deepParent = ProtocolV1.ServiceCallContext(
      origin: "a", callChain: ["a", "b", "c", "d", "e"], depth: 4,
      deadlineNs: now + 5_000_000_000, confirmedToken: nil, taint: [])
    XCTAssertEqual(
      ServiceRegistry.evaluateCall(
        callerID: "e", service: "read.v1", requestedTimeoutMs: 500, parentContext: deepParent,
        providers: providers, nowNs: now),
      .failure(.depthExceeded(5)))

    // 4. Monotonic deadline clamping & expiry rejection.
    let tightParent = ProtocolV1.ServiceCallContext(
      origin: "a", callChain: ["a", "b"], depth: 1,
      deadlineNs: now + 150_000_000, confirmedToken: nil, taint: [])
    let clamped = try? ServiceRegistry.evaluateCall(
      callerID: "b", service: "read.v1", requestedTimeoutMs: 5_000, parentContext: tightParent,
      providers: providers, nowNs: now
    ).get()
    XCTAssertEqual(clamped?.nextContext.deadlineNs, now + 150_000_000)
    XCTAssertEqual(clamped?.effectiveTimeoutMs, 150)

    let expiredParent = ProtocolV1.ServiceCallContext(
      origin: "a", callChain: ["a", "b"], depth: 1,
      deadlineNs: now, confirmedToken: nil, taint: [])
    XCTAssertEqual(
      ServiceRegistry.evaluateCall(
        callerID: "b", service: "read.v1", requestedTimeoutMs: 500, parentContext: expiredParent,
        providers: providers, nowNs: now),
      .failure(.deadlineExceeded))

    // 5. Information-flow taint gate: untrusted_web blocks external without confirmation.
    XCTAssertEqual(
      ServiceRegistry.evaluateCall(
        callerID: "scraper", service: "llm.v1", requestedTimeoutMs: 500, parentContext: nil,
        callerTaint: ["untrusted_web"], confirmedByUser: false, providers: providers, nowNs: now),
      .failure(.taintBlocked(service: "llm.v1", effect: .external, taint: ["untrusted_web"])))

    // Untrusted taint still allowed on read_only services!
    let taintedRead = try? ServiceRegistry.evaluateCall(
      callerID: "scraper", service: "read.v1", requestedTimeoutMs: 500, parentContext: nil,
      callerTaint: ["untrusted_web"], confirmedByUser: false, providers: providers, nowNs: now
    ).get()
    XCTAssertEqual(taintedRead?.nextContext.taint, ["untrusted_web"])

    // Confirmation unblocks tainted external and destructive services, propagating token.
    let confirmedExternal = try? ServiceRegistry.evaluateCall(
      callerID: "scraper", service: "llm.v1", requestedTimeoutMs: 500, parentContext: nil,
      callerTaint: ["untrusted_web"], confirmedByUser: true, providers: providers, nowNs: now
    ).get()
    XCTAssertNotNil(confirmedExternal?.nextContext.confirmedToken)

    // 6. Destructive service requires confirmation even with zero taint.
    XCTAssertEqual(
      ServiceRegistry.evaluateCall(
        callerID: "clean", service: "nuke.v1", requestedTimeoutMs: 500, parentContext: nil,
        callerTaint: [], confirmedByUser: false, providers: providers, nowNs: now),
      .failure(.confirmationRequired(service: "nuke.v1")))

    // Propagated confirmedToken from parent allows downstream destructive hop.
    let confirmedParent = ProtocolV1.ServiceCallContext(
      origin: "user", callChain: ["user", "orchestrator"], depth: 1,
      deadlineNs: now + 5_000_000_000, confirmedToken: "tok-123", taint: ["clipboard"])
    let propagated = try? ServiceRegistry.evaluateCall(
      callerID: "orchestrator", service: "nuke.v1", requestedTimeoutMs: 500,
      parentContext: confirmedParent, providers: providers, nowNs: now
    ).get()
    XCTAssertEqual(propagated?.nextContext.confirmedToken, "tok-123")
    XCTAssertEqual(propagated?.nextContext.callChain, ["user", "orchestrator", "nuke"])
  }

  // MARK: - End-to-end socketpair relay, host.emit, host.status_read, doctor.check

  private final class FakePeer: @unchecked Sendable {
    let transport: PluginSocketTransport
    private let onFrame: @Sendable (ProtocolV1.Frame, PluginSocketTransport) -> Void

    private final class Box: @unchecked Sendable {
      weak var peer: FakePeer?
    }

    init(
      childFD: Int32,
      onFrame: @escaping @Sendable (ProtocolV1.Frame, PluginSocketTransport) -> Void
    ) {
      self.onFrame = onFrame
      let q = DispatchQueue(label: "flash.test.svc-peer.\(UUID().uuidString)")
      let box = Box()
      self.transport = PluginSocketTransport(fd: childFD, ioQueue: q) { event in
        guard let peer = box.peer else { return }
        if case .frame(let raw) = event, let decoded = try? PluginWireCodec.decodeFrame(raw) {
          peer.onFrame(decoded, peer.transport)
        }
      }
      box.peer = self
      self.transport.start()
    }

    func send(_ frame: ProtocolV1.Frame) {
      if let raw = try? PluginWireCodec.encodeFrame(frame) {
        transport.send(raw)
      }
    }

    func close() { transport.close() }
  }

  func testServiceCallZeroDecodeRelayAndCancelPropagationBetweenPlugins() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-svc-relay-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let manifest = PluginManifest(
      id: "echoer", name: "Echoer", version: "1.0.0", description: "echo service",
      binary: "flash-plugin-echoer",
      status: ["state"],
      services: [
        PluginServiceDeclaration(interface: "echo.v1", effect: .readOnly, visibility: .public)
      ])
    let process = PluginProcess(
      root: temp, manifest: manifest, origin: .official, baseDataDir: temp, watchFiles: false)
    defer { process.stopAndWait(reason: "test") }

    let mounted = expectation(description: "echoer mounted")
    let cancelReceived = expectation(description: "echoer received cancel frame")
    nonisolated(unsafe) var peer: FakePeer?
    nonisolated(unsafe) var observedContext: ProtocolV1.ServiceCallContext?

    process.standaloneConnectionFactory = { onEvent in
      let pair = try PluginSocketTransport.makeSocketPair()
      peer = FakePeer(childFD: pair.childFD) { frame, transport in
        switch frame {
        case .call(let id, .pluginMount, _, _, _):
          let reply = ProtocolV1.PluginMountReply(ok: true, protocolVersion: 1, pluginID: "echoer")
          if let raw = try? PluginWireCodec.encodeFrame(
            .replyOk(id: id, method: .pluginMount, payload: reply.encodeBinary()))
          {
            transport.send(raw)
          }
          mounted.fulfill()
        case .call(let id, .serviceCall, _, _, let params):
          if let decoded = try? ProtocolV1.ServiceCallParams.decodeBinary(params) {
            observedContext = decoded.context
            if decoded.method == "echo" {
              // Zero-decode binary relay check: reverse raw bytes.
              let echoed = Data(decoded.payload.reversed())
              let reply = ProtocolV1.ServiceCallReply(payload: echoed)
              if let raw = try? PluginWireCodec.encodeFrame(
                .replyOk(id: id, method: .serviceCall, payload: reply.encodeBinary()))
              {
                transport.send(raw)
              }
            }
            // For method "hang", hold open until cancel arrives.
          }
        case .call(let id, .doctorCheck, _, _, _):
          let reply = ProtocolV1.DoctorCheckReply(
            status: .warn,
            checks: [
              ProtocolV1.DoctorCheckEntry(name: "cli", status: .ok, detail: "found"),
              ProtocolV1.DoctorCheckEntry(name: "token", status: .warn, detail: "expiring soon"),
            ])
          if let raw = try? PluginWireCodec.encodeFrame(
            .replyOk(id: id, method: .doctorCheck, payload: reply.encodeBinary()))
          {
            transport.send(raw)
          }
        case .cancel:
          cancelReceived.fulfill()
        default:
          break
        }
      }
      return PluginChildConnection.attach(hostFD: pair.hostFD, label: "echoer", onEvent: onEvent)
    }
    defer { peer?.close() }

    process.start()
    wait(for: [mounted], timeout: 5)

    // 1. Raw binary payload round-trip + ServiceCallContext delivery.
    let echoDone = expectation(description: "echo reply")
    nonisolated(unsafe) var echoReply: ProtocolV1.ReplyOutcome?
    let ctx = ProtocolV1.ServiceCallContext(
      origin: "caller", callChain: ["caller", "echoer"], depth: 1,
      deadlineNs: DispatchTime.now().uptimeNanoseconds + 2_000_000_000,
      confirmedToken: nil, taint: ["user_query"])
    let binaryPayload = Data([0x00, 0xFE, 0x10, 0xFF])
    process.invokeService(
      ProtocolV1.ServiceCallParams(
        service: "echo.v1", method: "echo", payload: binaryPayload, context: ctx),
      timeoutMs: 2_000
    ) { outcome in
      echoReply = outcome
      echoDone.fulfill()
    }
    wait(for: [echoDone], timeout: 5)
    if case .ok(let data)? = echoReply,
      let decoded = try? ProtocolV1.ServiceCallReply.decodeBinary(data)
    {
      XCTAssertEqual(decoded.payload, Data([0xFF, 0x10, 0xFE, 0x00]))
    } else {
      XCTFail("expected ok ServiceCallReply, got \(String(describing: echoReply))")
    }
    XCTAssertEqual(observedContext?.callChain, ["caller", "echoer"])
    XCTAssertEqual(observedContext?.taint, ["user_query"])

    // 2. Cancel propagation sends Frame.cancel to target plugin.
    let cancelHandle = process.invokeService(
      ProtocolV1.ServiceCallParams(
        service: "echo.v1", method: "hang", payload: Data(), context: ctx),
      timeoutMs: 5_000
    ) { _ in }
    // Give queue a beat to send the call frame before cancelling.
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    cancelHandle()
    wait(for: [cancelReceived], timeout: 5)

    // 3. doctor.check RPC integrates into PluginDoctor.Report.
    let doctorDone = expectation(description: "doctor check reply")
    nonisolated(unsafe) var doctorReply: ProtocolV1.DoctorCheckReply?
    process.doctorCheck { reply in
      doctorReply = reply
      doctorDone.fulfill()
    }
    wait(for: [doctorDone], timeout: 5)
    let unwrappedReply = try XCTUnwrap(doctorReply)
    XCTAssertEqual(unwrappedReply.status, .warn)
    XCTAssertEqual(unwrappedReply.checks.count, 2)

    var snap = process.statusSnapshot()
    snap.root = ""
    let report = PluginDoctor.run(
      statuses: [snap],
      doctorReplies: ["echoer": unwrappedReply])
    XCTAssertEqual(report.issues, 0)
    XCTAssertTrue(report.lines.joined(separator: "\n").contains("warn: token: expiring soon"))

    let errorReport = PluginDoctor.run(
      statuses: [snap],
      doctorReplies: [
        "echoer": ProtocolV1.DoctorCheckReply(
          status: .error,
          checks: [ProtocolV1.DoctorCheckEntry(name: "auth", status: .error, detail: "expired")])
      ])
    XCTAssertEqual(errorReport.issues, 1)
    XCTAssertTrue(errorReport.lines.joined(separator: "\n").contains("!! echoer:"))
    XCTAssertTrue(errorReport.lines.joined(separator: "\n").contains("check auth: expired"))
  }

  func testHostEmitEnforcesPrefixAndManifestAndStatusReadIsZeroHop() {
    let manager = PluginManager()
    defer { manager.stop() }

    // Zero-hop status_read returns aggregate metrics even with zero plugins spawned.
    let loadedCount = manager.readCachedStatusValue(for: "flash.plugins.loaded_count")
    XCTAssertEqual(loadedCount, .text(value: "0"))
    XCTAssertNil(manager.readCachedStatusValue(for: "nonexistent.segment"))

    // host.emit rejects wrong prefix and undeclared event names.
    let wrongPrefix = expectation(description: "wrong prefix rejected")
    manager.hostRPC.handleHostRequest(
      method: .hostEmit,
      params: ProtocolV1.HostEmitParams(event: "other:changed", payload: .object([:]))
        .encodeBinary(),
      pluginID: "alpha",
      capabilities: [],
      allowedEmits: ["alpha:updated"],
      scope: PluginHostRequestScope(isCurrent: { true })
    ) { outcome in
      if case .error(let msg) = outcome {
        XCTAssertTrue(msg.contains("must start with 'alpha:'"), msg)
      } else {
        XCTFail("expected error for cross-namespace emit")
      }
      wrongPrefix.fulfill()
    }

    let undeclared = expectation(description: "undeclared emit rejected")
    manager.hostRPC.handleHostRequest(
      method: .hostEmit,
      params: ProtocolV1.HostEmitParams(event: "alpha:secret", payload: .object([:]))
        .encodeBinary(),
      pluginID: "alpha",
      capabilities: [],
      allowedEmits: ["alpha:updated"],
      scope: PluginHostRequestScope(isCurrent: { true })
    ) { outcome in
      if case .error(let msg) = outcome {
        XCTAssertTrue(msg.contains("not declared in manifest emits"), msg)
      } else {
        XCTFail("expected error for undeclared emit")
      }
      undeclared.fulfill()
    }

    let validEmit = expectation(description: "declared scoped emit succeeds")
    manager.hostRPC.handleHostRequest(
      method: .hostEmit,
      params: ProtocolV1.HostEmitParams(
        event: "alpha:updated", payload: .object(["count": .int(3)])
      ).encodeBinary(),
      pluginID: "alpha",
      capabilities: [],
      allowedEmits: ["alpha:updated"],
      scope: PluginHostRequestScope(isCurrent: { true })
    ) { outcome in
      if case .ok(let data) = outcome,
        let reply = try? ProtocolV1.OkReply.decodeBinary(data)
      {
        XCTAssertTrue(reply.ok)
      } else {
        XCTFail("expected ok for valid scoped emit, got \(outcome)")
      }
      validEmit.fulfill()
    }

    wait(for: [wrongPrefix, undeclared, validEmit], timeout: 5)
  }
}

import AppKit
import Darwin
import FlashCore
import Foundation
import XCTest

@testable import flash

/// End-to-end Protocol v1 Host Runtime test suite covering:
/// - `posix_spawn` one-shot `AF_UNIX` `FLASH_PLUGIN_SOCK` handshake directly and under `/usr/bin/sandbox-exec`
/// - `LOCAL_PEERPID == childPID` verification rejecting rogue peers before accepting the genuine child
/// - Host-side dynamic `Frame.sub` predicate filtering before encoding
/// - `PluginHostFetch` per-plugin session pooling + binary `Data` / `content_type` round-trip
/// - Fast `hints.validate` commit-time revalidation AND `.unhandled` fallback to `hints.collect`
/// - Live standalone sandboxed `Plugins/answers/flash-plugin-answers` integration test (when built)
/// - `HostPowerAssertions` capability isolation and stop/shutdown auto-release
/// - `HostHardwareMetrics` live macOS host RPC sanity checks
final class ProtocolV1HostRuntimeTests: XCTestCase {
  // MARK: - 1. posix_spawn FLASH_PLUGIN_SOCK handshake (direct + sandbox-exec)

  func testPosixSpawnConnectsViaFlashPluginSockDirectlyAndUnderSandboxExec() throws {
    let py = PluginFixtureKit.pythonExecutable
    let echoScript = """
      import os, socket, struct, sys
      sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
      sock.connect(os.environ["FLASH_PLUGIN_SOCK"])
      fd = sock.fileno()
      hdr = bytearray()
      while len(hdr) < 16:
        chunk = os.read(fd, 16 - len(hdr))
        if not chunk: break
        hdr.extend(chunk)
      length = struct.unpack("<I", hdr[:4])[0]
      body = bytearray()
      while len(body) < length:
        chunk = os.read(fd, length - len(body))
        if not chunk: break
        body.extend(chunk)
      os.write(fd, bytes(hdr) + bytes(body))
      while os.read(fd, 64):
        pass
      sock.close()
      sys.exit(0)
      """
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-sock-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let scriptURL = temp.appendingPathComponent("echo.py")
    try echoScript.write(to: scriptURL, atomically: true, encoding: .utf8)

    func verify(sandboxed: Bool, label: String) throws {
      let received = expectation(description: "\(label) echoed Protocol v1 frame")
      let exited = expectation(description: "\(label) exited 0")
      nonisolated(unsafe) var echoedFrame: ProtocolV1.Frame?
      nonisolated(unsafe) var exitStatus: Int32?

      let listener = try PluginSocketTransport.makeHandshakeListener()
      let sockPath = listener.path
      let argv: [String]
      if sandboxed {
        let profile = """
          (version 1)
          (allow default)
          (deny network-outbound (remote unix-socket))
          (allow system-socket (socket-domain AF_UNIX))
          (allow network-outbound (remote unix-socket (literal \(PluginSandbox.q(sockPath)))))
          """
        argv = [PluginSandbox.sandboxExecPath, "-p", profile, py, scriptURL.path]
      } else {
        argv = [py, scriptURL.path]
      }

      let spec = PluginChildConnection.SpawnSpec(
        argv: argv,
        environment: PluginProcess.sanitizedPluginEnvironment(
          base: ProcessInfo.processInfo.environment, overrides: [:]),
        workingDirectory: temp.path,
        label: label)
      let conn = try PluginChildConnection.spawn(spec: spec, listener: listener) { event in
        switch event {
        case .frame(let frame):
          echoedFrame = frame
          received.fulfill()
        case .exited(let status):
          exitStatus = status
          exited.fulfill()
        default:
          break
        }
      }
      defer { conn.shutdownAndWait() }

      let ping = ProtocolV1.Frame.call(
        id: 42, method: .ping, deadlineMs: 5_000, trace: nil, params: Data())
      XCTAssertTrue(conn.send(ping))
      wait(for: [received], timeout: 5)
      XCTAssertEqual(echoedFrame, ping)
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: sockPath),
        "handshake socket path must be unlinked immediately after accept")

      conn.shutdownWrite()
      wait(for: [exited], timeout: 5)
      XCTAssertEqual(exitStatus, 0)
    }

    try verify(sandboxed: false, label: "sock-direct")
    if FileManager.default.isExecutableFile(atPath: PluginSandbox.sandboxExecPath) {
      try verify(sandboxed: true, label: "sock-sandbox")
    }
  }

  // MARK: - 2. LOCAL_PEERPID rogue-peer rejection

  func testHandshakeSocketRejectsRoguePeerPIDAndAcceptsGenuineChild() throws {
    let py = PluginFixtureKit.pythonExecutable
    let delayedScript = """
      import os, socket, struct, sys, time
      time.sleep(0.18)
      sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
      sock.connect(os.environ["FLASH_PLUGIN_SOCK"])
      fd = sock.fileno()
      hdr = bytearray()
      while len(hdr) < 16:
        chunk = os.read(fd, 16 - len(hdr))
        if not chunk: break
        hdr.extend(chunk)
      length = struct.unpack("<I", hdr[:4])[0]
      body = bytearray()
      while len(body) < length:
        chunk = os.read(fd, length - len(body))
        if not chunk: break
        body.extend(chunk)
      os.write(fd, bytes(hdr) + bytes(body))
      while os.read(fd, 64):
        pass
      sock.close()
      sys.exit(0)
      """
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-peerpid-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let scriptURL = temp.appendingPathComponent("delayed.py")
    try delayedScript.write(to: scriptURL, atomically: true, encoding: .utf8)

    let listener = try PluginSocketTransport.makeHandshakeListener()
    let sockPath = listener.path
    let received = expectation(description: "genuine child echoed frame")
    nonisolated(unsafe) var echoed: ProtocolV1.Frame?

    let spec = PluginChildConnection.SpawnSpec(
      argv: [py, scriptURL.path],
      environment: PluginProcess.sanitizedPluginEnvironment(
        base: ProcessInfo.processInfo.environment, overrides: [:]),
      workingDirectory: temp.path,
      label: "peerpid")
    let conn = try PluginChildConnection.spawn(spec: spec, listener: listener) { event in
      if case .frame(let frame) = event {
        echoed = frame
        received.fulfill()
      }
    }
    defer { conn.shutdownAndWait() }

    // Connect from THIS (rogue) process PID before the child wakes up.
    let rogueFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(rogueFD, 0)
    defer { Darwin.close(rogueFD) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(sockPath.utf8CString)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      raw.copyBytes(from: bytes.prefix(raw.count).map { UInt8(bitPattern: $0) })
    }
    let connected = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(rogueFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    XCTAssertEqual(connected, 0, "rogue peer connects to socket before child")

    // Host must close rogue peer immediately, keep listening, and accept genuine child.
    var byte: UInt8 = 0
    let readResult = Darwin.read(rogueFD, &byte, 1)
    XCTAssertEqual(
      readResult, 0, "host must close rogue connection whose LOCAL_PEERPID != childPID")

    let ping = ProtocolV1.Frame.call(
      id: 99, method: .ping, deadlineMs: 5_000, trace: nil, params: Data())
    XCTAssertTrue(conn.send(ping))
    wait(for: [received], timeout: 5)
    XCTAssertEqual(echoed, ping)
  }

  // MARK: - 3. Dynamic Frame.sub host-side predicate filtering

  private final class FakeInProcessPeer: @unchecked Sendable {
    let transport: PluginSocketTransport
    private let lock = NSLock()
    private var onFrame: (@Sendable (ProtocolV1.Frame, PluginSocketTransport) -> Void)?

    private final class Box: @unchecked Sendable {
      weak var peer: FakeInProcessPeer?
    }

    init(
      childFD: Int32,
      onFrame: @escaping @Sendable (ProtocolV1.Frame, PluginSocketTransport) -> Void
    ) {
      self.onFrame = onFrame
      let q = DispatchQueue(label: "flash.test.fake-peer.\(UUID().uuidString)")
      let box = Box()
      self.transport = PluginSocketTransport(fd: childFD, ioQueue: q) { event in
        guard let peer = box.peer else { return }
        if case .frame(let raw) = event,
          let decoded = try? PluginWireCodec.decodeFrame(raw)
        {
          peer.lock.lock()
          let handler = peer.onFrame
          peer.lock.unlock()
          handler?(decoded, peer.transport)
        }
      }
      box.peer = self
      self.transport.start()
    }
  }

  func testDynamicSubPredicateFilteringMatchesExactPIDBundleAndNotification() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-sub-filter-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let manifest = PluginManifest(
      id: "subber", name: "Subber", version: "1.0.0", description: "sub",
      binary: "flash-plugin-subber", listen: ["core:*"])
    let process = PluginProcess(
      root: temp, manifest: manifest, origin: .official, baseDataDir: temp, watchFiles: false)
    defer { process.stopAndWait(reason: "test") }

    let lock = NSLock()
    nonisolated(unsafe) var peerEvents: [String] = []
    nonisolated(unsafe) var fakePeer: FakeInProcessPeer?

    process.standaloneConnectionFactory = { onEvent in
      let pair = try PluginSocketTransport.makeSocketPair()
      let peer = FakeInProcessPeer(childFD: pair.childFD) { frame, transport in
        switch frame {
        case .call(let id, .pluginMount, _, _, _):
          let reply = ProtocolV1.PluginMountReply(ok: true, protocolVersion: 1, pluginID: "subber")
          if let encoded = try? PluginWireCodec.encodeFrame(
            .replyOk(id: id, method: .pluginMount, payload: reply.encodeBinary()))
          {
            transport.send(encoded)
          }
          let sub = ProtocolV1.Frame.sub(rules: [
            ProtocolV1.EventRule(
              event: "core:ax.changed", pid: 555, bundleID: "com.example.target",
              notifications: ["AXTitleChanged"])
          ])
          if let subFrame = try? PluginWireCodec.encodeFrame(sub) {
            transport.send(subFrame)
          }
        case .event(let name, let payload):
          lock.lock()
          peerEvents.append("\(name):\(payload)")
          lock.unlock()
        default:
          break
        }
      }
      fakePeer = peer
      return PluginChildConnection.attach(hostFD: pair.hostFD, label: "subber", onEvent: onEvent)
    }

    let subUpdated = expectation(description: "sub updated")
    process.onSubscriptionsChanged = { subUpdated.fulfill() }
    process.start()
    wait(for: [subUpdated], timeout: 5)
    _ = fakePeer

    let wrongPID = PluginEvent.axChanged(
      pid: 999, notification: "AXTitleChanged", bundleID: "com.example.target")
    let wrongBundle = PluginEvent.axChanged(
      pid: 555, notification: "AXTitleChanged", bundleID: "com.example.other")
    let wrongNotification = PluginEvent.axChanged(
      pid: 555, notification: "AXValueChanged", bundleID: "com.example.target")
    let matching = PluginEvent.axChanged(
      pid: 555, notification: "AXTitleChanged", bundleID: "com.example.target")

    XCTAssertFalse(process.matchesEvent(wrongPID))
    XCTAssertFalse(process.matchesEvent(wrongBundle))
    XCTAssertFalse(process.matchesEvent(wrongNotification))
    XCTAssertTrue(process.matchesEvent(matching))

    process.sendEvent(wrongPID)
    process.sendEvent(wrongBundle)
    process.sendEvent(wrongNotification)
    process.sendEvent(matching)

    waitUntilTrue("only matching event delivered") {
      lock.lock()
      defer { lock.unlock() }
      return peerEvents.count == 1
    }
    settleRunLoop(0.1)
    lock.lock()
    XCTAssertEqual(peerEvents.count, 1)
    XCTAssertTrue(peerEvents[0].hasPrefix("core:ax.changed:"))
    lock.unlock()
  }

  // MARK: - 4. hints.validate fast path & unhandled fallback to hints.collect

  func testHintsValidateFastPathAndUnhandledFallback() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-hints-validate-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let windowFrame = CGRect(x: 0, y: 0, width: 800, height: 600)
    let context = AppContext(
      bundleIdentifier: "com.example.term",
      processID: 4242,
      runningApp: NSRunningApplication.current,
      frontWindowFrame: windowFrame,
      allScreensFrame: windowFrame,
      displays: [])
    let snapshot = HintWindowSnapshot(number: 7, layer: 0, frame: windowFrame)

    func runScenario(
      validateReply:
        @escaping @Sendable (UInt64, ProtocolV1.HintsValidateParams) -> ProtocolV1.Frame
    ) throws -> (point: CGPoint?, collectCalls: Int, validateCalls: Int) {
      let manifest = PluginManifest(
        id: "hinter", name: "Hinter", version: "1.0.0", description: "hints",
        binary: "flash-plugin-hinter", hints: PluginHints())
      let process = PluginProcess(
        root: temp, manifest: manifest, origin: .official, baseDataDir: temp, watchFiles: false)
      defer { process.stopAndWait(reason: "test") }
      process.hintWindowSnapshotProvider = { _, _ in snapshot }

      let lock = NSLock()
      nonisolated(unsafe) var collectCount = 0
      nonisolated(unsafe) var validateCount = 0
      nonisolated(unsafe) var fakePeer: FakeInProcessPeer?

      process.standaloneConnectionFactory = { onEvent in
        let pair = try PluginSocketTransport.makeSocketPair()
        let peer = FakeInProcessPeer(childFD: pair.childFD) { frame, transport in
          switch frame {
          case .call(let id, .pluginMount, _, _, _):
            let reply = ProtocolV1.PluginMountReply(
              ok: true, protocolVersion: 1, pluginID: "hinter")
            if let encoded = try? PluginWireCodec.encodeFrame(
              .replyOk(id: id, method: .pluginMount, payload: reply.encodeBinary()))
            {
              transport.send(encoded)
            }
          case .call(let id, .hintsCollect, _, _, _):
            lock.lock()
            collectCount += 1
            lock.unlock()
            let target = ProtocolV1.HintTarget(
              id: "pane:1",
              frame: ProtocolV1.Rect(x: 10, y: 20, width: 100, height: 40),
              role: "AXButton",
              label: "Pane 1",
              pid: 4242)
            let reply = ProtocolV1.HintsCollectReply(targets: [target], contextPID: 4242)
            if let encoded = try? PluginWireCodec.encodeFrame(
              .replyOk(id: id, method: .hintsCollect, payload: reply.encodeBinary()))
            {
              transport.send(encoded)
            }
          case .call(let id, .hintsValidate, _, _, let rawParams):
            lock.lock()
            validateCount += 1
            lock.unlock()
            if let params = try? ProtocolV1.HintsValidateParams.decodeBinary(rawParams),
              let encoded = try? PluginWireCodec.encodeFrame(validateReply(id, params))
            {
              transport.send(encoded)
            }
          default:
            break
          }
        }
        fakePeer = peer
        return PluginChildConnection.attach(hostFD: pair.hostFD, label: "hinter", onEvent: onEvent)
      }

      process.start()
      waitUntilTrue("hinter running") { process.runtimeStateSnapshot() == .running }
      _ = fakePeer

      let targets = process.discoverTargets(context: context, timeout: 2.0, resolveAtCommit: true)
      XCTAssertEqual(targets.count, 1)
      let point = targets[0].resolveClickPoint?(CGPoint(x: 60, y: 40))
      lock.lock()
      defer { lock.unlock() }
      return (point, collectCount, validateCount)
    }

    // 1. Fast hints.validate returns updated frame -> avoids a second hints.collect!
    let fast = try runScenario { id, params in
      XCTAssertEqual(params.targetID, "pane:1")
      let reply = ProtocolV1.HintsValidateReply(
        valid: true, frame: ProtocolV1.Rect(x: 20, y: 30, width: 100, height: 40))
      return .replyOk(id: id, method: .hintsValidate, payload: reply.encodeBinary())
    }
    XCTAssertEqual(fast.collectCalls, 1)
    XCTAssertEqual(fast.validateCalls, 1)
    XCTAssertEqual(fast.point, CGPoint(x: 70, y: 50))

    // 2. hints.validate returns valid=false -> fails closed with nil, no fallback collect!
    let gone = try runScenario { id, _ in
      let reply = ProtocolV1.HintsValidateReply(valid: false, frame: nil)
      return .replyOk(id: id, method: .hintsValidate, payload: reply.encodeBinary())
    }
    XCTAssertEqual(gone.collectCalls, 1)
    XCTAssertEqual(gone.validateCalls, 1)
    XCTAssertNil(gone.point)

    // 3. hints.validate returns reply_unhandled -> host falls back to full hints.collect!
    let fallback = try runScenario { id, _ in
      .replyUnhandled(id: id, method: .hintsValidate)
    }
    XCTAssertEqual(fallback.collectCalls, 2)
    XCTAssertEqual(fallback.validateCalls, 1)
    XCTAssertEqual(fallback.point, CGPoint(x: 60, y: 40))
  }

  // MARK: - 5. PluginHostFetch session pool + binary Data round-trip

  func testHostFetchPoolAndBinaryReplyRoundTrip() throws {
    let pool = PluginFetchSessionPool()
    pool.invalidate(pluginID: "feed")
    pool.invalidateAll()

    let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xFF, 0x00])
    let reply = ProtocolV1.HostFetchReply(
      status: 200, body: pngHeader, contentType: "image/png")
    let frame = ProtocolV1.Frame.replyOk(
      id: 7, method: .hostFetch, payload: reply.encodeBinary())
    let socketFrame = try PluginWireCodec.encodeFrame(frame)
    let decodedFrame = try PluginWireCodec.decodeFrame(socketFrame)
    guard case .replyOk(7, .hostFetch, let payload) = decodedFrame else {
      return XCTFail("expected replyOk frame, got \(decodedFrame)")
    }
    let decodedReply = try ProtocolV1.HostFetchReply.decodeBinary(payload)
    XCTAssertEqual(decodedReply.status, 200)
    XCTAssertEqual(decodedReply.body, pngHeader)
    XCTAssertEqual(decodedReply.contentType, "image/png")
  }

  // MARK: - 6. Live standalone Rust `Plugins/answers/flash-plugin-answers` integration test

  func testLiveSandboxedAnswersStandaloneBinaryOverProtocolV1UnderSeatbelt() throws {
    let repoRoot = TestPaths.repoRoot
    let answersRoot = repoRoot.appendingPathComponent("Plugins/answers")
    let answersManifest = try PluginManifest.load(from: answersRoot)
    let answersBinary = try XCTUnwrap(
      PluginRepository.binaryURL(for: answersManifest, root: answersRoot))
    try XCTSkipUnless(
      FileManager.default.isExecutableFile(atPath: answersBinary.path),
      "Plugins/answers/flash-plugin-answers not built")

    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-live-answers-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let answers = PluginProcess(
      root: answersRoot, manifest: answersManifest, origin: .official,
      baseDataDir: temp, watchFiles: false)
    defer { answers.stopAndWait(reason: "test") }
    answers.start()

    waitUntilTrue(timeout: 10, "live sandboxed answers standalone binary running") {
      answers.runtimeStateSnapshot() == .running
    }
    let evaluated = expectation(description: "answers evaluated 2+2")
    nonisolated(unsafe) var titles: [String] = []
    answers.evaluate(QueryEvaluationRequest(surface: .flashlight, text: "2+2")) { rows in
      titles = rows.map(\.title)
      evaluated.fulfill()
    }
    wait(for: [evaluated], timeout: 8)
    XCTAssertEqual(
      titles, ["4"], "live sandboxed answers binary must compute 2+2 = 4 over Protocol v1")
  }

  // MARK: - 7. HostPowerAssertions isolation & auto-release

  private final class FakePowerBackend: PowerAssertionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var nextID: UInt32 = 100
    var held: Set<UInt32> = []
    var releasedHistory: [UInt32] = []

    func acquire(seconds: UInt64?) -> Result<[UInt32], PowerAssertionError> {
      lock.lock()
      defer { lock.unlock() }
      let a = nextID
      let b = nextID + 1
      nextID += 2
      held.insert(a)
      held.insert(b)
      return .success([a, b])
    }

    func release(ids: [UInt32]) {
      lock.lock()
      defer { lock.unlock() }
      for id in ids {
        held.remove(id)
        releasedHistory.append(id)
      }
    }
  }

  func testHostPowerAssertionsIsolatesPluginsAndReleasesOnStopAndShutdown() throws {
    let backend = FakePowerBackend()
    let power = HostPowerAssertions(backend: backend)

    let idsA = try power.acquire(pluginID: "alpha", seconds: 60).get()
    let idsB = try power.acquire(pluginID: "beta", seconds: nil).get()
    XCTAssertEqual(backend.held, Set(idsA + idsB))

    power.release(pluginID: "beta", ids: idsA)
    XCTAssertEqual(backend.held, Set(idsA + idsB), "beta must not release alpha's assertions")

    power.pluginStopped(pluginID: "alpha")
    XCTAssertEqual(backend.held, Set(idsB))

    power.shutdown()
    XCTAssertTrue(backend.held.isEmpty)
  }

  // MARK: - 8. HostHardwareMetrics live macOS sanity check

  func testHostHardwareMetricsReadsLiveMacOSMetricsSafely() throws {
    let provider = MacOSHardwareMetricsProvider()

    let cpu = try provider.cpu().get()
    XCTAssertGreaterThan(cpu.user + cpu.system + cpu.idle + cpu.nice, 0)
    XCTAssertGreaterThanOrEqual(cpu.load1, 0)

    let mem = try provider.memory().get()
    XCTAssertGreaterThan(mem.totalBytes, 0)
    XCTAssertGreaterThan(mem.pageSize, 0)

    let storage = try provider.storage(includeVolumes: true).get()
    XCTAssertEqual(storage.volumes?.contains { $0.mountPoint == "/" }, true)

    let ifaces = try provider.interfaces().get()
    XCTAssertTrue(ifaces.interfaces.contains { $0.name == "lo0" })

    _ = try provider.routes(family: .ipv4).get()
    _ = try provider.gpu().get()
    _ = try provider.power(includeSmartBattery: true).get()

    let rpc = PluginHostRPC()
    for (method, params) in [
      (
        ProtocolV1.MethodTag.hostPower,
        ProtocolV1.HostPowerParams.acquire(seconds: 5).encodeBinary()
      ),
      (
        ProtocolV1.MethodTag.hostProcessTable,
        ProtocolV1.HostProcessTableParams.parents.encodeBinary()
      ),
      (ProtocolV1.MethodTag.hostHardware, ProtocolV1.HostHardwareParams.cpu.encodeBinary()),
    ] {
      let denied = expectation(description: "\(method.wireName) denied without capability")
      nonisolated(unsafe) var outcome: ProtocolV1.ReplyOutcome?
      rpc.handleHostRequest(
        method: method, params: params, pluginID: "unpriv", capabilities: [],
        scope: PluginHostRequestScope(isCurrent: { true })
      ) { res in
        outcome = res
        denied.fulfill()
      }
      wait(for: [denied], timeout: 2)
      if case .error(let msg) = outcome {
        XCTAssertTrue(msg.contains("capability"), "\(method.wireName): \(msg)")
      } else {
        XCTFail(
          "\(method.wireName) must be denied without capability, got \(String(describing: outcome))"
        )
      }
    }
  }
}

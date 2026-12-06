import Foundation
import XCTest

@testable import flash

final class PluginBlueGreenReloadTests: XCTestCase {
  private final class FakePeer: @unchecked Sendable {
    let generationIndex: Int
    let transport: PluginSocketTransport
    private let lock = NSLock()
    private var eofSeen = false
    private let onFrame: @Sendable (ProtocolV1.Frame, PluginSocketTransport) -> Void
    private let onEOF: @Sendable () -> Void

    private final class Box: @unchecked Sendable {
      weak var peer: FakePeer?
    }

    init(
      generationIndex: Int,
      childFD: Int32,
      onFrame: @escaping @Sendable (ProtocolV1.Frame, PluginSocketTransport) -> Void,
      onEOF: @escaping @Sendable () -> Void = {}
    ) {
      self.generationIndex = generationIndex
      self.onFrame = onFrame
      self.onEOF = onEOF
      let q = DispatchQueue(label: "flash.test.bg-peer.\(generationIndex).\(UUID().uuidString)")
      let box = Box()
      self.transport = PluginSocketTransport(fd: childFD, ioQueue: q) { event in
        guard let peer = box.peer else { return }
        switch event {
        case .frame(let raw):
          if let decoded = try? PluginWireCodec.decodeFrame(raw) {
            peer.onFrame(decoded, peer.transport)
          }
        default:
          peer.lock.lock()
          let first = !peer.eofSeen
          peer.eofSeen = true
          peer.lock.unlock()
          if first { peer.onEOF() }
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

    func close() {
      transport.close()
    }
  }

  func testBlueGreenReloadTransfersSnapshotDrainsInFlightCallsAndSwapsAtomically() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-bg-swap-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let manifest = PluginManifest(
      id: "bgswap", name: "BGSwap", version: "1.0.0", description: "blue-green test",
      binary: "flash-plugin-bgswap", status: ["label"])
    let process = PluginProcess(
      root: temp, manifest: manifest, origin: .official, baseDataDir: temp, watchFiles: false)
    defer { process.stopAndWait(reason: "test") }

    let lock = NSLock()
    nonisolated(unsafe) var spawnCount = 0
    nonisolated(unsafe) var peers: [FakePeer] = []
    nonisolated(unsafe) var heldGen1CallID: UInt64?
    nonisolated(unsafe) var heldGen1Transport: PluginSocketTransport?
    nonisolated(unsafe) var gen2ReceivedSnapshot: Data?
    nonisolated(unsafe) var gen2HandledPerform = false

    let gen1Mounted = expectation(description: "gen1 mounted")
    let gen1GotInFlight = expectation(description: "gen1 received in-flight perform")
    let gen1ClosedAfterDrain = expectation(description: "gen1 socket closed after drain")

    process.standaloneConnectionFactory = { onEvent in
      let pair = try PluginSocketTransport.makeSocketPair()
      lock.lock()
      spawnCount += 1
      let genIdx = spawnCount
      lock.unlock()

      let peer = FakePeer(
        generationIndex: genIdx,
        childFD: pair.childFD,
        onFrame: { frame, transport in
          switch frame {
          case .call(let id, .pluginMount, _, _, let params):
            if let decoded = try? ProtocolV1.PluginMountParams.decodeBinary(params), genIdx == 2 {
              lock.lock()
              gen2ReceivedSnapshot = decoded.snapshot
              lock.unlock()
            }
            let reply = ProtocolV1.PluginMountReply(
              ok: true, protocolVersion: 1, pluginID: "bgswap")
            if let raw = try? PluginWireCodec.encodeFrame(
              .replyOk(id: id, method: .pluginMount, payload: reply.encodeBinary()))
            {
              transport.send(raw)
            }
            if genIdx == 1 {
              // Publish a status segment so we can assert zero bar flicker across swap.
              let status = ProtocolV1.Frame.stateSet(
                .status(segments: ["label": .text(value: "v1-live")]))
              if let raw = try? PluginWireCodec.encodeFrame(status) {
                transport.send(raw)
              }
              gen1Mounted.fulfill()
            }
          case .call(let id, .pluginSnapshot, _, _, _):
            let snap = ProtocolV1.PluginSnapshotReply(state: Data("state-v1".utf8))
            if let raw = try? PluginWireCodec.encodeFrame(
              .replyOk(id: id, method: .pluginSnapshot, payload: snap.encodeBinary()))
            {
              transport.send(raw)
            }
          case .call(let id, .perform, _, _, _):
            if genIdx == 1 {
              // Hold gen1's in-flight call open across the shadow swap!
              lock.lock()
              heldGen1CallID = id
              heldGen1Transport = transport
              lock.unlock()
              gen1GotInFlight.fulfill()
            } else {
              lock.lock()
              gen2HandledPerform = true
              lock.unlock()
              let reply = ProtocolV1.PerformReply(message: "gen2-ok")
              if let raw = try? PluginWireCodec.encodeFrame(
                .replyOk(id: id, method: .perform, payload: reply.encodeBinary()))
              {
                transport.send(raw)
              }
            }
          default:
            break
          }
        },
        onEOF: {
          if genIdx == 1 { gen1ClosedAfterDrain.fulfill() }
        })
      lock.lock()
      peers.append(peer)
      lock.unlock()
      return PluginChildConnection.attach(
        hostFD: pair.hostFD, label: "bgswap-\(genIdx)", onEvent: onEvent)
    }
    defer {
      lock.lock()
      let toClose = peers
      lock.unlock()
      for peer in toClose { peer.close() }
    }

    process.start()
    wait(for: [gen1Mounted], timeout: 5)
    // Allow status segment to land.
    let deadline = Date().addingTimeInterval(2)
    while process.statusBarInfo().statusSegments["label"] != .text("v1-live") && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    XCTAssertEqual(process.statusBarInfo().statusSegments["label"], .text("v1-live"))

    // Dispatch an in-flight RPC to gen1 that stays pending while we reload.
    let gen1CallDone = expectation(description: "gen1 drained call completed")
    nonisolated(unsafe) var gen1Outcome: PluginPerformOutcome?
    process.perform(
      .command(
        command: "bgswap", subcommand: "slow", args: [], context: nil, count: nil, confirmed: nil,
        variant: nil, targetPID: nil),
      timeoutMs: 5_000
    ) { outcome in
      gen1Outcome = outcome
      gen1CallDone.fulfill()
    }
    wait(for: [gen1GotInFlight], timeout: 5)

    // Trigger blue-green reload while gen1's RPC is still in flight!
    let swapDone = expectation(description: "blue-green swap committed")
    nonisolated(unsafe) var reloadOutcome: PluginReloadCoordinator.ReloadOutcome?
    process.blueGreenReload(reason: "unit_test") { outcome in
      reloadOutcome = outcome
      swapDone.fulfill()
    }
    wait(for: [swapDone], timeout: 5)

    XCTAssertEqual(reloadOutcome, .swapped(snapshotBytes: 8, drainedCalls: 1))
    lock.lock()
    let receivedSnap = gen2ReceivedSnapshot
    lock.unlock()
    XCTAssertEqual(receivedSnap, Data("state-v1".utf8))
    // Status segment stays retained across swap (zero bar flicker).
    XCTAssertEqual(process.statusBarInfo().statusSegments["label"], .text("v1-live"))

    // New call immediately routes to Gen 2 while Gen 1 is still draining!
    let gen2CallDone = expectation(description: "gen2 call completed")
    nonisolated(unsafe) var gen2Outcome: PluginPerformOutcome?
    process.perform(
      .command(
        command: "bgswap", subcommand: "fast", args: [], context: nil, count: nil, confirmed: nil,
        variant: nil, targetPID: nil),
      timeoutMs: 5_000
    ) { outcome in
      gen2Outcome = outcome
      gen2CallDone.fulfill()
    }
    wait(for: [gen2CallDone], timeout: 5)
    lock.lock()
    let routedToGen2 = gen2HandledPerform
    let callID = heldGen1CallID
    let gen1Transport = heldGen1Transport
    lock.unlock()
    XCTAssertTrue(routedToGen2)
    if case .performed(_, _, let msg, _) = gen2Outcome {
      XCTAssertEqual(msg, "gen2-ok")
    } else {
      XCTFail("expected gen2 performed outcome, got \(String(describing: gen2Outcome))")
    }

    // Complete gen1's drained in-flight call within the 500 ms drain window.
    let reply = ProtocolV1.PerformReply(message: "gen1-drained-ok")
    let raw = try PluginWireCodec.encodeFrame(
      .replyOk(id: try XCTUnwrap(callID), method: .perform, payload: reply.encodeBinary()))
    gen1Transport?.send(raw)

    wait(for: [gen1CallDone, gen1ClosedAfterDrain], timeout: 5)
    if case .performed(_, _, let msg, _) = gen1Outcome {
      XCTAssertEqual(msg, "gen1-drained-ok")
    } else {
      XCTFail("expected gen1 drained performed outcome, got \(String(describing: gen1Outcome))")
    }
  }

  func testBlueGreenReloadRollsBackCleanlyWhenShadowMountFails() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-bg-rollback-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let manifest = PluginManifest(
      id: "bgroll", name: "BGRoll", version: "1.0.0", description: "rollback test",
      binary: "flash-plugin-bgroll", status: ["label"])
    let process = PluginProcess(
      root: temp, manifest: manifest, origin: .official, baseDataDir: temp, watchFiles: false)
    defer { process.stopAndWait(reason: "test") }

    let lock = NSLock()
    nonisolated(unsafe) var spawnCount = 0
    nonisolated(unsafe) var peers: [FakePeer] = []
    let gen1Mounted = expectation(description: "gen1 mounted")

    process.standaloneConnectionFactory = { onEvent in
      let pair = try PluginSocketTransport.makeSocketPair()
      lock.lock()
      spawnCount += 1
      let genIdx = spawnCount
      lock.unlock()

      let peer = FakePeer(
        generationIndex: genIdx,
        childFD: pair.childFD,
        onFrame: { frame, transport in
          switch frame {
          case .call(let id, .pluginMount, _, _, _):
            if genIdx == 1 {
              let reply = ProtocolV1.PluginMountReply(
                ok: true, protocolVersion: 1, pluginID: "bgroll")
              if let raw = try? PluginWireCodec.encodeFrame(
                .replyOk(id: id, method: .pluginMount, payload: reply.encodeBinary()))
              {
                transport.send(raw)
              }
              gen1Mounted.fulfill()
            } else {
              // Shadow mount fails -> must trigger automatic rollback!
              if let raw = try? PluginWireCodec.encodeFrame(
                .replyError(id: id, method: .pluginMount, message: "corrupted v2 state"))
              {
                transport.send(raw)
              }
            }
          case .call(let id, .pluginSnapshot, _, _, _):
            if let raw = try? PluginWireCodec.encodeFrame(
              .replyOk(
                id: id, method: .pluginSnapshot,
                payload: ProtocolV1.PluginSnapshotReply(state: nil).encodeBinary()))
            {
              transport.send(raw)
            }
          case .call(let id, .perform, _, _, _):
            let reply = ProtocolV1.PerformReply(message: "gen\(genIdx)-still-alive")
            if let raw = try? PluginWireCodec.encodeFrame(
              .replyOk(id: id, method: .perform, payload: reply.encodeBinary()))
            {
              transport.send(raw)
            }
          default:
            break
          }
        })
      lock.lock()
      peers.append(peer)
      lock.unlock()
      return PluginChildConnection.attach(
        hostFD: pair.hostFD, label: "bgroll-\(genIdx)", onEvent: onEvent)
    }
    defer {
      lock.lock()
      let toClose = peers
      lock.unlock()
      for peer in toClose { peer.close() }
    }

    process.start()
    wait(for: [gen1Mounted], timeout: 5)

    let rolledBack = expectation(description: "shadow failed and rolled back")
    nonisolated(unsafe) var outcome: PluginReloadCoordinator.ReloadOutcome?
    process.blueGreenReload(reason: "bad_release") { result in
      outcome = result
      rolledBack.fulfill()
    }
    wait(for: [rolledBack], timeout: 5)

    if case .rolledBack(let reason)? = outcome {
      XCTAssertTrue(reason.contains("corrupted v2 state"), reason)
    } else {
      XCTFail("expected rolledBack, got \(String(describing: outcome))")
    }
    XCTAssertEqual(process.statusSnapshot().state, PluginRuntimeState.running.rawValue)

    // Gen 1 must still serve live calls without any interruption!
    let stillServing = expectation(description: "gen1 still serves calls after rollback")
    nonisolated(unsafe) var performResult: PluginPerformOutcome?
    process.perform(
      .command(
        command: "bgroll", subcommand: "ping", args: [], context: nil, count: nil, confirmed: nil,
        variant: nil, targetPID: nil), timeoutMs: 5_000
    ) {
      res in
      performResult = res
      stillServing.fulfill()
    }
    wait(for: [stillServing], timeout: 5)
    if case .performed(_, _, let msg, _) = performResult {
      XCTAssertEqual(msg, "gen1-still-alive")
    } else {
      XCTFail("expected gen1-still-alive, got \(String(describing: performResult))")
    }
  }

  func testPluginReloadCoordinatorClassifiesDigestsAndEnforcesSnapshotBudget() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-digest-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    let manifestURL = temp.appendingPathComponent("manifest.json")
    let binaryURL = temp.appendingPathComponent("flash-plugin-demo")
    try Data("{\"id\":\"demo\"}".utf8).write(to: manifestURL)
    try Data("binary-v1".utf8).write(to: binaryURL)

    let first = PluginReloadCoordinator.PluginFilesDigest.capture(
      manifestURL: manifestURL, binaryURL: binaryURL)
    XCTAssertEqual(
      PluginReloadCoordinator.classifyChange(previous: first, current: first), .none)

    try Data("binary-v2".utf8).write(to: binaryURL)
    let second = PluginReloadCoordinator.PluginFilesDigest.capture(
      manifestURL: manifestURL, binaryURL: binaryURL)
    XCTAssertEqual(
      PluginReloadCoordinator.classifyChange(previous: first, current: second), .binaryOnly)

    try Data("{\"id\":\"demo\",\"version\":\"2\"}".utf8).write(to: manifestURL)
    let third = PluginReloadCoordinator.PluginFilesDigest.capture(
      manifestURL: manifestURL, binaryURL: binaryURL)
    XCTAssertEqual(
      PluginReloadCoordinator.classifyChange(previous: second, current: third), .manifestChanged)

    // Snapshot budget check (<= 256 KiB accepted, > 256 KiB dropped).
    let valid = Data(repeating: 0xAB, count: PluginProtocol.maxSnapshotBytes)
    XCTAssertEqual(
      PluginReloadCoordinator.validateSnapshot(valid, pluginID: "demo")?.count,
      PluginProtocol.maxSnapshotBytes)
    let oversized = Data(repeating: 0xCD, count: PluginProtocol.maxSnapshotBytes + 1)
    XCTAssertNil(PluginReloadCoordinator.validateSnapshot(oversized, pluginID: "demo"))
    XCTAssertNil(PluginReloadCoordinator.validateSnapshot(Data(), pluginID: "demo"))
  }
}

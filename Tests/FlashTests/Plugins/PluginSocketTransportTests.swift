import Darwin
import Foundation
import XCTest

@testable import flash

final class PluginSocketTransportTests: XCTestCase {
  // MARK: - Thread-safe test recorder

  private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
      self.value = initial
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
      lock.lock()
      defer { lock.unlock() }
      return body(&value)
    }
  }

  private func hexBytes(_ hex: String) -> Data {
    let cleaned = hex.replacingOccurrences(of: " ", with: "")
    var data = Data(capacity: cleaned.count / 2)
    var idx = cleaned.startIndex
    while idx < cleaned.endIndex {
      let next = cleaned.index(idx, offsetBy: 2)
      data.append(UInt8(cleaned[idx..<next], radix: 16)!)
      idx = next
    }
    return data
  }

  private func makeFrame(
    kind: ProtocolV1.FrameKind = .event,
    methodTag: UInt8 = 0,
    callID: UInt64 = 0,
    payload: Data
  ) -> PluginSocketFrame {
    PluginSocketFrame(
      header: ProtocolV1.FrameHeader(
        payloadLength: UInt32(payload.count),
        flags: 0,
        kind: kind,
        methodTag: methodTag,
        callID: callID),
      payload: payload)
  }

  // MARK: - SocketPair configuration

  func testSocketPairDescriptorFlags() throws {
    let pair = try PluginSocketTransport.makeSocketPair()
    defer {
      Darwin.close(pair.hostFD)
      Darwin.close(pair.childFD)
    }

    XCTAssertNotEqual(fcntl(pair.hostFD, F_GETFD) & FD_CLOEXEC, 0, "hostFD must set FD_CLOEXEC")
    XCTAssertNotEqual(fcntl(pair.hostFD, F_GETFL) & O_NONBLOCK, 0, "hostFD must set O_NONBLOCK")
    XCTAssertEqual(fcntl(pair.childFD, F_GETFD) & FD_CLOEXEC, 0, "childFD stays inheritable")

    var hostNoSig: Int32 = 0
    var childNoSig: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    XCTAssertEqual(getsockopt(pair.hostFD, SOL_SOCKET, SO_NOSIGPIPE, &hostNoSig, &len), 0)
    XCTAssertEqual(getsockopt(pair.childFD, SOL_SOCKET, SO_NOSIGPIPE, &childNoSig, &len), 0)
    XCTAssertEqual(hostNoSig, 1)
    XCTAssertEqual(childNoSig, 1)
  }

  // MARK: - Conformance framing vectors

  func testConformanceFramingVectors() throws {
    let repoRoot = TestPaths.repoRoot
    let data = try Data(contentsOf: repoRoot.appendingPathComponent("protocol/conformance.json"))
    let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    let framing = json["framing"] as! [String: Any]

    for entry in framing["valid"] as! [[String: Any]] {
      let name = entry["name"] as! String
      var reader = PluginFrameReader()
      let wire = hexBytes(entry["wire_hex"] as! String)
      let outputs = reader.append(wire)
      XCTAssertEqual(outputs.count, 1, "valid vector \(name)")
      guard case .frame(let socketFrame) = outputs.first else {
        return XCTFail("expected frame for \(name)")
      }
      XCTAssertEqual(socketFrame.header.callID, UInt64(entry["call_id"] as! Int), name)
      XCTAssertEqual(socketFrame.wireData(), wire, name)
      // Decode full typed frame and re-encode back to identical bytes!
      let decoded = try PluginWireCodec.decodeFrame(socketFrame, strictConformance: true)
      let reencoded = try PluginWireCodec.encodeFrame(decoded)
      XCTAssertEqual(reencoded.wireData(), wire, "round-trip wire mismatch on \(name)")
    }

    for entry in framing["invalid"] as! [[String: Any]] {
      let name = entry["name"] as! String
      let reason = entry["reason"] as! String
      let wire = hexBytes(entry["wire_hex"] as! String)
      var reader = PluginFrameReader()
      let outputs = reader.append(wire)
      switch reason {
      case "oversized_frame":
        guard case .invalidFrame(.oversized)? = outputs.first else {
          return XCTFail("expected oversized for \(name), got \(outputs)")
        }
        XCTAssertTrue(reader.poisoned)
      case "truncated_header", "truncated_payload":
        XCTAssertTrue(outputs.isEmpty, "truncated input \(name) should wait for remaining bytes")
        XCTAssertGreaterThan(reader.bufferedBytes, 0)
      default:
        guard case .invalidFrame(.invalidHeader)? = outputs.first else {
          return XCTFail("expected invalidHeader for \(name) (\(reason)), got \(outputs)")
        }
        XCTAssertTrue(reader.poisoned)
      }
    }
  }

  // MARK: - Bidirectional Protocol v1 binary round-trip over real socketpair

  func testBidirectionalProtocolV1RoundTripOverSocketPair() throws {
    let pair = try PluginSocketTransport.makeSocketPair()
    let hostQueue = DispatchQueue(label: "test.socket.host", qos: .userInitiated)
    let peerQueue = DispatchQueue(label: "test.socket.peer", qos: .userInitiated)

    let hostReceived = LockedBox<[PluginSocketFrame]>([])
    let peerReceived = LockedBox<[PluginSocketFrame]>([])
    let peerGotBoth = expectation(description: "peer receives call + cancel frames")
    let hostGotReply = expectation(description: "host receives binary reply")

    let host = PluginSocketTransport(fd: pair.hostFD, ioQueue: hostQueue) { event in
      if case .frame(let frame) = event {
        let count = hostReceived.withLock {
          $0.append(frame)
          return $0.count
        }
        if count == 1 { hostGotReply.fulfill() }
      }
    }
    let peer = PluginSocketTransport(fd: pair.childFD, ioQueue: peerQueue) { event in
      if case .frame(let frame) = event {
        let count = peerReceived.withLock {
          $0.append(frame)
          return $0.count
        }
        if count == 2 { peerGotBoth.fulfill() }
      }
    }
    defer {
      host.close()
      peer.close()
    }

    host.start()
    peer.start()

    let fetchReply = ProtocolV1.HostFetchReply(
      status: 200, body: Data([0x89, 0x50, 0x4e, 0x47]), contentType: "image/png")
    let callFrame = try PluginWireCodec.encodeFrame(
      .call(
        id: 7, method: .itemsQuery, deadlineMs: 50, trace: "t1",
        params: ProtocolV1.ItemsQueryParams(source: nil, query: "2+2", scoped: false)
          .encodeBinary()))
    let cancelFrame = try PluginWireCodec.encodeFrame(.cancel(id: 7))
    host.send(callFrame)
    host.send(cancelFrame)

    wait(for: [peerGotBoth], timeout: 3.0)
    let gotAtPeer = peerReceived.withLock { $0 }
    XCTAssertEqual(gotAtPeer, [callFrame, cancelFrame])

    let replyFrame = try PluginWireCodec.encodeFrame(
      .replyOk(id: 7, method: .hostFetch, payload: fetchReply.encodeBinary()))
    peer.send(replyFrame)

    wait(for: [hostGotReply], timeout: 3.0)
    let gotAtHost = hostReceived.withLock { $0 }
    XCTAssertEqual(gotAtHost, [replyFrame])
    XCTAssertEqual(
      try ProtocolV1.HostFetchReply.decodeBinary(gotAtHost[0].payload), fetchReply)
  }

  // MARK: - Zero-copy scatter-gather writev delivery & partial write handling

  func testOutboxScatterGatherWritevAndPartialWrites() {
    var outbox = PluginSocketOutbox(maxFrames: 16, maxBytes: 64 * 1024)
    let frames: [PluginSocketFrame] = (0..<5).map { idx in
      makeFrame(
        kind: .call, methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: UInt64(idx + 1),
        payload: Data("frame-\(idx)-payload".utf8))
    }
    for frame in frames {
      XCTAssertEqual(outbox.enqueue(frame), .queued)
    }

    // Verify all 5 frames scatter-gather into 10 iovecs (5 headers + 5 payloads, zero copy)
    // in a single writev call, and handle tiny partial writes crossing header/payload boundaries.
    var captured = Data()
    var firstBatchCount: Int?
    var callCount = 0
    let result = outbox.drain(maxBatch: 64) { iovecs in
      if firstBatchCount == nil { firstBatchCount = iovecs.count }
      callCount += 1
      var budget = 7
      var took = 0
      for vec in iovecs {
        guard budget > 0 else { break }
        let chunk = min(budget, vec.iov_len)
        captured.append(Data(bytes: vec.iov_base, count: chunk))
        budget -= chunk
        took += chunk
      }
      return .wrote(took)
    }

    XCTAssertEqual(result, .drained)
    XCTAssertEqual(
      firstBatchCount, 10, "5 non-empty frames should scatter-gather as 10 iovecs in one writev")
    XCTAssertGreaterThan(callCount, 10, "partial writes should take multiple writev iterations")
    XCTAssertTrue(outbox.isEmpty)
    XCTAssertEqual(outbox.queuedBytes, 0)

    var reader = PluginFrameReader()
    let decoded = reader.append(captured)
    XCTAssertEqual(decoded, frames.map { .frame($0) })
  }

  func testLiveSocketBatchWritevDelivery() throws {
    let pair = try PluginSocketTransport.makeSocketPair()
    let hostQueue = DispatchQueue(label: "test.batch.host", qos: .userInitiated)
    let peerQueue = DispatchQueue(label: "test.batch.peer", qos: .userInitiated)

    let total = 100
    let expected: [PluginSocketFrame] = (0..<total).map { i in
      makeFrame(payload: Data("batch-message-\(i)".utf8))
    }

    let received = LockedBox<[PluginSocketFrame]>([])
    let allArrived = expectation(description: "all 100 batched frames arrive")
    let host = PluginSocketTransport(fd: pair.hostFD, ioQueue: hostQueue) { _ in }
    let peer = PluginSocketTransport(fd: pair.childFD, ioQueue: peerQueue) { event in
      if case .frame(let frame) = event {
        let count = received.withLock {
          $0.append(frame)
          return $0.count
        }
        if count == total { allArrived.fulfill() }
      }
    }
    defer {
      host.close()
      peer.close()
    }

    host.start()
    peer.start()
    host.sendBatch(expected.map { ($0, nil) })

    wait(for: [allArrived], timeout: 3.0)
    XCTAssertEqual(received.withLock { $0 }, expected)
  }

  // MARK: - Partial read fragmentation

  func testPartialReadFragmentationByteByByte() throws {
    let frames = [
      makeFrame(kind: .cancel, methodTag: 0, callID: 1, payload: Data()),
      makeFrame(payload: Data("hello-world".utf8)),
      makeFrame(payload: Data(repeating: 0xab, count: 4096)),
    ]
    var wireStream = Data()
    for frame in frames { wireStream.append(frame.wireData()) }

    // 1. Pure reader fed 1 byte at a time
    var reader = PluginFrameReader()
    var pureDecoded: [PluginSocketFrame] = []
    for byte in wireStream {
      for output in reader.append(Data([byte])) {
        guard case .frame(let frame) = output else { return XCTFail("unexpected \(output)") }
        pureDecoded.append(frame)
      }
    }
    XCTAssertEqual(pureDecoded, frames)
    XCTAssertEqual(reader.bufferedBytes, 0)

    // 2. Live socketpair fed in tiny fragmented chunks
    let pair = try PluginSocketTransport.makeSocketPair()
    let hostQueue = DispatchQueue(label: "test.frag.host", qos: .userInitiated)
    let gotAll = expectation(description: "fragmented frames decoded over socketpair")
    let received = LockedBox<[PluginSocketFrame]>([])
    let host = PluginSocketTransport(fd: pair.hostFD, ioQueue: hostQueue) { event in
      if case .frame(let frame) = event {
        let count = received.withLock {
          $0.append(frame)
          return $0.count
        }
        if count == frames.count { gotAll.fulfill() }
      }
    }
    defer {
      host.close()
      Darwin.close(pair.childFD)
    }
    host.start()

    DispatchQueue.global(qos: .userInitiated).async {
      let chunks = [2, 3, 1, 7, 13, 64, 511]
      var offset = 0
      var step = 0
      wireStream.withUnsafeBytes { raw in
        while offset < raw.count {
          let size = min(chunks[step % chunks.count], raw.count - offset)
          _ = Darwin.write(pair.childFD, raw.baseAddress!.advanced(by: offset), size)
          offset += size
          step += 1
        }
      }
    }

    wait(for: [gotAll], timeout: 3.0)
    XCTAssertEqual(received.withLock { $0 }, frames)
  }

  // MARK: - Oversized & malformed header rejection + immediate close

  func testOversizedFrameHeaderRejectedImmediatelyAndClosesTransport() throws {
    let pair = try PluginSocketTransport.makeSocketPair()
    let hostQueue = DispatchQueue(label: "test.oversized.host", qos: .userInitiated)
    let events = LockedBox<[PluginSocketTransport.Event]>([])
    let closedExp = expectation(description: "transport closes on oversized header")

    let host = PluginSocketTransport(fd: pair.hostFD, maxFrameBytes: 1024, ioQueue: hostQueue) {
      event in
      events.withLock { $0.append(event) }
      if case .closed = event { closedExp.fulfill() }
    }
    defer { Darwin.close(pair.childFD) }
    host.start()

    // Send ONLY the 16-byte header claiming 1025 bytes (zero payload bytes sent!)
    let badHeader = ProtocolV1.FrameHeader(
      payloadLength: 1025, flags: 0, kind: .stateSet, methodTag: 0, callID: 0
    ).encodeBytes()
    badHeader.withUnsafeBytes { raw in
      _ = Darwin.write(pair.childFD, raw.baseAddress, raw.count)
    }

    wait(for: [closedExp], timeout: 3.0)
    XCTAssertEqual(events.withLock { $0 }, [.invalidFrame(.oversized(1025)), .closed])
  }

  func testUnknownFrameKindHeaderRejectedAndClosesTransport() throws {
    let pair = try PluginSocketTransport.makeSocketPair()
    let hostQueue = DispatchQueue(label: "test.badkind.host", qos: .userInitiated)
    let events = LockedBox<[PluginSocketTransport.Event]>([])
    let closedExp = expectation(description: "transport closes on unknown frame kind")

    let host = PluginSocketTransport(fd: pair.hostFD, ioQueue: hostQueue) { event in
      events.withLock { $0.append(event) }
      if case .closed = event { closedExp.fulfill() }
    }
    defer { Darwin.close(pair.childFD) }
    host.start()

    var badHeader = [UInt8](repeating: 0, count: 16)
    badHeader[6] = 0x63  // unknown kind = 99
    badHeader.withUnsafeBytes { raw in
      _ = Darwin.write(pair.childFD, raw.baseAddress, raw.count)
    }

    wait(for: [closedExp], timeout: 3.0)
    let recorded = events.withLock { $0 }
    XCTAssertEqual(recorded.count, 2)
    if case .invalidFrame(.invalidHeader) = recorded[0] {
    } else {
      XCTFail("expected invalidHeader, got \(recorded)")
    }
    XCTAssertEqual(recorded[1], .closed)
  }

  // MARK: - Graceful shutdown(SHUT_WR) EOF teardown under pending writes

  func testGracefulShutdownWriteFlushesPendingBurstBeforeEOFAndReceivesFinalReply() throws {
    let pair = try PluginSocketTransport.makeSocketPair(bufferBytes: 64 * 1024)
    let hostQueue = DispatchQueue(label: "test.shutdown.host", qos: .userInitiated)

    let hostEvents = LockedBox<[PluginSocketTransport.Event]>([])
    let closedExp = expectation(description: "host closes after receiving peer final reply + EOF")
    let host = PluginSocketTransport(fd: pair.hostFD, ioQueue: hostQueue) { event in
      hostEvents.withLock { $0.append(event) }
      if case .closed = event { closedExp.fulfill() }
    }
    host.start()

    // Enqueue 40 x 32 KiB = 1.28 MiB (> kernel socket buffer) then immediately shutdownWrite().
    let frameCount = 40
    let frames: [PluginSocketFrame] = (0..<frameCount).map { idx in
      var payload = Data(repeating: UInt8(idx & 0xff), count: 32 * 1024)
      payload[0] = UInt8(idx)
      return makeFrame(payload: payload)
    }
    host.sendBatch(frames.map { ($0, nil) })
    host.shutdownWrite()

    let finalReply = makeFrame(
      kind: .replyOk, methodTag: ProtocolV1.MethodTag.ping.rawValue, callID: 1,
      payload: ProtocolV1.PingReply(ok: true).encodeBinary())
    let peerDone = expectation(description: "peer read all frames before EOF")
    let peerFrames = LockedBox<[PluginSocketFrame]>([])

    DispatchQueue.global(qos: .userInitiated).async {
      var reader = PluginFrameReader()
      var buf = [UInt8](repeating: 0, count: 16 * 1024)
      while true {
        let n = buf.withUnsafeMutableBytes { Darwin.read(pair.childFD, $0.baseAddress, $0.count) }
        if n == 0 { break }
        if n < 0 {
          if errno == EINTR { continue }
          break
        }
        for output in reader.append(buf[0..<n]) {
          if case .frame(let f) = output {
            peerFrames.withLock { $0.append(f) }
          }
        }
      }
      let wire = finalReply.wireData()
      wire.withUnsafeBytes { raw in
        var sent = 0
        while sent < raw.count {
          let w = Darwin.write(pair.childFD, raw.baseAddress!.advanced(by: sent), raw.count - sent)
          if w <= 0 { break }
          sent += w
        }
      }
      Darwin.close(pair.childFD)
      peerDone.fulfill()
    }

    wait(for: [peerDone, closedExp], timeout: 5.0)
    XCTAssertEqual(peerFrames.withLock { $0 }, frames, "every queued frame must arrive before EOF")
    XCTAssertEqual(hostEvents.withLock { $0 }, [.frame(finalReply), .eof, .closed])
  }

  // MARK: - Replacement-key coalescing & bounded admission overflow

  func testReplacementKeyCoalescingPreservesSubsequenceAndProtectsPartialHead() {
    var outbox = PluginSocketOutbox(maxFrames: 4, maxBytes: 1024)

    let f1 = makeFrame(payload: Data("focus-1".utf8))
    let f2 = makeFrame(payload: Data("call-1".utf8))
    let f3 = makeFrame(payload: Data("ax-val-1".utf8))
    let f4 = makeFrame(payload: Data("focus-2".utf8))
    let f5 = makeFrame(payload: Data("ax-title-1".utf8))
    let f6 = makeFrame(payload: Data("ax-val-2".utf8))

    XCTAssertEqual(outbox.enqueue(f1, coalescingKey: "core:focus.changed"), .queued)
    XCTAssertEqual(outbox.enqueue(f2, coalescingKey: nil), .queued)
    XCTAssertEqual(
      outbox.enqueue(f3, coalescingKey: "core:ax.changed\u{0}42\u{0}AXValueChanged"), .queued)
    XCTAssertEqual(outbox.enqueue(f4, coalescingKey: "core:focus.changed"), .coalesced)
    XCTAssertEqual(
      outbox.enqueue(f5, coalescingKey: "core:ax.changed\u{0}42\u{0}AXTitleChanged"), .queued)
    XCTAssertEqual(
      outbox.enqueue(f6, coalescingKey: "core:ax.changed\u{0}42\u{0}AXValueChanged"), .coalesced)
    let extra = makeFrame(payload: Data("overflow".utf8))
    XCTAssertEqual(outbox.enqueue(extra, coalescingKey: nil), .overflow)
    XCTAssertEqual(outbox.queuedFrames, 4)
    XCTAssertEqual(
      outbox.pendingKeys,
      [
        nil,
        "core:focus.changed",
        "core:ax.changed\u{0}42\u{0}AXTitleChanged",
        "core:ax.changed\u{0}42\u{0}AXValueChanged",
      ])

    var outbox2 = PluginSocketOutbox(maxFrames: 4, maxBytes: 1024)
    XCTAssertEqual(outbox2.enqueue(f1, coalescingKey: "core:focus.changed"), .queued)
    var didPartialWrite = false
    let partialStatus = outbox2.drain { _ in
      if !didPartialWrite {
        didPartialWrite = true
        return .wrote(3)
      }
      return .wouldBlock
    }
    XCTAssertEqual(partialStatus, .wouldBlock)
    XCTAssertEqual(outbox2.enqueue(f4, coalescingKey: "core:focus.changed"), .queued)
    XCTAssertEqual(outbox2.queuedFrames, 2)
  }

  func testTransportOutboundOverflowClosesConnection() throws {
    let pair = try PluginSocketTransport.makeSocketPair()
    let hostQueue = DispatchQueue(label: "test.overflow.host", qos: .userInitiated)
    let events = LockedBox<[PluginSocketTransport.Event]>([])
    let closedExp = expectation(description: "transport closes on outbound overflow")

    let host = PluginSocketTransport(
      fd: pair.hostFD, maxOutboundFrames: 2, maxOutboundBytes: 1024, ioQueue: hostQueue
    ) { event in
      events.withLock { $0.append(event) }
      if case .closed = event { closedExp.fulfill() }
    }
    defer { Darwin.close(pair.childFD) }

    let frame = makeFrame(payload: Data("ping".utf8))
    host.send(frame)
    host.send(frame)
    host.send(frame)

    wait(for: [closedExp], timeout: 3.0)
    XCTAssertEqual(events.withLock { $0 }, [.outboundOverflow, .closed])
  }

  // MARK: - Indexed min-heap & PollScheduler-backed PluginDeadlineWheel

  func testDeadlineHeapScheduleUpdateCancelAndPopOrder() {
    var heap = PluginDeadlineHeap<UInt64>()
    XCTAssertTrue(heap.isEmpty)
    XCTAssertNil(heap.earliestDeadlineMs)

    XCTAssertTrue(heap.schedule(id: 1, deadlineMs: 500))
    XCTAssertFalse(heap.schedule(id: 2, deadlineMs: 800))
    XCTAssertTrue(heap.schedule(id: 3, deadlineMs: 200))
    XCTAssertFalse(heap.schedule(id: 4, deadlineMs: 350))
    XCTAssertFalse(heap.schedule(id: 5, deadlineMs: 250))
    XCTAssertEqual(heap.count, 5)
    XCTAssertEqual(heap.earliestDeadlineMs, 200)

    XCTAssertTrue(heap.schedule(id: 2, deadlineMs: 100))
    XCTAssertEqual(heap.earliestDeadlineMs, 100)

    XCTAssertTrue(heap.cancel(id: 4))
    XCTAssertFalse(heap.contains(4))
    XCTAssertTrue(heap.cancel(id: 2))
    XCTAssertFalse(heap.cancel(id: 2))
    XCTAssertEqual(heap.earliestDeadlineMs, 200)

    XCTAssertTrue(heap.schedule(id: 3, deadlineMs: 600))
    XCTAssertEqual(heap.earliestDeadlineMs, 250)

    XCTAssertEqual(heap.popExpired(atMs: 500), [5, 1])
    XCTAssertEqual(heap.count, 1)
    XCTAssertEqual(heap.earliestDeadlineMs, 600)

    XCTAssertEqual(heap.popExpired(atMs: 600), [3])
    XCTAssertTrue(heap.isEmpty)
    XCTAssertNil(heap.earliestDeadlineMs)
  }

  func testDeadlineWheelFiresInOrderSkipsCancelledAndDisarmsPollScheduler() {
    let scheduler = PollScheduler()
    let wheelQueue = DispatchQueue(label: "test.deadline.wheel", qos: .userInitiated)
    let wheel = PluginDeadlineWheel<UInt64>(
      id: "test:plugin-deadlines", priority: .system, queue: wheelQueue, scheduler: scheduler)

    let fired = LockedBox<[UInt64]>([])
    let allExpectedFired = expectation(description: "un-cancelled deadlines fire in order")

    wheel.schedule(id: 1, afterMs: 25) {
      fired.withLock { $0.append(1) }
    }
    wheel.schedule(id: 2, afterMs: 50) {
      fired.withLock { $0.append(2) }
    }
    wheel.schedule(id: 3, afterMs: 75) {
      fired.withLock { $0.append(3) }
      allExpectedFired.fulfill()
    }
    wheel.cancel(id: 2)

    wait(for: [allExpectedFired], timeout: 3.0)
    XCTAssertEqual(fired.withLock { $0 }, [1, 3])

    let emptyExp = expectation(description: "wheel pending count drops to zero")
    wheel.pendingCount { count in
      XCTAssertEqual(count, 0)
      emptyExp.fulfill()
    }
    wait(for: [emptyExp], timeout: 2.0)

    let disarmedExp = expectation(description: "PollScheduler has no armed registrations")
    scheduler.registeredIDs { ids in
      XCTAssertTrue(ids.isEmpty, "expected disarmed scheduler, got \(ids)")
      disarmedExp.fulfill()
    }
    wait(for: [disarmedExp], timeout: 2.0)
  }

  func testDeadlineWheelCancelAllDisarmsImmediately() {
    let scheduler = PollScheduler()
    let wheelQueue = DispatchQueue(label: "test.deadline.cancelall", qos: .userInitiated)
    let wheel = PluginDeadlineWheel<UInt64>(
      id: "test:plugin-deadlines-cancelall", priority: .high, queue: wheelQueue,
      scheduler: scheduler)

    let fired = LockedBox<Bool>(false)
    wheel.schedule(id: 10, afterMs: 5_000) {
      fired.withLock { $0 = true }
    }
    wheel.schedule(id: 20, afterMs: 10_000) {
      fired.withLock { $0 = true }
    }
    wheel.cancelAll()

    let synced = expectation(description: "wheel queue drained")
    wheel.pendingCount { count in
      XCTAssertEqual(count, 0)
      synced.fulfill()
    }
    wait(for: [synced], timeout: 2.0)

    let disarmedExp = expectation(description: "scheduler disarmed after cancelAll")
    scheduler.registeredIDs { ids in
      XCTAssertTrue(ids.isEmpty)
      disarmedExp.fulfill()
    }
    wait(for: [disarmedExp], timeout: 2.0)
    XCTAssertFalse(fired.withLock { $0 })
  }
}

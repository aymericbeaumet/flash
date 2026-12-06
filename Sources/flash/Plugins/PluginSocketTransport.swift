import Darwin
import Foundation
import os

/// One framed Protocol v1 message: fixed 16-byte header plus zero-AST binary payload.
struct PluginSocketFrame: Sendable, Equatable {
  static let headerBytes = ProtocolV1.FrameHeader.byteCount

  let header: ProtocolV1.FrameHeader
  let payload: Data

  init(header: ProtocolV1.FrameHeader, payload: Data = Data()) {
    self.header = header
    self.payload = payload
  }

  /// Encodes `[16-byte FrameHeader][payload]` into one contiguous buffer
  /// (used for conformance checks and tests; live socket transmission uses
  /// zero-copy scatter-gather `writev` over header + payload directly).
  func wireData() -> Data {
    var data = Data(capacity: Self.headerBytes + payload.count)
    data.append(contentsOf: header.encodeBytes())
    data.append(payload)
    return data
  }
}

/// Incremental decoder for Protocol v1 `[16-byte FrameHeader][payload]` streams.
///
/// Validates `payload_len`, `flags`, `frame_kind`, `method_tag`, and `call_id`
/// upfront from the 16-byte header before waiting for or allocating the payload,
/// and consumes completed frames by advancing a read cursor (amortized O(1)).
struct PluginFrameReader: Sendable {
  enum Reason: Sendable, Equatable {
    case oversized(Int)
    case invalidHeader(String)
  }

  enum Output: Sendable, Equatable {
    case frame(PluginSocketFrame)
    case invalidFrame(Reason)
  }

  let maxFrameBytes: Int
  private var buffer: [UInt8] = []
  private var readOffset = 0
  private(set) var poisoned = false

  private static let compactThresholdBytes = 64 * 1024
  private static let retainCapacityLimitBytes = 256 * 1024

  init(maxFrameBytes: Int = PluginProtocol.maxFrameBytes) {
    self.maxFrameBytes = maxFrameBytes
  }

  var bufferedBytes: Int { buffer.count - readOffset }

  mutating func append(_ data: Data) -> [Output] {
    append(Array(data))
  }

  mutating func append(_ bytes: [UInt8]) -> [Output] {
    guard !poisoned, !bytes.isEmpty else { return [] }
    buffer.append(contentsOf: bytes)
    return drainFrames()
  }

  mutating func append(_ bytes: ArraySlice<UInt8>) -> [Output] {
    guard !poisoned, !bytes.isEmpty else { return [] }
    buffer.append(contentsOf: bytes)
    return drainFrames()
  }

  private mutating func drainFrames() -> [Output] {
    var outputs: [Output] = []

    while buffer.count - readOffset >= PluginSocketFrame.headerBytes {
      let b0 = UInt32(buffer[readOffset])
      let b1 = UInt32(buffer[readOffset + 1]) << 8
      let b2 = UInt32(buffer[readOffset + 2]) << 16
      let b3 = UInt32(buffer[readOffset + 3]) << 24
      let rawLength = b0 | b1 | b2 | b3
      if rawLength > UInt32(maxFrameBytes) {
        let reported = Int(min(UInt64(rawLength), UInt64(Int.max)))
        outputs.append(poison(.oversized(reported)))
        return outputs
      }

      let header: ProtocolV1.FrameHeader
      do {
        header = try ProtocolV1.FrameHeader.decodeBytes(
          buffer, offset: readOffset, maxFrameBytes: maxFrameBytes)
      } catch let error as ProtocolV1BinaryError {
        switch error {
        case .invalidHeader(let detail):
          outputs.append(poison(.invalidHeader(detail)))
        default:
          outputs.append(poison(.invalidHeader(String(describing: error))))
        }
        return outputs
      } catch {
        outputs.append(poison(.invalidHeader(String(describing: error))))
        return outputs
      }

      let length = Int(header.payloadLength)
      let frameBytes = PluginSocketFrame.headerBytes + length
      guard buffer.count - readOffset >= frameBytes else { break }

      let payloadStart = readOffset + PluginSocketFrame.headerBytes
      let payload = length == 0 ? Data() : Data(buffer[payloadStart..<(payloadStart + length)])
      readOffset += frameBytes
      outputs.append(.frame(PluginSocketFrame(header: header, payload: payload)))
    }

    compactIfNeeded()
    return outputs
  }

  private mutating func compactIfNeeded() {
    if readOffset == buffer.count {
      let keep = buffer.capacity <= Self.retainCapacityLimitBytes
      buffer.removeAll(keepingCapacity: keep)
      readOffset = 0
    } else if readOffset >= Self.compactThresholdBytes, readOffset * 2 >= buffer.count {
      buffer.removeFirst(readOffset)
      readOffset = 0
    }
  }

  private mutating func poison(_ reason: Reason) -> Output {
    poisoned = true
    buffer.removeAll(keepingCapacity: false)
    readOffset = 0
    return .invalidFrame(reason)
  }
}

/// Bounded outbound frame queue with replacement-key coalescing and zero-copy
/// scatter-gather batched `writev` draining.
///
/// Each queued frame keeps its 16-byte header separate from its payload `Data`
/// so `writev` gathers `[iovec(header), iovec(payload)]` without copying the
/// payload buffer. Replacement events carrying a `coalescingKey` drop any
/// earlier unsent frame with the same key and join the tail. A head frame whose
/// bytes are already partially written is never coalesced away.
struct PluginSocketOutbox: Sendable {
  enum Admission: Sendable, Equatable {
    case queued
    case coalesced
    case overflow
  }

  enum DrainResult: Sendable, Equatable {
    case drained
    case wouldBlock
    case failed(Int32)
  }

  private struct Entry: Sendable {
    let headerBytes: [UInt8]
    let payload: Data
    let coalescingKey: String?

    var totalBytes: Int { headerBytes.count + payload.count }
  }

  static let defaultWritevBatch = 64

  let maxFrames: Int
  let maxBytes: Int
  private var entries: [Entry] = []
  private var head = 0
  private var headOffset = 0
  private(set) var queuedFrames = 0
  private(set) var queuedBytes = 0

  init(
    maxFrames: Int = PluginProtocol.maxOutboundFrames,
    maxBytes: Int = PluginProtocol.maxOutboundBytes
  ) {
    self.maxFrames = maxFrames
    self.maxBytes = maxBytes
  }

  var isEmpty: Bool { queuedFrames == 0 }

  /// Queued coalescing keys from oldest to newest (nil for non-coalesced frames).
  var pendingKeys: [String?] {
    entries[head..<entries.count].map(\.coalescingKey)
  }

  mutating func enqueue(_ frame: PluginSocketFrame, coalescingKey: String? = nil) -> Admission {
    let entry = Entry(
      headerBytes: frame.header.encodeBytes(),
      payload: frame.payload,
      coalescingKey: coalescingKey)
    let entryBytes = entry.totalBytes

    var supersededIndex: Int?
    if let key = coalescingKey {
      for index in head..<entries.count {
        if index == head, headOffset > 0 { continue }
        if entries[index].coalescingKey == key {
          supersededIndex = index
          break
        }
      }
    }

    let freedFrames = supersededIndex == nil ? 0 : 1
    let freedBytes = supersededIndex.map { entries[$0].totalBytes } ?? 0
    let projectedFrames = queuedFrames - freedFrames + 1
    let projectedBytes = queuedBytes - freedBytes + entryBytes

    guard projectedFrames <= maxFrames, projectedBytes <= maxBytes else {
      return .overflow
    }

    if let index = supersededIndex {
      entries.remove(at: index)
      queuedFrames -= 1
      queuedBytes -= freedBytes
    }

    entries.append(entry)
    queuedFrames += 1
    queuedBytes += entryBytes
    return supersededIndex == nil ? .queued : .coalesced
  }

  /// Drains pending frames into `fd` using batched scatter-gather `writev`.
  mutating func drain(fd: Int32, maxBatch: Int = defaultWritevBatch) -> DrainResult {
    drain(maxBatch: maxBatch) { iovecs in
      while true {
        let written = iovecs.withUnsafeBufferPointer { buffer in
          Darwin.writev(fd, buffer.baseAddress, Int32(buffer.count))
        }
        if written < 0 {
          if errno == EINTR { continue }
          if errno == EAGAIN || errno == EWOULDBLOCK { return .wouldBlock }
          return .error(errno)
        }
        return .wrote(written)
      }
    }
  }

  enum WriteStep: Sendable, Equatable {
    case wrote(Int)
    case wouldBlock
    case error(Int32)
  }

  /// Pure batched drain step accepting an injectable `writev` closure for
  /// deterministic testing of partial writes and scatter-gather batching.
  mutating func drain(
    maxBatch: Int = defaultWritevBatch,
    writev: ([iovec]) -> WriteStep
  ) -> DrainResult {
    let iovLimit = max(1, min(maxBatch, Int(IOV_MAX)))
    while head < entries.count {
      var batchEnd = head
      var plannedIOVecs = 0
      while batchEnd < entries.count {
        let offset = batchEnd == head ? headOffset : 0
        let entry = entries[batchEnd]
        let needed =
          (offset < entry.headerBytes.count ? 1 : 0)
          + (!entry.payload.isEmpty && offset < entry.totalBytes ? 1 : 0)
        if plannedIOVecs > 0 && plannedIOVecs + needed > iovLimit {
          break
        }
        plannedIOVecs += min(needed, iovLimit - plannedIOVecs)
        batchEnd += 1
        if plannedIOVecs >= iovLimit { break }
      }

      var iovecs: [iovec] = []
      iovecs.reserveCapacity(plannedIOVecs)
      let step = withPinnedIOVecs(
        index: head,
        endIndex: batchEnd,
        firstOffset: headOffset,
        iovLimit: iovLimit,
        iovecs: &iovecs
      ) {
        writev($0)
      }
      switch step {
      case .wouldBlock:
        return .wouldBlock
      case .error(let code):
        return .failed(code)
      case .wrote(0):
        return .wouldBlock
      case .wrote(let totalWritten):
        advance(by: totalWritten)
      }
    }
    return .drained
  }

  mutating func removeAll() {
    entries.removeAll(keepingCapacity: false)
    head = 0
    headOffset = 0
    queuedFrames = 0
    queuedBytes = 0
  }

  private func withPinnedIOVecs<R>(
    index: Int,
    endIndex: Int,
    firstOffset: Int,
    iovLimit: Int,
    iovecs: inout [iovec],
    body: ([iovec]) -> R
  ) -> R {
    guard index < endIndex, iovecs.count < iovLimit else { return body(iovecs) }
    let entry = entries[index]
    let offset = index == head ? firstOffset : 0
    let headerLen = entry.headerBytes.count

    if offset < headerLen {
      return entry.headerBytes.withUnsafeBytes { headerRaw in
        if let base = headerRaw.baseAddress {
          let pointer = UnsafeMutableRawPointer(mutating: base.advanced(by: offset))
          iovecs.append(iovec(iov_base: pointer, iov_len: headerLen - offset))
        }
        if !entry.payload.isEmpty, iovecs.count < iovLimit {
          return entry.payload.withUnsafeBytes { payloadRaw in
            if let base = payloadRaw.baseAddress {
              let pointer = UnsafeMutableRawPointer(mutating: base)
              iovecs.append(iovec(iov_base: pointer, iov_len: payloadRaw.count))
            }
            return withPinnedIOVecs(
              index: index + 1, endIndex: endIndex, firstOffset: firstOffset,
              iovLimit: iovLimit, iovecs: &iovecs, body: body)
          }
        }
        return withPinnedIOVecs(
          index: index + 1, endIndex: endIndex, firstOffset: firstOffset,
          iovLimit: iovLimit, iovecs: &iovecs, body: body)
      }
    }

    let payloadOffset = offset - headerLen
    guard payloadOffset < entry.payload.count else {
      return withPinnedIOVecs(
        index: index + 1, endIndex: endIndex, firstOffset: firstOffset,
        iovLimit: iovLimit, iovecs: &iovecs, body: body)
    }
    return entry.payload.withUnsafeBytes { payloadRaw in
      if let base = payloadRaw.baseAddress {
        let pointer = UnsafeMutableRawPointer(mutating: base.advanced(by: payloadOffset))
        iovecs.append(iovec(iov_base: pointer, iov_len: payloadRaw.count - payloadOffset))
      }
      return withPinnedIOVecs(
        index: index + 1, endIndex: endIndex, firstOffset: firstOffset,
        iovLimit: iovLimit, iovecs: &iovecs, body: body)
    }
  }

  private mutating func advance(by writtenBytes: Int) {
    var remaining = writtenBytes
    while remaining > 0, head < entries.count {
      let frameLength = entries[head].totalBytes
      let frameRemaining = frameLength - headOffset
      if remaining < frameRemaining {
        headOffset += remaining
        return
      }
      remaining -= frameRemaining
      queuedFrames -= 1
      queuedBytes -= frameLength
      head += 1
      headOffset = 0
    }
    if head == entries.count {
      entries.removeAll(keepingCapacity: true)
      head = 0
      headOffset = 0
    } else if head >= 64, head * 2 >= entries.count {
      entries.removeFirst(head)
      head = 0
    }
  }
}

/// Closes a socket descriptor once every dispatch source watching it has
/// finished cancellation, preventing descriptor reuse races.
private final class SocketDescriptorCloser: @unchecked Sendable {
  private let fd: Int32
  private var remaining: Int

  init(fd: Int32, sources: Int) {
    self.fd = fd
    self.remaining = sources
  }

  func release() {
    remaining -= 1
    if remaining == 0 {
      Darwin.close(fd)
    }
  }
}

/// Non-blocking POSIX `AF_UNIX` `SOCK_STREAM` transport speaking Protocol v1
/// `[16-byte FrameHeader][payload]` frames with zero-copy scatter-gather
/// `writev` draining on a dedicated I/O queue.
final class PluginSocketTransport: @unchecked Sendable {
  struct SocketPair: Sendable, Equatable {
    let hostFD: Int32
    let childFD: Int32
  }

  /// One-shot per-plugin `AF_UNIX` handshake listener bound in a private user
  /// directory. The host accepts one connection, verifies `LOCAL_PEERPID ==
  /// childPID`, and immediately unlinks `path` + closes `serverFD`.
  struct HandshakeListener: Sendable, Equatable {
    let serverFD: Int32
    let path: String
  }

  private static let handshakeSequence = OSAllocatedUnfairLock(initialState: UInt64(0))

  static func makeHandshakeListener() throws -> HandshakeListener {
    let seq = handshakeSequence.withLock { value -> UInt64 in
      value &+= 1
      return value
    }
    let rawTmp = NSTemporaryDirectory()
    let canonicalTmp: String = {
      if let resolved = Darwin.realpath(rawTmp, nil) {
        defer { free(resolved) }
        return String(cString: resolved)
      }
      return URL(fileURLWithPath: rawTmp, isDirectory: true).resolvingSymlinksInPath().path
    }()
    let candidate = URL(fileURLWithPath: canonicalTmp, isDirectory: true)
      .appendingPathComponent("fp-\(getpid())-\(seq).sock").path
    let path: String
    if candidate.utf8.count < 100 {
      path = candidate
    } else {
      path = "/private/tmp/flp-\(getuid())-\(getpid())-\(seq).sock"
    }

    let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard serverFD >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    do {
      try configureDescriptor(serverFD, closeOnExec: true, nonBlocking: true)
      _ = Darwin.unlink(path)
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      let utf8 = Array(path.utf8)
      let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
      guard utf8.count < maxPathLen else {
        throw POSIXError(.ENAMETOOLONG)
      }
      withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: utf8)
        raw[utf8.count] = 0
      }
      let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
      let bindRC = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
          Darwin.bind(serverFD, sockPtr, addrLen)
        }
      }
      guard bindRC == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      _ = Darwin.chmod(path, 0o600)
      guard Darwin.listen(serverFD, 4) == 0 else {
        _ = Darwin.unlink(path)
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      return HandshakeListener(serverFD: serverFD, path: path)
    } catch {
      Darwin.close(serverFD)
      _ = Darwin.unlink(path)
      throw error
    }
  }

  /// Reads the kernel-authenticated peer PID of a connected macOS `AF_UNIX`
  /// stream socket via `LOCAL_PEERPID`.
  static func peerPID(of fd: Int32) -> pid_t? {
    var pid: pid_t = 0
    var len = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0, pid > 0 else {
      return nil
    }
    return pid
  }

  static func configureSocketBuffers(_ fd: Int32, bufferBytes: Int32 = defaultSocketBufferBytes) {
    var size = bufferBytes
    let length = socklen_t(MemoryLayout<Int32>.size)
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, length)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, length)
  }

  enum Event: Sendable, Equatable {
    case frame(PluginSocketFrame)
    case eof
    case invalidFrame(PluginFrameReader.Reason)
    case outboundOverflow
    case inboundOverflow
    case ioError(Int32)
    case closed
  }

  /// Shared fallback serial POSIX I/O queue (live plugins use per-plugin I/O queues).
  static let sharedIOQueue = DispatchQueue(label: "flash.plugin.socket.io", qos: .userInitiated)

  private static let defaultSocketBufferBytes: Int32 = 256 * 1024
  private static let readChunkBytes = 64 * 1024

  /// Creates an `AF_UNIX` stream socket pair with `SO_NOSIGPIPE` on both ends
  /// and `FD_CLOEXEC` + `O_NONBLOCK` on `hostFD` (used by unit tests).
  static func makeSocketPair(bufferBytes: Int32 = defaultSocketBufferBytes) throws -> SocketPair {
    var fds: [Int32] = [-1, -1]
    guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let hostFD = fds[0]
    let childFD = fds[1]
    do {
      try configureDescriptor(hostFD, closeOnExec: true, nonBlocking: true)
      try configureDescriptor(childFD, closeOnExec: false, nonBlocking: false)
    } catch {
      Darwin.close(hostFD)
      Darwin.close(childFD)
      throw error
    }
    configureSocketBuffers(hostFD, bufferBytes: bufferBytes)
    configureSocketBuffers(childFD, bufferBytes: bufferBytes)
    return SocketPair(hostFD: hostFD, childFD: childFD)
  }

  /// Configures `SO_NOSIGPIPE`, optional `FD_CLOEXEC`, and optional `O_NONBLOCK`.
  static func configureDescriptor(_ fd: Int32, closeOnExec: Bool, nonBlocking: Bool) throws {
    var noSigPipe: Int32 = 1
    guard
      setsockopt(
        fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0
    else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    if closeOnExec {
      guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }
    if nonBlocking {
      let flags = fcntl(fd, F_GETFL)
      guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }
  }

  let fd: Int32
  let ioQueue: DispatchQueue
  private let onEvent: @Sendable (Event) -> Void

  // All mutable state below is confined to `ioQueue`.
  private var reader: PluginFrameReader
  private var outbox: PluginSocketOutbox
  private var inboundBudget = PluginTransportBudget()
  private var readSource: DispatchSourceRead?
  private var writeSource: DispatchSourceWrite?
  private var started = false
  private var readSourceCancelled = false
  private var readSourceSuspended = false
  private var writeSourceResumed = false
  private var readEnded = false
  private var writeShutdownPending = false
  private var writeShutdownSent = false
  private var closed = false
  private var readBuffer = [UInt8](repeating: 0, count: readChunkBytes)

  init(
    fd: Int32,
    maxFrameBytes: Int = PluginProtocol.maxFrameBytes,
    maxOutboundFrames: Int = PluginProtocol.maxOutboundFrames,
    maxOutboundBytes: Int = PluginProtocol.maxOutboundBytes,
    ioQueue: DispatchQueue = PluginSocketTransport.sharedIOQueue,
    onEvent: @escaping @Sendable (Event) -> Void
  ) {
    self.fd = fd
    self.ioQueue = ioQueue
    self.onEvent = onEvent
    self.reader = PluginFrameReader(maxFrameBytes: maxFrameBytes)
    self.outbox = PluginSocketOutbox(maxFrames: maxOutboundFrames, maxBytes: maxOutboundBytes)
  }

  deinit {
    if !closed {
      if started {
        if !readSourceCancelled {
          readSource?.cancel()
        }
        if readSourceSuspended {
          readSource?.resume()
          readSourceSuspended = false
        }
        writeSource?.cancel()
        if !writeSourceResumed {
          writeSource?.resume()
          writeSourceResumed = true
        }
      } else if fd >= 0 {
        Darwin.close(fd)
      }
    }
  }

  /// Begins non-blocking event-driven reads and writes on `ioQueue`.
  func start() {
    ioQueue.async { [self] in
      guard !started, !closed else { return }
      started = true
      inboundBudget.begin(1)
      try? Self.configureDescriptor(fd, closeOnExec: true, nonBlocking: true)

      let closer = SocketDescriptorCloser(fd: fd, sources: 2)
      let release: @Sendable () -> Void = { closer.release() }

      let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
      readSource.setEventHandler { [weak self] in self?.handleReadable() }
      readSource.setCancelHandler(handler: release)

      let writeSource = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: ioQueue)
      writeSource.setEventHandler { [weak self] in self?.flushOutbound() }
      writeSource.setCancelHandler(handler: release)

      self.readSource = readSource
      self.writeSource = writeSource
      readSource.resume()
      if !outbox.isEmpty || writeShutdownPending {
        flushOutbound()
      }
    }
  }

  /// Enqueues `frame` for batched `writev` delivery. Frames with the same
  /// `coalescingKey` supersede earlier unsent frames with that key.
  func send(_ frame: PluginSocketFrame, coalescingKey: String? = nil) {
    ioQueue.async { [self] in
      guard !closed, !writeShutdownPending, !writeShutdownSent else { return }
      let admission = outbox.enqueue(frame, coalescingKey: coalescingKey)
      if admission == .overflow {
        onEvent(.outboundOverflow)
        teardownOnQueue()
        return
      }
      if started {
        flushOutbound()
      }
    }
  }

  /// Enqueues multiple frames in order before issuing a single batched `writev`.
  func sendBatch(_ frames: [(frame: PluginSocketFrame, coalescingKey: String?)]) {
    ioQueue.async { [self] in
      guard !closed, !writeShutdownPending, !writeShutdownSent else { return }
      for item in frames {
        let admission = outbox.enqueue(item.frame, coalescingKey: item.coalescingKey)
        if admission == .overflow {
          onEvent(.outboundOverflow)
          teardownOnQueue()
          return
        }
      }
      if started {
        flushOutbound()
      }
    }
  }

  /// Initiates graceful write-half EOF (`shutdown(fd, SHUT_WR)`). Any queued
  /// outbound frames finish draining via `writev` before `SHUT_WR` is sent,
  /// while the read half remains open for the peer's final replies.
  func shutdownWrite() {
    ioQueue.async { [self] in
      guard !closed, !writeShutdownPending, !writeShutdownSent else { return }
      writeShutdownPending = true
      if started {
        flushOutbound()
      }
    }
  }

  /// Immediately tears down both directions and closes the socket descriptor.
  func close() {
    ioQueue.async { [self] in
      teardownOnQueue()
    }
  }

  /// Release one inbound frame's budget reservation after downstream handling
  /// finishes and resume reading if the socket was paused under backpressure.
  func releaseInboundBudget(_ reservation: PluginTransportBudget.Reservation) {
    ioQueue.async { [self] in
      guard !closed else { return }
      inboundBudget.release(reservation)
      resumeReadSourceIfSuspended()
    }
  }

  /// Reserve inbound frame budget on `ioQueue`; returns nil when backpressured.
  func reserveInboundBudget(bytes: Int) -> PluginTransportBudget.Reservation? {
    inboundBudget.reserve(.readFrames, bytes: bytes)
  }

  // MARK: - Private I/O reactor (confined to ioQueue)

  private func handleReadable() {
    guard !closed, !readEnded, !readSourceSuspended else { return }
    var burstFrames = 0
    let maxBurstFrames = PluginProtocol.maxInboundFrames
    while !closed, !readEnded, !readSourceSuspended {
      let count = readBuffer.withUnsafeMutableBytes { raw in
        Darwin.read(fd, raw.baseAddress, raw.count)
      }
      if count == 0 {
        readEnded = true
        cancelReadSource()
        onEvent(.eof)
        if writeShutdownSent {
          teardownOnQueue()
        }
        return
      }
      if count < 0 {
        if errno == EINTR { continue }
        if errno == EAGAIN || errno == EWOULDBLOCK { return }
        let code = errno
        onEvent(.ioError(code))
        teardownOnQueue()
        return
      }

      let outputs = reader.append(readBuffer[0..<count])
      for output in outputs {
        guard !closed else { return }
        switch output {
        case .frame(let frame):
          let wireBytes = frame.payload.count + PluginSocketFrame.headerBytes
          guard let reservation = inboundBudget.reserve(.readFrames, bytes: wireBytes) else {
            onEvent(.inboundOverflow)
            teardownOnQueue()
            return
          }
          onEvent(.frame(frame))
          inboundBudget.release(reservation)
          burstFrames += 1
          if burstFrames >= maxBurstFrames {
            suspendReadSource()
            ioQueue.async { [weak self] in self?.resumeReadSourceIfSuspended() }
            return
          }
        case .invalidFrame(let reason):
          onEvent(.invalidFrame(reason))
          teardownOnQueue()
          return
        }
      }
    }
  }

  private func suspendReadSource() {
    guard !readSourceSuspended, !readSourceCancelled, let readSource else { return }
    readSource.suspend()
    readSourceSuspended = true
  }

  private func resumeReadSourceIfSuspended() {
    guard readSourceSuspended, !readSourceCancelled, !closed, let readSource else { return }
    readSource.resume()
    readSourceSuspended = false
  }

  private func flushOutbound() {
    guard !closed else { return }
    switch outbox.drain(fd: fd) {
    case .drained:
      suspendWriteSource()
      if writeShutdownPending, !writeShutdownSent {
        writeShutdownSent = true
        _ = Darwin.shutdown(fd, SHUT_WR)
        if readEnded {
          teardownOnQueue()
        }
      }
    case .wouldBlock:
      resumeWriteSource()
    case .failed(let code):
      onEvent(.ioError(code))
      teardownOnQueue()
    }
  }

  private func resumeWriteSource() {
    guard !writeSourceResumed, let writeSource else { return }
    writeSource.resume()
    writeSourceResumed = true
  }

  private func suspendWriteSource() {
    guard writeSourceResumed, let writeSource else { return }
    writeSource.suspend()
    writeSourceResumed = false
  }

  private func cancelReadSource() {
    guard !readSourceCancelled, let readSource else { return }
    readSourceCancelled = true
    readSource.cancel()
    if readSourceSuspended {
      readSource.resume()
      readSourceSuspended = false
    }
  }

  private func teardownOnQueue() {
    guard !closed else { return }
    closed = true
    outbox.removeAll()
    if started {
      cancelReadSource()
      writeSource?.cancel()
      if !writeSourceResumed {
        writeSource?.resume()
        writeSourceResumed = true
      }
      readSource = nil
      writeSource = nil
    } else if fd >= 0 {
      Darwin.close(fd)
    }
    onEvent(.closed)
  }
}

// MARK: - Indexed min-heap deadline wheel on PollScheduler

/// Pure indexed binary min-heap for O(log n) RPC deadline scheduling and
/// O(log n) arbitrary cancellation with zero tombstone buildup.
struct PluginDeadlineHeap<ID: Hashable & Sendable>: Sendable {
  struct Entry: Sendable, Equatable {
    let id: ID
    let deadlineMs: Int
  }

  private var heap: [Entry] = []
  private var indexByID: [ID: Int] = [:]

  var count: Int { heap.count }
  var isEmpty: Bool { heap.isEmpty }
  var earliestDeadlineMs: Int? { heap.first?.deadlineMs }

  func contains(_ id: ID) -> Bool { indexByID[id] != nil }

  /// Inserts or updates `id`'s deadline. Returns `true` if `earliestDeadlineMs`
  /// changed.
  @discardableResult
  mutating func schedule(id: ID, deadlineMs: Int) -> Bool {
    let previousEarliest = earliestDeadlineMs
    if let existing = indexByID[id] {
      let oldDeadline = heap[existing].deadlineMs
      heap[existing] = Entry(id: id, deadlineMs: deadlineMs)
      if deadlineMs < oldDeadline {
        siftUp(from: existing)
      } else if deadlineMs > oldDeadline {
        siftDown(from: existing)
      }
    } else {
      let index = heap.count
      heap.append(Entry(id: id, deadlineMs: deadlineMs))
      indexByID[id] = index
      siftUp(from: index)
    }
    return earliestDeadlineMs != previousEarliest
  }

  /// Cancels `id` in O(log n). Returns `true` if `id` existed.
  @discardableResult
  mutating func cancel(id: ID) -> Bool {
    guard let index = indexByID.removeValue(forKey: id) else { return false }
    let last = heap.removeLast()
    if index < heap.count {
      let removedDeadline = heap[index].deadlineMs
      heap[index] = last
      indexByID[last.id] = index
      if last.deadlineMs < removedDeadline {
        siftUp(from: index)
      } else {
        siftDown(from: index)
      }
    }
    return true
  }

  /// Pops every entry whose `deadlineMs <= nowMs` in deadline order.
  mutating func popExpired(atMs nowMs: Int) -> [ID] {
    var expired: [ID] = []
    while let root = heap.first, root.deadlineMs <= nowMs {
      expired.append(root.id)
      _ = removeRoot()
    }
    return expired
  }

  mutating func removeAll() {
    heap.removeAll(keepingCapacity: false)
    indexByID.removeAll(keepingCapacity: false)
  }

  private mutating func removeRoot() -> Entry {
    let root = heap[0]
    indexByID.removeValue(forKey: root.id)
    let last = heap.removeLast()
    if !heap.isEmpty {
      heap[0] = last
      indexByID[last.id] = 0
      siftDown(from: 0)
    }
    return root
  }

  private mutating func siftUp(from startIndex: Int) {
    var child = startIndex
    while child > 0 {
      let parent = (child - 1) / 2
      if heap[child].deadlineMs >= heap[parent].deadlineMs { break }
      swapEntries(child, parent)
      child = parent
    }
  }

  private mutating func siftDown(from startIndex: Int) {
    var parent = startIndex
    let total = heap.count
    while true {
      let left = 2 * parent + 1
      let right = left + 1
      var smallest = parent
      if left < total, heap[left].deadlineMs < heap[smallest].deadlineMs {
        smallest = left
      }
      if right < total, heap[right].deadlineMs < heap[smallest].deadlineMs {
        smallest = right
      }
      if smallest == parent { break }
      swapEntries(parent, smallest)
      parent = smallest
    }
  }

  private mutating func swapEntries(_ a: Int, _ b: Int) {
    heap.swapAt(a, b)
    indexByID[heap[a].id] = a
    indexByID[heap[b].id] = b
  }
}

/// Min-heap RPC deadline tracker backed by a single `PollDeadline`
/// (`PollScheduler.scheduleOnce`) registration.
final class PluginDeadlineWheel<ID: Hashable & Sendable>: @unchecked Sendable {
  let queue: DispatchQueue
  private let priority: PollScheduler.Priority
  private let deadline: PollDeadline
  private let clock: @Sendable () -> Int

  // Confined to `queue`.
  private var heap = PluginDeadlineHeap<ID>()
  private var handlers: [ID: @Sendable () -> Void] = [:]
  private var armedAtMs: Int?

  init(
    id: String = "core:plugin-rpc-deadlines",
    priority: PollScheduler.Priority = .high,
    queue: DispatchQueue = PluginSocketTransport.sharedIOQueue,
    scheduler: PollScheduler = .shared,
    clock: @escaping @Sendable () -> Int = { PollScheduler.continuousNowMs() }
  ) {
    self.queue = queue
    self.priority = priority
    self.deadline = PollDeadline(id, priority: priority, on: queue, scheduler: scheduler)
    self.clock = clock
  }

  /// Arms or updates a deadline for `id` firing `afterMs` from now.
  func schedule(id: ID, afterMs: Int, onExpire: @escaping @Sendable () -> Void) {
    queue.async { [self] in
      let now = clock()
      let targetMs = now + max(0, afterMs)
      handlers[id] = onExpire
      heap.schedule(id: id, deadlineMs: targetMs)
      rearmOnQueue(now: now)
    }
  }

  /// Cancels `id`'s deadline immediately.
  func cancel(id: ID) {
    queue.async { [self] in
      handlers.removeValue(forKey: id)
      guard heap.cancel(id: id) else { return }
      rearmOnQueue(now: clock())
    }
  }

  /// Drops every pending deadline and disarms the shared `PollDeadline`.
  func cancelAll() {
    queue.async { [self] in
      handlers.removeAll(keepingCapacity: false)
      heap.removeAll()
      armedAtMs = nil
      deadline.cancel()
    }
  }

  /// Active pending count, for diagnostics and tests.
  func pendingCount(completion: @escaping @Sendable (Int) -> Void) {
    queue.async { [self] in completion(heap.count) }
  }

  private func rearmOnQueue(now: Int) {
    guard let earliest = heap.earliestDeadlineMs else {
      armedAtMs = nil
      deadline.cancel()
      return
    }
    guard armedAtMs != earliest else { return }
    armedAtMs = earliest
    let delayMs = max(0, earliest - now)
    deadline.arm(afterMs: delayMs, priority: priority) { [weak self] in
      self?.fireOnQueue()
    }
  }

  private func fireOnQueue() {
    armedAtMs = nil
    let now = clock()
    let expired = heap.popExpired(atMs: now)
    var callbacks: [@Sendable () -> Void] = []
    callbacks.reserveCapacity(expired.count)
    for id in expired {
      if let handler = handlers.removeValue(forKey: id) {
        callbacks.append(handler)
      }
    }
    rearmOnQueue(now: now)
    for callback in callbacks {
      callback()
    }
  }
}

import CFlashTerminal
import Darwin
import FlashCore
import FlashTerminal
import Foundation
import os

/// Owns a single out-of-process standalone plugin child (or an attached
/// in-process `socketpair` descriptor for tests) speaking Protocol v1 binary
/// frames over `PluginSocketTransport`.
///
/// Spawns directly with `posix_spawn` + `POSIX_SPAWN_CLOEXEC_DEFAULT` and
/// passes a one-shot per-plugin `AF_UNIX` handshake socket path via
/// `FLASH_PLUGIN_SOCK` (never inheriting extra file descriptors). On accept,
/// the host verifies `LOCAL_PEERPID == childPID` and immediately `unlink()`s
/// the socket path before starting the framed transport.
final class PluginChildConnection: @unchecked Sendable {
  struct SpawnSpec: Sendable {
    /// Absolute executable path (`argv[0]`) plus arguments.
    let argv: [String]
    let environment: [String: String]
    let workingDirectory: String
    let label: String
  }

  enum Event: Sendable {
    case frame(ProtocolV1.Frame)
    case malformedFrame(reason: String, callID: UInt64?)
    case stderrLine(String)
    case transportError(String)
    case exited(status: Int32?)
  }

  let pid: pid_t?
  let startedAt: Date
  let spawnTiming: PluginSpawnTiming?
  let label: String
  let ioQueue: DispatchQueue

  private let onEvent: @Sendable (Event) -> Void

  private let stateLock = NSLock()
  private var transport: PluginSocketTransport?
  private var acceptSource: DispatchSourceRead?
  private var handshakeSocketPath: String?
  private var pendingOutbound: [(frame: PluginSocketFrame, coalescingKey: String?)] = []
  private var pendingShutdownWrite = false
  private var closed = false
  private var processExited: Bool
  private var socketEOF = false
  private var exitReported = false
  private var exitStatus: Int32?
  private var stderrSource: DispatchSourceRead?
  private var exitSource: DispatchSourceProcess?
  private var stderrCollector = PluginStderrLines()
  private var lastInboundMonotonicNs: UInt64 = DispatchTime.now().uptimeNanoseconds
  private let exitSemaphore = DispatchSemaphore(value: 0)
  private let instanceTag = UUID().uuidString
  private lazy var closeDrainDeadline = PollDeadline(
    "core:plugin_eof:\(label):\(instanceTag)", priority: .high, on: ioQueue)
  private lazy var connectDeadline = PollDeadline(
    "core:plugin_connect:\(label):\(instanceTag)", priority: .high, on: ioQueue)

  var lastInboundAtNs: UInt64 {
    stateLock.lock()
    defer { stateLock.unlock() }
    return lastInboundMonotonicNs
  }

  var isRunning: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return !closed && !processExited
  }

  // MARK: - Constructors

  /// Spawn a child process that connects back to the one-shot `AF_UNIX`
  /// handshake socket named by `FLASH_PLUGIN_SOCK`. Takes ownership of
  /// `listener` (closing/unlinking it on failure or after accept).
  static func spawn(
    spec: SpawnSpec,
    listener existingListener: PluginSocketTransport.HandshakeListener? = nil,
    ioQueue: DispatchQueue? = nil,
    onEvent: @escaping @Sendable (Event) -> Void
  ) throws -> PluginChildConnection {
    let listener: PluginSocketTransport.HandshakeListener
    if let existingListener {
      listener = existingListener
    } else {
      listener = try PluginSocketTransport.makeHandshakeListener()
    }
    func cleanupListener() {
      Darwin.close(listener.serverFD)
      _ = Darwin.unlink(listener.path)
    }

    guard let executable = spec.argv.first, !executable.isEmpty else {
      cleanupListener()
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
    }
    var errFDs: [Int32] = [-1, -1]
    guard Darwin.pipe(&errFDs) == 0 else {
      let code = errno
      cleanupListener()
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    let errRead = errFDs[0]
    let errWrite = errFDs[1]
    _ = fcntl(errRead, F_SETFD, FD_CLOEXEC)
    _ = fcntl(errWrite, F_SETFD, FD_CLOEXEC)
    let flags = fcntl(errRead, F_GETFL)
    if flags >= 0 { _ = fcntl(errRead, F_SETFL, flags | O_NONBLOCK) }

    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
      posix_spawn_file_actions_destroy(&actions)
      posix_spawnattr_destroy(&attributes)
    }

    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, errWrite, STDERR_FILENO)
    if !spec.workingDirectory.isEmpty {
      flash_spawn_file_actions_addchdir(&actions, spec.workingDirectory)
    }

    var mask = sigset_t()
    var defaults = sigset_t()
    sigemptyset(&mask)
    sigfillset(&defaults)
    sigdelset(&defaults, SIGKILL)
    sigdelset(&defaults, SIGSTOP)
    posix_spawnattr_setsigmask(&attributes, &mask)
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    posix_spawnattr_setpgroup(&attributes, 0)
    posix_spawnattr_setflags(
      &attributes,
      Int16(
        POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK
          | POSIX_SPAWN_SETSIGDEF))

    var env = spec.environment
    env[ProtocolV1.Transport.envSockVar] = listener.path

    let spawnStart = DispatchTime.now().uptimeNanoseconds
    var childPID: pid_t = 0
    let rc = ProcessGroupSpawn.withCStringArray(spec.argv) { argvPtr in
      ProcessGroupSpawn.withCStringArray(env.keys.sorted().map { "\($0)=\(env[$0]!)" }) { envPtr in
        posix_spawn(&childPID, executable, &actions, &attributes, argvPtr, envPtr)
      }
    }
    let spawnEnd = DispatchTime.now().uptimeNanoseconds

    Darwin.close(errWrite)
    guard rc == 0 else {
      cleanupListener()
      Darwin.close(errRead)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc))
    }

    let queue =
      ioQueue ?? DispatchQueue(label: "flash.plugin.io.\(spec.label)", qos: .userInitiated)
    let timing = PluginSpawnTiming(
      milliseconds: Double(spawnEnd - spawnStart) / 1_000_000, at: spawnEnd)
    return PluginChildConnection(
      listener: listener,
      pid: childPID,
      stderrReadFD: errRead,
      spawnTiming: timing,
      label: spec.label,
      ioQueue: queue,
      onEvent: onEvent)
  }

  /// Attach to an already-open host end of a `socketpair` (used for fast
  /// in-process unit tests without spawning a child binary).
  static func attach(
    hostFD: Int32,
    label: String,
    ioQueue: DispatchQueue? = nil,
    onEvent: @escaping @Sendable (Event) -> Void
  ) -> PluginChildConnection {
    let queue =
      ioQueue ?? DispatchQueue(label: "flash.plugin.io.\(label)", qos: .userInitiated)
    return PluginChildConnection(
      hostFD: hostFD,
      label: label,
      ioQueue: queue,
      onEvent: onEvent)
  }

  private final class WeakBox: @unchecked Sendable {
    weak var connection: PluginChildConnection?
  }

  private init(
    hostFD: Int32,
    label: String,
    ioQueue: DispatchQueue,
    onEvent: @escaping @Sendable (Event) -> Void
  ) {
    self.pid = nil
    self.startedAt = Date()
    self.spawnTiming = nil
    self.label = label
    self.ioQueue = ioQueue
    self.onEvent = onEvent
    self.processExited = false

    let box = WeakBox()
    let liveTransport = PluginSocketTransport(fd: hostFD, ioQueue: ioQueue) { event in
      box.connection?.handleTransportEvent(event)
    }
    box.connection = self
    self.transport = liveTransport
    exitSemaphore.signal()
    liveTransport.start()
  }

  private init(
    listener: PluginSocketTransport.HandshakeListener,
    pid: pid_t,
    stderrReadFD: Int32,
    spawnTiming: PluginSpawnTiming,
    label: String,
    ioQueue: DispatchQueue,
    onEvent: @escaping @Sendable (Event) -> Void
  ) {
    self.pid = pid
    self.startedAt = Date()
    self.spawnTiming = spawnTiming
    self.label = label
    self.ioQueue = ioQueue
    self.onEvent = onEvent
    self.processExited = false
    self.handshakeSocketPath = listener.path

    setupStderrSource(fd: stderrReadFD)
    setupExitSource(pid: pid)
    setupHandshakeAccept(listener: listener, expectedPID: pid)
  }

  // MARK: - Outbound messaging

  /// Encode `frame` directly to Protocol v1 binary and enqueue it for
  /// scatter-gather `writev` delivery. Frames sent while the child's handshake
  /// `connect()` is still in flight are buffered in FIFO order and flushed on
  /// accept.
  @discardableResult
  func send(
    _ frame: ProtocolV1.Frame,
    coalescingKey: String? = nil
  ) -> Bool {
    do {
      let socketFrame = try PluginWireCodec.encodeFrame(frame)
      stateLock.lock()
      if closed {
        stateLock.unlock()
        return false
      }
      if let live = transport {
        stateLock.unlock()
        live.send(socketFrame, coalescingKey: coalescingKey)
        return true
      }
      if pendingOutbound.count >= PluginProtocol.maxOutboundFrames {
        stateLock.unlock()
        return false
      }
      pendingOutbound.append((frame: socketFrame, coalescingKey: coalescingKey))
      stateLock.unlock()
      return true
    } catch {
      FlashLog.warn(
        "[plugin] failed to encode outbound frame",
        fields: ["label": label, "error": String(describing: error)])
      return false
    }
  }

  /// Send `Frame.cancel` for an in-flight request that timed out or was
  /// cancelled.
  func sendCancel(id: UInt64) {
    _ = send(.cancel(id: id))
  }

  /// Initiate graceful write-half EOF without blocking.
  func shutdownWrite() {
    stateLock.lock()
    let live = transport
    if live == nil {
      pendingShutdownWrite = true
    }
    stateLock.unlock()
    live?.shutdownWrite()
  }

  /// Graceful shutdown with bounded escalation:
  /// `SHUT_WR` -> wait `graceMs` (1 s) for kernel exit -> `SIGTERM` -> wait
  /// `killMs` (0.5 s) -> `SIGKILL` -> reap & close transport.
  /// Must NOT be called on `ioQueue`.
  func shutdownAndWait(
    graceMs: Int = PluginProtocol.shutdownGraceMs,
    killMs: Int = 500
  ) {
    shutdownWrite()
    if let pid {
      if !waitForExit(timeoutMs: graceMs) {
        _ = Darwin.kill(-pid, SIGTERM)
        _ = Darwin.kill(pid, SIGTERM)
        if !waitForExit(timeoutMs: killMs) {
          _ = Darwin.kill(-pid, SIGKILL)
          _ = Darwin.kill(pid, SIGKILL)
          _ = waitForExit(timeoutMs: 250)
        }
      }
      _ = ProcessExit.reap(pid)
    }
    closeTransport()
  }

  /// Non-blocking immediate teardown (e.g. after fatal protocol violation).
  func closeTransport() {
    stateLock.lock()
    if closed {
      stateLock.unlock()
      return
    }
    closed = true
    let stderr = stderrSource
    stderrSource = nil
    let accept = acceptSource
    acceptSource = nil
    let sockPath = handshakeSocketPath
    handshakeSocketPath = nil
    pendingOutbound.removeAll(keepingCapacity: false)
    let live = transport
    transport = nil
    stateLock.unlock()

    accept?.cancel()
    if let sockPath { _ = Darwin.unlink(sockPath) }
    stderr?.cancel()
    connectDeadline.cancel()
    closeDrainDeadline.cancel()
    live?.close()
  }

  /// Sample CPU time (ms) and RSS (bytes) of the child process, or nil for
  /// exited or in-process connections.
  func sampleResourceUsage() -> (cpuTimeMs: Int, memoryBytes: Int)? {
    guard let pid, isRunning else { return nil }
    var info = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.size)
    let read = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
    guard read == size else { return nil }
    let cpuMs = Int((info.pti_total_user + info.pti_total_system) / 1_000_000)
    return (cpuTimeMs: cpuMs, memoryBytes: Int(info.pti_resident_size))
  }

  // MARK: - Handshake accept & LOCAL_PEERPID verification

  private func setupHandshakeAccept(
    listener: PluginSocketTransport.HandshakeListener, expectedPID: pid_t
  ) {
    let source = DispatchSource.makeReadSource(fileDescriptor: listener.serverFD, queue: ioQueue)
    source.setEventHandler { [weak self] in
      self?.drainAcceptOnQueue(serverFD: listener.serverFD, expectedPID: expectedPID)
    }
    source.setCancelHandler {
      Darwin.close(listener.serverFD)
    }
    stateLock.lock()
    acceptSource = source
    stateLock.unlock()
    source.resume()

    connectDeadline.arm(afterMs: PluginProtocol.startupDeadlineMs) { [weak self] in
      guard let self else { return }
      self.stateLock.lock()
      guard self.transport == nil, !self.closed, !self.processExited else {
        self.stateLock.unlock()
        return
      }
      let accept = self.acceptSource
      self.acceptSource = nil
      let sockPath = self.handshakeSocketPath
      self.handshakeSocketPath = nil
      self.stateLock.unlock()
      accept?.cancel()
      if let sockPath { _ = Darwin.unlink(sockPath) }
      self.onEvent(.transportError("child did not connect to handshake socket within deadline"))
    }
  }

  private func drainAcceptOnQueue(serverFD: Int32, expectedPID: pid_t) {
    while true {
      let acceptedFD = Darwin.accept(serverFD, nil, nil)
      if acceptedFD < 0 {
        if errno == EINTR { continue }
        return
      }

      guard let peerPID = PluginSocketTransport.peerPID(of: acceptedFD), peerPID == expectedPID
      else {
        let reported = PluginSocketTransport.peerPID(of: acceptedFD).map(String.init) ?? "unknown"
        FlashLog.warn(
          "[plugin] rejected rogue handshake socket peer pid=\(reported) expected=\(expectedPID)",
          fields: ["label": label, "peer_pid": reported, "expected_pid": "\(expectedPID)"])
        Darwin.close(acceptedFD)
        continue
      }

      do {
        try PluginSocketTransport.configureDescriptor(
          acceptedFD, closeOnExec: true, nonBlocking: true)
        PluginSocketTransport.configureSocketBuffers(acceptedFD)
      } catch {
        Darwin.close(acceptedFD)
        onEvent(.transportError("failed to configure accepted socket: \(error)"))
        return
      }

      let box = WeakBox()
      let liveTransport = PluginSocketTransport(fd: acceptedFD, ioQueue: ioQueue) { event in
        box.connection?.handleTransportEvent(event)
      }
      box.connection = self

      stateLock.lock()
      if closed {
        stateLock.unlock()
        liveTransport.close()
        return
      }
      let accept = acceptSource
      acceptSource = nil
      let sockPath = handshakeSocketPath
      handshakeSocketPath = nil
      transport = liveTransport
      let queued = pendingOutbound
      pendingOutbound.removeAll(keepingCapacity: false)
      let shouldShutdown = pendingShutdownWrite
      stateLock.unlock()

      if let sockPath { _ = Darwin.unlink(sockPath) }
      accept?.cancel()
      connectDeadline.cancel()
      liveTransport.start()
      for item in queued {
        liveTransport.send(item.frame, coalescingKey: item.coalescingKey)
      }
      if shouldShutdown {
        liveTransport.shutdownWrite()
      }
      return
    }
  }

  // MARK: - Private I/O & process exit

  private func waitForExit(timeoutMs: Int) -> Bool {
    stateLock.lock()
    let alreadyExited = processExited
    stateLock.unlock()
    if alreadyExited { return true }
    let result = exitSemaphore.wait(timeout: .now() + .milliseconds(max(1, timeoutMs)))
    if result == .success {
      exitSemaphore.signal()
      return true
    }
    return false
  }

  private func setupStderrSource(fd: Int32) {
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
    source.setEventHandler { [weak self] in
      guard let self else { return }
      var buffer = [UInt8](repeating: 0, count: 4096)
      while true {
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count > 0 {
          let output = self.stderrCollector.append(
            Data(buffer[0..<count]), now: DispatchTime.now().uptimeNanoseconds)
          for line in output.lines { self.onEvent(.stderrLine(line)) }
        } else if count == 0 {
          source.cancel()
          return
        } else {
          if errno == EINTR { continue }
          return
        }
      }
    }
    source.setCancelHandler {
      Darwin.close(fd)
    }
    stateLock.lock()
    stderrSource = source
    stateLock.unlock()
    source.resume()
  }

  private func setupExitSource(pid: pid_t) {
    let source = DispatchSource.makeProcessSource(
      identifier: pid, eventMask: .exit, queue: ioQueue)
    source.setEventHandler { [weak self] in
      guard let self else { return }
      self.handleProcessExited(pid: pid, alreadyReapedStatus: nil)
    }
    stateLock.lock()
    exitSource = source
    stateLock.unlock()
    source.resume()
    ioQueue.async { [weak self] in
      guard let self else { return }
      var status: Int32 = 0
      let rc = flash_pty_wait(pid, &status)
      if rc == pid {
        self.handleProcessExited(pid: pid, alreadyReapedStatus: status)
      } else if rc < 0 && errno == ECHILD {
        self.handleProcessExited(pid: pid, alreadyReapedStatus: nil)
      }
    }
  }

  private func handleProcessExited(pid: pid_t, alreadyReapedStatus: Int32?) {
    stateLock.lock()
    guard !processExited else {
      stateLock.unlock()
      return
    }
    processExited = true
    let source = exitSource
    exitSource = nil
    let neverConnected = (transport == nil)
    let accept = neverConnected ? acceptSource : nil
    let sockPath = neverConnected ? handshakeSocketPath : nil
    if neverConnected {
      acceptSource = nil
      handshakeSocketPath = nil
      socketEOF = true
    }
    stateLock.unlock()

    source?.cancel()
    accept?.cancel()
    if let sockPath { _ = Darwin.unlink(sockPath) }
    if neverConnected { connectDeadline.cancel() }

    let status = alreadyReapedStatus ?? ProcessExit.reap(pid)
    stateLock.lock()
    exitStatus = status
    let readyToReport = socketEOF && !exitReported
    if readyToReport { exitReported = true }
    let alreadyClosed = closed
    stateLock.unlock()
    exitSemaphore.signal()
    if readyToReport {
      closeDrainDeadline.cancel()
      onEvent(.exited(status: status))
    } else if !alreadyClosed {
      closeDrainDeadline.arm(afterMs: 250) { [weak self] in
        guard let self else { return }
        self.stateLock.lock()
        guard !self.exitReported, !self.closed else {
          self.stateLock.unlock()
          return
        }
        self.exitReported = true
        self.stateLock.unlock()
        self.onEvent(.transportError("child exited while socket remained open"))
      }
    }
  }

  private func handleTransportEvent(_ event: PluginSocketTransport.Event) {
    switch event {
    case .frame(let raw):
      stateLock.lock()
      lastInboundMonotonicNs = DispatchTime.now().uptimeNanoseconds
      stateLock.unlock()
      do {
        let decoded = try PluginWireCodec.decodeFrame(raw)
        onEvent(.frame(decoded))
      } catch {
        let replyID: UInt64?
        switch raw.header.kind {
        case .replyOk, .replyUnhandled, .replyError:
          replyID = raw.header.callID >= 1 ? raw.header.callID : nil
        default:
          replyID = nil
        }
        onEvent(.malformedFrame(reason: String(describing: error), callID: replyID))
      }
    case .invalidFrame(let reason):
      onEvent(.transportError("invalid frame framing: \(reason)"))
    case .outboundOverflow:
      onEvent(.transportError("outbound socket buffer overflow"))
    case .inboundOverflow:
      onEvent(.transportError("inbound socket frame budget exceeded"))
    case .ioError(let code):
      onEvent(.transportError("socket io error errno=\(code)"))
    case .eof:
      stateLock.lock()
      socketEOF = true
      let isInProcess = (pid == nil)
      let exited = processExited
      let status = exitStatus
      let alreadyReported = exitReported
      let alreadyClosed = closed
      if (isInProcess || exited) && !alreadyReported {
        exitReported = true
      }
      stateLock.unlock()
      if isInProcess {
        if !alreadyReported { onEvent(.exited(status: 0)) }
      } else if exited {
        closeDrainDeadline.cancel()
        if !alreadyReported { onEvent(.exited(status: status)) }
      } else if !alreadyClosed {
        closeDrainDeadline.arm(afterMs: 250) { [weak self] in
          guard let self else { return }
          self.stateLock.lock()
          guard !self.exitReported, !self.closed else {
            self.stateLock.unlock()
            return
          }
          self.exitReported = true
          self.stateLock.unlock()
          self.onEvent(.transportError("peer closed socket"))
        }
      }
    case .closed:
      break
    }
  }
}

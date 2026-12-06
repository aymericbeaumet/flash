import CFlashTerminal
import Darwin
import FlashTerminal
import Foundation

/// Shared lifecycle for a process-group child owned by Flash: `posix_spawn`
/// via `ProcessGroupSpawn`, non-blocking pipe draining (`DispatchSourceRead`),
/// leader-exit observation (`DispatchSourceProcess`), timeout + SIGTERM/SIGKILL
/// escalation, optional background-child drain grace, batch shutdown, and
/// non-blocking `deinit` reaping.
final class ManagedSubprocess: @unchecked Sendable {
  struct Options {
    var mergeStderr = false
    var timeoutSeconds: TimeInterval? = nil
    var killGraceSeconds: TimeInterval = 0.5
    var killGroupOnNormalExit = true
    var drainGraceSeconds: TimeInterval? = nil
    var readBudgetPerCallback = Int.max
  }

  let pid: pid_t
  private let queue: DispatchQueue
  private let options: Options
  private let onData: (ArraySlice<UInt8>) -> Void
  private let onEOF: () -> Void
  private let onFinish: (Int32, Bool) -> Void
  private var descriptor: Int32
  private var reader: DispatchSourceRead?
  private var exitSource: DispatchSourceProcess?
  private var timeout: DispatchWorkItem?
  private var escalation: DispatchWorkItem?
  private var drain: DispatchWorkItem?
  private var rawExitStatus: Int32?
  private var reachedEOF = false
  private var stoppedByCaller = false
  private var timedOut = false
  private(set) var completed = false

  static func spawnPipe(
    argv: [String], environment: [String: String], workingDirectory: String? = nil,
    mergeStderr: Bool
  ) throws -> (pid: pid_t, readFD: Int32) {
    guard argv.first?.isEmpty == false else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
    }
    var descriptors: [Int32] = [-1, -1]
    guard pipe(&descriptors) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { close(descriptors[1]) }
    let pid: pid_t
    do {
      pid = try ProcessGroupSpawn.spawn(
        argv: argv, environment: environment, workingDirectory: workingDirectory,
        stdout: .descriptor(descriptors[1]),
        stderr: mergeStderr ? .descriptor(descriptors[1]) : .devNull,
        closeInChild: descriptors)
    } catch {
      close(descriptors[0])
      throw error
    }
    _ = fcntl(descriptors[0], F_SETFL, O_NONBLOCK)
    return (pid, descriptors[0])
  }

  init(
    pid: pid_t, readFD: Int32, queue: DispatchQueue, options: Options = Options(),
    onData: @escaping (ArraySlice<UInt8>) -> Void,
    onEOF: @escaping () -> Void = {},
    onFinish: @escaping (_ rawStatus: Int32, _ timedOut: Bool) -> Void
  ) {
    self.pid = pid
    self.descriptor = readFD
    self.queue = queue
    self.options = options
    self.onData = onData
    self.onEOF = onEOF
    self.onFinish = onFinish
  }

  convenience init(
    queue: DispatchQueue, argv: [String], environment: [String: String],
    workingDirectory: String? = nil, options: Options = Options(),
    onData: @escaping (ArraySlice<UInt8>) -> Void,
    onEOF: @escaping () -> Void = {},
    onFinish: @escaping (_ rawStatus: Int32, _ timedOut: Bool) -> Void
  ) throws {
    let spawned = try Self.spawnPipe(
      argv: argv, environment: environment, workingDirectory: workingDirectory,
      mergeStderr: options.mergeStderr)
    self.init(
      pid: spawned.pid, readFD: spawned.readFD, queue: queue, options: options,
      onData: onData, onEOF: onEOF, onFinish: onFinish)
    start()
  }

  /// Arms the read/exit dispatch sources and optional timeout on `queue`.
  func start() {
    let readSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
    readSource.setEventHandler { [weak self] in self?.readAvailable() }
    reader = readSource
    readSource.resume()
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
    source.setEventHandler { [weak self] in self?.leaderExited() }
    exitSource = source
    source.resume()
    if let timeoutSeconds = options.timeoutSeconds {
      let item = DispatchWorkItem { [weak self] in self?.stop(timedOut: true) }
      timeout = item
      queue.asyncAfter(deadline: .now() + max(0, timeoutSeconds), execute: item)
    }
  }

  /// Idempotently signals the process group with SIGTERM and escalates to
  /// SIGKILL after `options.killGraceSeconds`. Must run on `queue`.
  func stop(timedOut: Bool = false) {
    guard !completed, rawExitStatus == nil, !stoppedByCaller, pid > 0 else { return }
    stoppedByCaller = true
    if timedOut { self.timedOut = true }
    let target = pid
    kill(-target, SIGTERM)
    let item = DispatchWorkItem { [weak self] in
      guard let self, !self.completed, self.rawExitStatus == nil, self.pid == target else { return }
      kill(-target, SIGKILL)
    }
    escalation = item
    queue.asyncAfter(deadline: .now() + options.killGraceSeconds, execute: item)
  }

  /// Detaches timers and exit source before batch shutdown (`shutdownGroups`).
  /// When `closeOutput` is true, the read source and fd are also closed now.
  func detachForShutdown(closeOutput: Bool) {
    guard !completed else { return }
    timeout?.cancel()
    timeout = nil
    escalation?.cancel()
    escalation = nil
    drain?.cancel()
    drain = nil
    exitSource?.cancel()
    exitSource = nil
    if closeOutput {
      reader?.cancel()
      reader = nil
      if descriptor >= 0 {
        close(descriptor)
        descriptor = -1
      }
    }
  }

  /// Completes a detached process after `shutdownGroups` finishes.
  func finishAfterShutdown(exited: Bool, drainAndNotify: Bool) {
    guard !completed else { return }
    if rawExitStatus == nil {
      if exited {
        rawExitStatus = Self.reapRaw(pid) ?? 0
      } else if drainAndNotify {
        rawExitStatus = 0
      } else {
        reapRawIfExited()
      }
    }
    if drainAndNotify {
      readAvailable()
      guard !completed else { return }
      completed = true
      closeSources()
      onFinish(rawExitStatus ?? 0, timedOut)
    } else {
      completed = rawExitStatus != nil
      reachedEOF = true
    }
  }

  /// Batch shutdown shared across jobs and monitor runs: sends SIGTERM to each
  /// group, waits up to `graceSeconds`, sends SIGKILL, and waits up to
  /// `deadlineSeconds`. Returns the set of PIDs reported exited.
  static func shutdownGroups(
    _ groups: [pid_t], graceSeconds: TimeInterval, deadlineSeconds: TimeInterval,
    onlyKillActiveMembers: Bool
  ) -> Set<pid_t> {
    guard !groups.isEmpty else { return [] }
    for group in groups { kill(-group, SIGTERM) }
    let started = DispatchTime.now()
    let deadline = started + max(0, deadlineSeconds)
    let killAt = min(deadline, started + max(0, graceSeconds))
    var exited: Set<pid_t> = []
    _ = ProcessExit.waitForGroups(groups, until: killAt, exited: &exited)
    for group in groups {
      if !onlyKillActiveMembers || !ProcessExit.members(ofGroup: group).isEmpty {
        kill(-group, SIGKILL)
      }
    }
    _ = ProcessExit.waitForGroups(groups, until: deadline, exited: &exited)
    return exited
  }

  private func leaderExited() {
    exitSource?.cancel()
    exitSource = nil
    // Signal the group while the zombie leader still owns the pgid.
    if options.killGroupOnNormalExit || stoppedByCaller {
      kill(-pid, SIGKILL)
    }
    rawExitStatus = Self.reapRaw(pid) ?? 0
    readAvailable()
    if reachedEOF {
      finishIfReady()
    } else if let drainGrace = options.drainGraceSeconds, !completed {
      // A background child holds the pipe open; let it go after `drainGrace`.
      let item = DispatchWorkItem { [weak self] in
        guard let self, !self.completed, let status = self.rawExitStatus else { return }
        self.completed = true
        self.closeSources()
        self.onFinish(status, self.timedOut)
      }
      drain = item
      queue.asyncAfter(deadline: .now() + drainGrace, execute: item)
    }
  }

  private func readAvailable() {
    guard descriptor >= 0, !reachedEOF else { return }
    var buffer = [UInt8](repeating: 0, count: 16_384)
    var consumed = 0
    while consumed < options.readBudgetPerCallback {
      let count = read(descriptor, &buffer, buffer.count)
      if count > 0 {
        consumed += count
        onData(buffer[..<count])
      } else if count == 0 {
        reachedEOF = true
        reader?.cancel()
        reader = nil
        close(descriptor)
        descriptor = -1
        onEOF()
        finishIfReady()
        return
      } else if errno == EINTR {
        continue
      } else {
        return
      }
    }
  }

  private func finishIfReady() {
    guard !completed, reachedEOF, let status = rawExitStatus else { return }
    completed = true
    closeSources()
    onFinish(status, timedOut)
  }

  private static func reapRaw(_ pid: pid_t) -> Int32? {
    var raw: Int32 = 0
    var result: pid_t
    repeat { result = waitpid(pid, &raw, 0) } while result < 0 && errno == EINTR
    return result == pid ? raw : nil
  }

  private func reapRawIfExited() {
    guard rawExitStatus == nil else { return }
    var status: Int32 = 0
    let result = waitpid(pid, &status, WNOHANG)
    if result == pid {
      rawExitStatus = status
    } else if result == -1, errno == ECHILD {
      rawExitStatus = 0
    }
  }

  private func closeSources() {
    timeout?.cancel()
    timeout = nil
    escalation?.cancel()
    escalation = nil
    drain?.cancel()
    drain = nil
    reader?.cancel()
    reader = nil
    exitSource?.cancel()
    exitSource = nil
    if descriptor >= 0 {
      close(descriptor)
      descriptor = -1
    }
  }

  deinit {
    closeSources()
    if !completed, pid > 0 {
      kill(-pid, SIGKILL)
      // Reaped when the kernel reports the exit, off whichever thread
      // dropped the last reference; nothing waits in `deinit`.
      ProcessExit.reapWhenExited(pid)
    }
  }
}

/// An owned stdout job. Output is drained as it arrives, and a process group
/// keeps shell pipelines within the controller's reload/quit lifetime.
final class StatusFormatCommandJob {
  private let onLine: (String) -> Void
  private let onCompletion: (Int32, String) -> Void
  private var subprocess: ManagedSubprocess!
  private var pending = Data()
  private var output = Data()
  var processIdentifier: pid_t { subprocess.pid }

  init(
    queue: DispatchQueue, argv: [String], environment: [String: String],
    workingDirectory: String? = nil, timeoutSeconds: TimeInterval? = nil,
    onLine: @escaping (String) -> Void,
    onCompletion: @escaping (Int32, String) -> Void
  ) throws {
    self.onLine = onLine
    self.onCompletion = onCompletion
    var options = ManagedSubprocess.Options()
    options.mergeStderr = false
    options.timeoutSeconds = timeoutSeconds.flatMap { $0 > 0 ? $0 : nil }
    options.killGraceSeconds = 0.5
    options.killGroupOnNormalExit = true
    options.readBudgetPerCallback = 262_144
    let spawned = try ManagedSubprocess.spawnPipe(
      argv: argv, environment: environment, workingDirectory: workingDirectory,
      mergeStderr: false)
    var latestLine: String?
    self.subprocess = ManagedSubprocess(
      pid: spawned.pid, readFD: spawned.readFD, queue: queue, options: options,
      onData: { [weak self] slice in
        guard let self else { return }
        self.pending.append(contentsOf: slice)
        self.output.append(contentsOf: slice)
        if self.output.count > 1_048_576 { self.output.removeFirst(self.output.count - 1_048_576) }
        while let newline = self.pending.firstIndex(of: 10) {
          latestLine = String(decoding: self.pending[..<newline], as: UTF8.self)
          self.pending.removeSubrange(...newline)
        }
        if self.pending.count > 1_048_576 {
          self.pending.removeFirst(self.pending.count - 1_048_576)
        }
        if let line = latestLine {
          latestLine = nil
          self.onLine(line)
        }
      },
      onEOF: { [weak self] in
        guard let self else { return }
        if !self.pending.isEmpty {
          let line = String(decoding: self.pending, as: UTF8.self)
          self.pending.removeAll()
          self.onLine(line)
        }
      },
      onFinish: { [weak self] rawStatus, _ in
        guard let self else { return }
        let exitCode: Int32 =
          rawStatus & 0x7f == 0 ? (rawStatus >> 8) & 0xff : 128 + (rawStatus & 0x7f)
        self.onCompletion(exitCode, String(decoding: self.output, as: UTF8.self))
      })
    self.subprocess.start()
  }

  func cancel() {
    subprocess.stop(timedOut: false)
  }

  /// Called on the jobs' owner queue. One deadline covers the whole batch, so
  /// quitting cannot multiply a per-process grace period by the source count.
  /// Every wait ends on the kernel's exit events: the grace period ends as
  /// soon as every group has left on SIGTERM, and the deadline only bounds a
  /// group that will not.
  @discardableResult
  static func shutdown(
    _ jobs: [StatusFormatCommandJob], graceSeconds: TimeInterval = 0.1,
    deadlineSeconds: TimeInterval = 1
  ) -> [pid_t] {
    let active = jobs.filter { !$0.subprocess.completed && $0.processIdentifier > 0 }
    guard !active.isEmpty else { return [] }
    for job in active { job.subprocess.detachForShutdown(closeOutput: true) }
    let exited = ManagedSubprocess.shutdownGroups(
      active.map(\.processIdentifier), graceSeconds: graceSeconds,
      deadlineSeconds: deadlineSeconds, onlyKillActiveMembers: false)
    for job in active {
      job.subprocess.finishAfterShutdown(
        exited: exited.contains(job.processIdentifier), drainAndNotify: false)
    }
    return active.filter {
      !$0.subprocess.completed || kill(-$0.processIdentifier, 0) == 0
    }.map(\.processIdentifier)
  }
}

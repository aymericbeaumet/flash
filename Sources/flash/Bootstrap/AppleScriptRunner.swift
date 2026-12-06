import Carbon
import CoreServices
import Foundation

/// What `osascript -e <source>` would have printed: the human-readable result
/// plus a newline on stdout (nothing when the script returns no value), or
/// exit status 1 with osascript's `<start>:<end>: <phase> error: <message>
/// (<number>)` line on stderr. A missed deadline is status 124, output past
/// the limit 125, and a failure of the scripting machinery itself -1.
struct AppleScriptOutput: Equatable {
  static let timeoutStatus: Int32 = 124
  static let outputLimitStatus: Int32 = 125

  var status: Int32
  var stdout: String
  var stderr: String

  var ok: Bool { status == 0 }

  /// Nil on success, else a short reason for a log line: the status and the
  /// first line of the error.
  var failure: String? {
    guard !ok else { return nil }
    let firstLine = stderr.split(separator: "\n").first.map(String.init) ?? ""
    return "applescript status=\(status) \(firstLine.prefix(180))"
  }

  /// Stdout without osascript's trailing newline; nil when the script failed.
  var resultText: String? {
    ok ? stdout.trimmingCharacters(in: .newlines) : nil
  }
}

/// Runs AppleScript in the resident through the Open Scripting Architecture,
/// as `osascript` does: compile with the AppleScript component, execute, and
/// print the result with `OSADisplay` in human-readable mode, so callers read
/// exactly what `osascript -e` printed — without its fork/exec, which can stall
/// for seconds while macOS's exec policy daemon is busy. Plugin requests use
/// fixed host templates through `PluginHostAppleScript`; plugin processes load
/// no OSA runtime. The OSA calls provide deadline hooks and human-readable
/// output; OSAKit's display value renders source form (quoted strings, braced lists).
/// `tell application` launches a target that is not running; macOS attributes
/// the Automation request to Flash.
///
/// `run` blocks its caller, so it belongs on a background queue, never main
/// or the keyboard path. One persistent dedicated 8 MiB OSA worker thread owns
/// one persistent `OSAComponentInstance` and a bounded LRU cache of compiled
/// `OSAID`s keyed by source string, eliminating per-call thread creation,
/// component open/close, and `.sdef` terminology reloads.
///
/// The caller's timeout is a deadline the script observes: each Apple Event's
/// reply timeout is capped by the time left, an event sent after the deadline
/// fails at once with `errAETimeout`, and the component's active procedure
/// cancels a running script (`userCanceledErr`) once the deadline passes. A
/// late script therefore unwinds on the persistent worker shortly after its
/// caller saw the timeout, keeping the worker and its compiled cache warm. If
/// a wait outside those hooks (such as an Automation consent prompt left open)
/// hangs past `defaultHardGraceSeconds`, the runtime detaches the wedged
/// worker (bounded by `maxScriptThreads` live detached workers) and spins up a
/// clean replacement so subsequent scripts never stall or see corrupted state.
enum AppleScriptRunner {
  /// Maximum concurrent detached/wedged OSA worker threads permitted before
  /// new callers wait for a slot instead of spawning additional 8 MiB stacks.
  static let maxScriptThreads = 8
  static let stdoutLimit = 4 * 1024 * 1024
  static let stderrLimit = 256 * 1024
  /// Maximum number of compiled `OSAID`s retained in the worker's LRU cache.
  static let compiledScriptCacheCapacity = 64
  /// Grace window after timeout/abandonment for `activeProc`/`sendProc` to
  /// abort a runaway script before detaching and replacing the worker.
  static let defaultHardGraceSeconds: TimeInterval = 0.5
  /// osascript runs its scripts on a main thread's 8 MiB stack.
  fileprivate static let scriptStackBytes = 8 * 1024 * 1024

  static let shared = OSAScriptRuntime()

  /// Run `source` within `timeout` seconds and wait for its output.
  static func run(_ source: String, timeout: TimeInterval) -> AppleScriptOutput {
    dispatchPrecondition(condition: .notOnQueue(.main))
    return shared.run(source, timeout: timeout)
  }

  /// Shut down the shared persistent worker cleanly, disposing cached scripts
  /// and closing its OSA component.
  static func shutdown(timeout: TimeInterval = 5) {
    shared.shutdown(timeout: timeout)
  }

  /// The reply timeout, in ticks (1/60 s), for an Apple Event sent with
  /// `remaining` seconds left: AppleScript's own timeout (`requested`;
  /// negative means its default or none) capped by the deadline.
  static func clampTicks(_ requested: Int32, remaining: TimeInterval) -> Int {
    let cap = Int(min(max(remaining, 0) * 60, Double(Int32.max)).rounded(.down)) + 1
    return requested < 0 ? cap : min(cap, Int(requested))
  }

  fileprivate static func timedOut(_ timeout: TimeInterval) -> AppleScriptOutput {
    AppleScriptOutput(
      status: AppleScriptOutput.timeoutStatus, stdout: "",
      stderr: "applescript timed out timeout_ms=\(Int((timeout * 1000).rounded()))")
  }

  fileprivate static func internalFailure(_ diagnostic: String) -> AppleScriptOutput {
    AppleScriptOutput(status: -1, stdout: "", stderr: diagnostic)
  }

  /// Compile, execute and display `source` on the persistent OSA worker,
  /// observing `control`'s deadline and returning the script's own OSA output
  /// (including `userCanceledErr` when cancelled mid-run). Internal: tests
  /// drive the deadline hooks directly.
  static func execute(_ source: String, control: ScriptControl) -> AppleScriptOutput {
    shared.execute(source, control: control)
  }

  fileprivate static func compile(_ source: String, in instance: OSAComponentInstance) -> (
    status: OSAError, script: OSAID
  ) {
    var sourceDesc = AEDesc()
    let created = source.utf8CString.withUnsafeBufferPointer { bytes in
      AECreateDesc(DescType(typeUTF8Text), bytes.baseAddress, bytes.count - 1, &sourceDesc)
    }
    guard created == noErr else {
      return (OSAError(created), OSAID(kOSANullScript))
    }
    defer { AEDisposeDesc(&sourceDesc) }

    var script = OSAID(kOSANullScript)
    let status = OSACompile(instance, &sourceDesc, Int32(kOSAModeNull), &script)
    return (status, script)
  }

  fileprivate static func runCompiled(_ script: OSAID, in instance: OSAComponentInstance)
    -> AppleScriptOutput
  {
    var result = OSAID(kOSANullScript)
    let status = OSAExecute(
      instance, script, OSAID(kOSANullScript), Int32(kOSAModeNull), &result)
    defer { dispose(result, in: instance) }
    switch status {
    case noErr where result == OSAID(kOSANullScript):
      return AppleScriptOutput(status: 0, stdout: "", stderr: "")
    case noErr: return display(result, in: instance)
    case OSAError(errOSAScriptError): return errorOutput(instance, phase: "execution")
    default: return internalFailure("applescript execute failed status=\(status)")
    }
  }

  /// The result as osascript prints it: human-readable, then a newline.
  private static func display(_ result: OSAID, in instance: OSAComponentInstance)
    -> AppleScriptOutput
  {
    var text = AEDesc()
    defer { AEDisposeDesc(&text) }
    let status = OSADisplay(
      instance, result, DescType(typeUTF8Text), Int32(kOSAModeDisplayForHumans), &text)
    guard status == noErr else {
      return internalFailure("applescript display failed status=\(status)")
    }
    switch Self.text(of: &text, limit: stdoutLimit) {
    case .text(let value): return AppleScriptOutput(status: 0, stdout: value + "\n", stderr: "")
    case .unreadable: return internalFailure("applescript could not read the result text")
    case .tooLarge:
      return AppleScriptOutput(
        status: AppleScriptOutput.outputLimitStatus, stdout: "",
        stderr: "applescript stdout exceeded limit_bytes=\(stdoutLimit)")
    }
  }

  /// osascript's error line: `<start>:<end>: <phase> error: <message>
  /// (<number>)`, without the range when the error has none (`0:0`).
  fileprivate static func errorOutput(_ instance: OSAComponentInstance, phase: String)
    -> AppleScriptOutput
  {
    let number =
      scriptError(instance, selector: OSType(kOSAErrorNumber), type: DescType(typeSInt32)) {
        (desc: inout AEDesc) -> Int32? in
        var value: Int32 = 0
        return AEGetDescData(&desc, &value, MemoryLayout<Int32>.size) == noErr ? value : nil
      } ?? 0
    let message =
      scriptError(instance, selector: OSType(kOSAErrorMessage), type: DescType(typeUTF8Text)) {
        (desc: inout AEDesc) -> String? in
        guard case .text(let value) = text(of: &desc, limit: stderrLimit) else { return nil }
        return value
      } ?? ""
    let range = scriptError(
      instance, selector: OSType(kOSAErrorRange), type: DescType(typeOSAErrorRange)
    ) { (desc: inout AEDesc) -> (start: Int32, end: Int32)? in
      guard let start = int32Field(of: &desc, key: AEKeyword(keyOSASourceStart)),
        let end = int32Field(of: &desc, key: AEKeyword(keyOSASourceEnd))
      else { return nil }
      return (start, end)
    }
    let prefix = range.map { $0.start == 0 && $0.end == 0 ? "" : "\($0.start):\($0.end): " } ?? ""
    return AppleScriptOutput(
      status: 1, stdout: "", stderr: "\(prefix)\(phase) error: \(message) (\(number))\n")
  }

  private static func scriptError<T>(
    _ instance: OSAComponentInstance, selector: OSType, type: DescType,
    read: (inout AEDesc) -> T?
  ) -> T? {
    var desc = AEDesc()
    defer { AEDisposeDesc(&desc) }
    guard OSAScriptError(instance, selector, type, &desc) == noErr else { return nil }
    return read(&desc)
  }

  private static func int32Field(of record: inout AEDesc, key: AEKeyword) -> Int32? {
    var actualType = DescType(0)
    var value: Int32 = 0
    var actualSize = 0
    let status = AEGetParamPtr(
      &record, key, DescType(typeSInt32), &actualType, &value, MemoryLayout<Int32>.size,
      &actualSize)
    return status == noErr ? value : nil
  }

  private enum DescText {
    case text(String)
    case unreadable
    case tooLarge
  }

  /// The descriptor's bytes as UTF-8 text, coercing other types.
  private static func text(of desc: inout AEDesc, limit: Int) -> DescText {
    guard desc.descriptorType == DescType(typeUTF8Text) else {
      var coerced = AEDesc()
      defer { AEDisposeDesc(&coerced) }
      guard AECoerceDesc(&desc, DescType(typeUTF8Text), &coerced) == noErr else {
        return .unreadable
      }
      return text(of: &coerced, limit: limit)
    }
    let size = AEGetDescDataSize(&desc)
    guard size <= limit else { return .tooLarge }
    guard size > 0 else { return .text("") }
    var bytes = [UInt8](repeating: 0, count: size)
    guard AEGetDescData(&desc, &bytes, size) == noErr else { return .unreadable }
    return .text(String(decoding: bytes, as: UTF8.self))
  }

  fileprivate static func dispose(_ id: OSAID, in instance: OSAComponentInstance) {
    if id != OSAID(kOSANullScript) { _ = OSADispose(instance, id) }
  }
}

/// Bounded LRU cache of compiled `OSAID`s, owned exclusively by one OSA worker
/// thread (no cross-thread sharing).
private struct CompiledScriptCache {
  let capacity: Int
  private var scripts: [String: OSAID] = [:]
  /// Least-recently-used at index 0, most-recently-used at the end.
  private var order: [String] = []

  init(capacity: Int) {
    self.capacity = max(0, capacity)
  }

  mutating func lookup(_ source: String) -> OSAID? {
    guard let id = scripts[source] else { return nil }
    if order.last != source, let idx = order.firstIndex(of: source) {
      order.remove(at: idx)
      order.append(source)
    }
    return id
  }

  /// Insert `id` for `source`, returning any evicted `OSAID` the caller must
  /// dispose. When `capacity == 0`, returns nil without storing (caller owns
  /// disposal of `id`).
  mutating func insert(_ id: OSAID, for source: String) -> OSAID? {
    guard capacity > 0 else { return nil }
    if let existing = scripts[source] {
      scripts[source] = id
      if order.last != source, let idx = order.firstIndex(of: source) {
        order.remove(at: idx)
        order.append(source)
      }
      return existing
    }
    scripts[source] = id
    order.append(source)
    if order.count > capacity {
      let oldest = order.removeFirst()
      return scripts.removeValue(forKey: oldest)
    }
    return nil
  }

  mutating func removeAll() -> [OSAID] {
    let all = Array(scripts.values)
    scripts.removeAll(keepingCapacity: false)
    order.removeAll(keepingCapacity: false)
    return all
  }
}

/// Persistent single-worker OSA runtime with compiled-script LRU caching and
/// hard-grace hang recovery. Instantiated once as `AppleScriptRunner.shared`,
/// and directly in unit tests with custom bounds/hooks.
final class OSAScriptRuntime: @unchecked Sendable {
  struct Stats: Equatable {
    var workerSpawns: Int
    var compileCount: Int
    var cacheHitCount: Int
    var cacheEvictionCount: Int
    var detachCount: Int
    var liveDetachedWorkers: Int
    var hasActiveWorker: Bool
    var activeWorkerID: UInt64?
  }

  private final class WorkerHandle {
    let id: UInt64
    var runningJob: Job?
    var detached = false
    var countedAsDetached = false
    var exited = false

    init(id: UInt64) {
      self.id = id
    }
  }

  private final class Job {
    let source: String
    let control: ScriptControl
    var abandonedAt: DispatchTime?
    var completedOutput: AppleScriptOutput?
    var completedAt: DispatchTime?
    var finished = false

    init(source: String, control: ScriptControl) {
      self.source = source
      self.control = control
    }
  }

  private let condition = NSCondition()
  private let cacheCapacity: Int
  private let hardGrace: TimeInterval
  private let maxDetachedWorkers: Int
  private let testExecuteHook: (@Sendable (String, ScriptControl, UInt64) -> AppleScriptOutput)?

  private var activeWorker: WorkerHandle?
  private var pendingJobs: [Job] = []
  private var detachedWorkerCount = 0
  private var shutdownRequested = false
  private var nextWorkerID: UInt64 = 0

  private var workerSpawns = 0
  private var compileCount = 0
  private var cacheHitCount = 0
  private var cacheEvictionCount = 0
  private var detachCount = 0

  init(
    cacheCapacity: Int = AppleScriptRunner.compiledScriptCacheCapacity,
    hardGrace: TimeInterval = AppleScriptRunner.defaultHardGraceSeconds,
    maxDetachedWorkers: Int = AppleScriptRunner.maxScriptThreads,
    testExecuteHook: (@Sendable (String, ScriptControl, UInt64) -> AppleScriptOutput)? = nil
  ) {
    self.cacheCapacity = max(0, cacheCapacity)
    self.hardGrace = max(0, hardGrace)
    self.maxDetachedWorkers = max(1, maxDetachedWorkers)
    self.testExecuteHook = testExecuteHook
  }

  var stats: Stats {
    condition.lock()
    defer { condition.unlock() }
    return Stats(
      workerSpawns: workerSpawns,
      compileCount: compileCount,
      cacheHitCount: cacheHitCount,
      cacheEvictionCount: cacheEvictionCount,
      detachCount: detachCount,
      liveDetachedWorkers: detachedWorkerCount,
      hasActiveWorker: activeWorker != nil,
      activeWorkerID: activeWorker?.id)
  }

  func run(_ source: String, timeout: TimeInterval) -> AppleScriptOutput {
    let control = ScriptControl(timeout: timeout)
    guard control.remaining() != nil else {
      return AppleScriptRunner.timedOut(timeout)
    }
    let job = Job(source: source, control: control)
    condition.lock()
    guard !shutdownRequested else {
      condition.unlock()
      return AppleScriptRunner.internalFailure("applescript runtime is shut down")
    }
    maybeDetachHungWorkerLocked(now: .now())
    ensureActiveWorkerLocked()
    pendingJobs.append(job)
    condition.broadcast()

    while !job.finished {
      let now = DispatchTime.now()
      if now.uptimeNanoseconds >= control.deadline.uptimeNanoseconds {
        break
      }
      maybeDetachHungWorkerLocked(now: now)
      if activeWorker == nil && !shutdownRequested && detachedWorkerCount < maxDetachedWorkers {
        ensureActiveWorkerLocked()
      }
      let wakeAt =
        nextGraceDeadlineLocked().map {
          $0.uptimeNanoseconds < control.deadline.uptimeNanoseconds ? $0 : control.deadline
        } ?? control.deadline
      waitLocked(until: wakeAt, now: now)
    }

    if job.finished,
      let output = job.completedOutput,
      let completedAt = job.completedAt,
      completedAt.uptimeNanoseconds < control.deadline.uptimeNanoseconds
    {
      condition.unlock()
      return output
    }

    // Deadline passed (or completed at/after deadline): abandon so OSA cancels
    // promptly, drop from queue if never started, or start the hard-grace clock.
    control.abandon()
    if let queuedIndex = pendingJobs.firstIndex(where: { $0 === job }) {
      pendingJobs.remove(at: queuedIndex)
      job.finished = true
    } else if activeWorker?.runningJob === job, job.abandonedAt == nil {
      job.abandonedAt = .now()
      condition.broadcast()
    }
    condition.unlock()
    return AppleScriptRunner.timedOut(timeout)
  }

  /// Wait for the script's actual OSA outcome (used by `AppleScriptRunner.execute`
  /// tests that inspect cancellation errors).
  func execute(_ source: String, control: ScriptControl) -> AppleScriptOutput {
    guard control.remaining() != nil else {
      return AppleScriptRunner.timedOut(control.timeout)
    }
    let job = Job(source: source, control: control)
    condition.lock()
    guard !shutdownRequested else {
      condition.unlock()
      return AppleScriptRunner.internalFailure("applescript runtime is shut down")
    }
    maybeDetachHungWorkerLocked(now: .now())
    ensureActiveWorkerLocked()
    pendingJobs.append(job)
    condition.broadcast()

    while !job.finished {
      let now = DispatchTime.now()
      maybeDetachHungWorkerLocked(now: now)
      if activeWorker == nil && !shutdownRequested && detachedWorkerCount < maxDetachedWorkers {
        ensureActiveWorkerLocked()
      }
      if let grace = nextGraceDeadlineLocked() {
        waitLocked(until: grace, now: now)
      } else {
        condition.wait()
      }
    }
    let output = job.completedOutput ?? AppleScriptRunner.timedOut(control.timeout)
    condition.unlock()
    return output
  }

  func shutdown(timeout: TimeInterval = 5) {
    let deadline = DispatchTime.now() + max(0, timeout)
    condition.lock()
    shutdownRequested = true
    let active = activeWorker
    active?.detached = true
    activeWorker = nil
    let dropped = pendingJobs
    pendingJobs.removeAll()
    for job in dropped {
      job.control.abandon()
      job.completedOutput = AppleScriptRunner.timedOut(job.control.timeout)
      job.completedAt = .now()
      job.finished = true
    }
    active?.runningJob?.control.abandon()
    condition.broadcast()
    if let active {
      while !active.exited {
        let now = DispatchTime.now()
        guard now.uptimeNanoseconds < deadline.uptimeNanoseconds else { break }
        waitLocked(until: deadline, now: now)
      }
    }
    condition.unlock()
  }

  // MARK: Internal coordination (caller holds `condition`)

  private func waitLocked(until target: DispatchTime, now: DispatchTime) {
    guard target.uptimeNanoseconds > now.uptimeNanoseconds else { return }
    let waitSeconds = Double(target.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
    condition.wait(until: Date(timeIntervalSinceNow: waitSeconds))
  }

  private func nextGraceDeadlineLocked() -> DispatchTime? {
    guard !shutdownRequested,
      detachedWorkerCount < maxDetachedWorkers,
      let worker = activeWorker,
      let running = worker.runningJob,
      let abandonedAt = running.abandonedAt
    else { return nil }
    let graceNs = UInt64(hardGrace * 1_000_000_000)
    return DispatchTime(uptimeNanoseconds: abandonedAt.uptimeNanoseconds &+ graceNs)
  }

  private func maybeDetachHungWorkerLocked(now: DispatchTime) {
    guard let graceDeadline = nextGraceDeadlineLocked(),
      now.uptimeNanoseconds >= graceDeadline.uptimeNanoseconds,
      let worker = activeWorker
    else { return }
    worker.detached = true
    worker.countedAsDetached = true
    activeWorker = nil
    detachedWorkerCount += 1
    detachCount += 1
    ensureActiveWorkerLocked()
    condition.broadcast()
  }

  private func ensureActiveWorkerLocked() {
    guard !shutdownRequested, activeWorker == nil, detachedWorkerCount < maxDetachedWorkers else {
      return
    }
    nextWorkerID &+= 1
    let handle = WorkerHandle(id: nextWorkerID)
    activeWorker = handle
    workerSpawns += 1
    let thread = Thread { [weak self] in
      self?.workerLoop(handle: handle)
    }
    thread.name = "flash-osascript-\(handle.id)"
    thread.stackSize = AppleScriptRunner.scriptStackBytes
    thread.qualityOfService = .userInitiated
    thread.start()
  }

  // MARK: Persistent OSA worker loop (dedicated 8 MiB thread)

  private func workerLoop(handle: WorkerHandle) {
    var instance: OSAComponentInstance?
    var defaultActiveProc: OSAActiveUPP?
    var defaultActiveRefCon: UnsafeMutableRawPointer?
    var defaultSendProc: OSASendUPP?
    var defaultSendRefCon: UnsafeMutableRawPointer?
    var resetDelimitersScript = OSAID(kOSANullScript)
    var cache = CompiledScriptCache(capacity: cacheCapacity)

    func ensureComponent() -> OSAComponentInstance? {
      if let instance { return instance }
      guard let api = ComponentAPI.shared,
        let opened = api.openDefault(OSType(kOSAComponentType), OSType(typeAppleScript))
      else { return nil }
      _ = OSAGetActiveProc(opened, &defaultActiveProc, &defaultActiveRefCon)
      _ = OSAGetSendProc(opened, &defaultSendProc, &defaultSendRefCon)
      let reset = AppleScriptRunner.compile(
        "set AppleScript's text item delimiters to \"\"", in: opened)
      if reset.status == noErr { resetDelimitersScript = reset.script }
      instance = opened
      return opened
    }

    defer {
      autoreleasepool {
        if let opened = instance {
          for id in cache.removeAll() { AppleScriptRunner.dispose(id, in: opened) }
          AppleScriptRunner.dispose(resetDelimitersScript, in: opened)
          _ = ComponentAPI.shared?.close(opened)
          instance = nil
        }
      }
      condition.lock()
      handle.runningJob = nil
      if handle.countedAsDetached {
        detachedWorkerCount = max(0, detachedWorkerCount - 1)
      } else if activeWorker === handle {
        activeWorker = nil
      }
      handle.exited = true
      if !pendingJobs.isEmpty {
        ensureActiveWorkerLocked()
      }
      condition.broadcast()
      condition.unlock()
    }

    while true {
      condition.lock()
      while !handle.detached && !shutdownRequested && pendingJobs.isEmpty {
        condition.wait()
      }
      if handle.detached || shutdownRequested || activeWorker !== handle {
        condition.unlock()
        return
      }
      let job = pendingJobs.removeFirst()
      handle.runningJob = job
      condition.unlock()

      let output: AppleScriptOutput
      if job.control.remaining() == nil {
        output = AppleScriptRunner.timedOut(job.control.timeout)
      } else if let hook = testExecuteHook {
        output = autoreleasepool { hook(job.source, job.control, handle.id) }
      } else {
        output = autoreleasepool {
          executeOnComponent(
            source: job.source,
            control: job.control,
            ensureComponent: ensureComponent,
            defaultActiveProc: { defaultActiveProc },
            defaultActiveRefCon: { defaultActiveRefCon },
            defaultSendProc: { defaultSendProc },
            defaultSendRefCon: { defaultSendRefCon },
            resetDelimitersScript: { resetDelimitersScript },
            cache: &cache)
        }
      }
      let completedAt = DispatchTime.now()

      condition.lock()
      job.completedOutput = output
      job.completedAt = completedAt
      job.finished = true
      handle.runningJob = nil
      let shouldExit = handle.detached || shutdownRequested || activeWorker !== handle
      condition.broadcast()
      condition.unlock()

      if shouldExit { return }
    }
  }

  private func executeOnComponent(
    source: String,
    control: ScriptControl,
    ensureComponent: () -> OSAComponentInstance?,
    defaultActiveProc: () -> OSAActiveUPP?,
    defaultActiveRefCon: () -> UnsafeMutableRawPointer?,
    defaultSendProc: () -> OSASendUPP?,
    defaultSendRefCon: () -> UnsafeMutableRawPointer?,
    resetDelimitersScript: () -> OSAID,
    cache: inout CompiledScriptCache
  ) -> AppleScriptOutput {
    guard let opened = ensureComponent() else {
      return AppleScriptRunner.internalFailure(
        ComponentAPI.shared == nil
          ? "applescript could not load the component manager"
          : "applescript could not open the AppleScript component")
    }
    // `control` stays retained by `job` on this thread until after defer
    // restores the component's default procedures.
    let refcon = Unmanaged.passUnretained(control).toOpaque()
    _ = OSASetActiveProc(opened, activeProc, refcon)
    _ = OSASetSendProc(opened, sendProc, refcon)
    defer {
      _ = OSASetActiveProc(opened, defaultActiveProc(), defaultActiveRefCon())
      _ = OSASetSendProc(opened, defaultSendProc(), defaultSendRefCon())
      let resetID = resetDelimitersScript()
      if resetID != OSAID(kOSANullScript) {
        var ignored = OSAID(kOSANullScript)
        _ = OSAExecute(opened, resetID, OSAID(kOSANullScript), Int32(kOSAModeNull), &ignored)
        AppleScriptRunner.dispose(ignored, in: opened)
      }
    }

    let scriptID: OSAID
    var ownsUncachedScript = false
    if let cached = cache.lookup(source) {
      condition.lock()
      cacheHitCount += 1
      condition.unlock()
      scriptID = cached
    } else {
      condition.lock()
      compileCount += 1
      condition.unlock()
      let compiled = AppleScriptRunner.compile(source, in: opened)
      switch compiled.status {
      case noErr:
        scriptID = compiled.script
        if cache.capacity > 0 {
          if let evicted = cache.insert(compiled.script, for: source) {
            AppleScriptRunner.dispose(evicted, in: opened)
            condition.lock()
            cacheEvictionCount += 1
            condition.unlock()
          }
        } else {
          ownsUncachedScript = true
        }
      case OSAError(errOSAScriptError):
        return AppleScriptRunner.errorOutput(opened, phase: "syntax")
      default:
        return AppleScriptRunner.internalFailure(
          "applescript compile failed status=\(compiled.status)")
      }
    }
    defer {
      if ownsUncachedScript {
        AppleScriptRunner.dispose(scriptID, in: opened)
      }
    }

    // Run on a lightweight `OSACopyID` copy of the cached script so script-level
    // `property` mutations cannot leak across invocations while still skipping
    // parsing and `.sdef` terminology loading.
    if !ownsUncachedScript {
      var runnable = OSAID(kOSANullScript)
      if OSACopyID(opened, scriptID, &runnable) == noErr, runnable != OSAID(kOSANullScript) {
        defer { AppleScriptRunner.dispose(runnable, in: opened) }
        return AppleScriptRunner.runCompiled(runnable, in: opened)
      }
    }
    return AppleScriptRunner.runCompiled(scriptID, in: opened)
  }
}

/// One complete OSA lifetime, including teardown, before another may begin.
final class ScriptExecutionGate {
  private let permit = DispatchSemaphore(value: 1)

  func perform<T>(control: ScriptControl, _ body: () -> T) -> T? {
    guard permit.wait(timeout: control.deadline) == .success else { return nil }
    defer { permit.signal() }
    guard control.remaining() != nil else { return nil }
    return autoreleasepool(invoking: body)
  }
}

/// The deadline one script observes from its thread, and whether its caller
/// has gone.
final class ScriptControl {
  let timeout: TimeInterval
  let deadline: DispatchTime
  private let lock = NSLock()
  private var abandoned = false

  init(timeout: TimeInterval) {
    self.timeout = timeout
    let seconds = max(0, min(timeout, 365 * 24 * 3600))
    deadline = .now() + seconds
  }

  func abandon() {
    lock.lock()
    abandoned = true
    lock.unlock()
  }

  /// Seconds left for the script; nil once the deadline passed or the
  /// caller is gone.
  func remaining() -> TimeInterval? {
    lock.lock()
    let gone = abandoned
    lock.unlock()
    let now = DispatchTime.now().uptimeNanoseconds
    guard !gone, deadline.uptimeNanoseconds > now else { return nil }
    return TimeInterval(deadline.uptimeNanoseconds - now) / 1_000_000_000
  }
}

/// One script's output, handed from its thread to the waiting caller.
final class ScriptResult {
  private let lock = NSLock()
  private let done = DispatchSemaphore(value: 0)
  private let deadline: DispatchTime
  private var output: AppleScriptOutput?

  init(deadline: DispatchTime) {
    self.deadline = deadline
  }

  func finish(_ output: AppleScriptOutput, at completedAt: DispatchTime = .now()) {
    lock.lock()
    // A buffered semaphore signal can win even after the wait's deadline.
    // Judge completion time, not when the caller gets scheduled again.
    if completedAt.uptimeNanoseconds < deadline.uptimeNanoseconds {
      self.output = output
    }
    lock.unlock()
    done.signal()
  }

  func wait() -> AppleScriptOutput? {
    guard done.wait(timeout: deadline) == .success else { return nil }
    lock.lock()
    defer { lock.unlock() }
    return output
  }
}

/// An AppleScript component instance (Components.h's `ComponentInstance`).
typealias OSAComponentInstance = UnsafeMutablePointer<CoreServices.ComponentInstanceRecord>

/// The Component Manager calls Swift does not import, resolved once from
/// CoreServices, which stays loaded for the life of the process.
private struct ComponentAPI {
  typealias OpenDefault = @convention(c) (OSType, OSType) -> OSAComponentInstance?
  typealias Close = @convention(c) (OSAComponentInstance?) -> OSErr

  let openDefault: OpenDefault
  let close: Close

  static let shared: ComponentAPI? = {
    guard
      let handle = dlopen(
        "/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY),
      let open = dlsym(handle, "OpenDefaultComponent"),
      let close = dlsym(handle, "CloseComponent")
    else { return nil }
    return ComponentAPI(
      openDefault: unsafeBitCast(open, to: OpenDefault.self),
      close: unsafeBitCast(close, to: Close.self))
  }()
}

/// Active procedure: AppleScript calls it periodically while a script runs;
/// an error return cancels the script.
private let activeProc: OSAActiveUPP = { refcon in
  guard let refcon else { return OSErr(userCanceledErr) }
  let control = Unmanaged<ScriptControl>.fromOpaque(refcon).takeUnretainedValue()
  return control.remaining() == nil ? OSErr(userCanceledErr) : OSErr(noErr)
}

/// Send procedure: every Apple Event the script sends, its reply timeout
/// capped by the script's deadline.
private let sendProc: OSASendUPP = { event, reply, sendMode, _, timeoutTicks, _, _, refcon in
  guard let refcon else { return OSErr(errAETimeout) }
  let control = Unmanaged<ScriptControl>.fromOpaque(refcon).takeUnretainedValue()
  guard let remaining = control.remaining() else { return OSErr(errAETimeout) }
  let status = AESendMessage(
    event, reply, sendMode,
    AppleScriptRunner.clampTicks(timeoutTicks, remaining: remaining))
  return OSErr(exactly: status) ?? OSErr(errAEEventFailed)
}

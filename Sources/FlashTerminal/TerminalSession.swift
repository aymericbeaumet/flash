import AppKit
import CFlashTerminal
import Darwin
import FlashCore
import Foundation

public struct TerminalConfiguration: Equatable, Sendable {
  /// Lines of history kept above the screen when a configuration names none;
  /// libghostty applies the cap (and a proportional byte cap, 4 MiB here) at
  /// its page boundaries.
  public static let defaultScrollbackLines = 2_000

  public let command: [String]
  public let workingDirectory: String?
  public let environment: [String: String]
  public let columns: Int
  public let rows: Int
  public let scrollbackLines: Int
  public init(
    command: [String], workingDirectory: String? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    columns: Int = 80, rows: Int = 24, scrollbackLines: Int = Self.defaultScrollbackLines
  ) {
    self.command = command
    self.workingDirectory = workingDirectory
    self.environment = environment
    self.columns = max(1, min(1000, columns))
    self.rows = max(1, min(1000, rows))
    self.scrollbackLines = max(0, min(Self.defaultScrollbackLines, scrollbackLines))
  }
}

struct TerminalColors: Equatable {
  let foreground: TerminalColor
  let background: TerminalColor
}

public enum TerminalSessionState: Equatable, Sendable {
  case idle
  case running(pid: Int32)
  case exited(code: Int32)
  case failed(TerminalLaunchFailure)
  case stopped
}

public enum TerminalSessionDiagnostic: Equatable, Sendable {
  case reapDeferred(pid: Int32)
  case reaped(pid: Int32)
}

enum TerminalChildReaping {
  static func poll(_ pid: pid_t) -> Bool {
    var status: Int32 = 0
    let result = flash_pty_wait(pid, &status)
    return result > 0 || (result < 0 && errno == ECHILD)
  }

  /// Waits for the child's exit event from the kernel instead of sleeping
  /// between polls, so a stop returns as soon as the child is gone. An exit
  /// that cannot be registered (already exited, or no kqueue) falls back to
  /// short sleeps until the deadline.
  static func wait(
    pid: pid_t, timeoutMilliseconds: UInt64, poll: (pid_t) -> Bool = Self.poll,
    awaitExit: (pid_t, Int32) -> Int32 = flash_pty_await_exit
  ) -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutMilliseconds * 1_000_000
    repeat {
      if poll(pid) { return true }
      let now = DispatchTime.now().uptimeNanoseconds
      if now >= deadline { return false }
      let remaining = Int32(clamping: (deadline - now + 999_999) / 1_000_000)
      switch awaitExit(pid, remaining) {
      case 0: return poll(pid)
      case 1: continue
      default: usleep(1_000)
      }
    } while true
  }

  /// A child that outlived both stop deadlines is reaped when the kernel
  /// reports its exit, not by re-checking on a timer.
  static func reapLater(pid: pid_t, completion: @escaping @Sendable () -> Void) {
    ProcessExit.reapWhenExited(pid, completion: completion)
  }
}

public final class TerminalSession: @unchecked Sendable {
  public let configuration: TerminalConfiguration
  public private(set) var state: TerminalSessionState = .idle
  public private(set) var frame: TerminalFrame?
  /// Whether the running process has been sent input: keys, text, pastes or
  /// mouse reports written to its PTY. Terminal replies and focus reports do
  /// not count, and neither does scrolling the view's own history. Set before
  /// the process's exit state publishes; a restart clears it.
  public private(set) var receivedInput = false
  public var onFrame: ((TerminalFrame) -> Void)?
  /// Queue-confined; see `setWantsFrames`.
  private var wantsFrames = true
  public var onInputRejected: ((Int) -> Void)?
  public var onStateChange: ((TerminalSessionState) -> Void)?
  public var onDiagnostic: ((TerminalSessionDiagnostic) -> Void)?
  private let queue = DispatchQueue(label: "com.flash.terminal.pty", qos: .userInitiated)
  private let queueKey = DispatchSpecificKey<Bool>()
  private let publicationLock = NSLock()
  private var publicationGeneration: UInt64 = 0
  /// Lock-protected (`publicationLock`) latest frame extracted on `queue`,
  /// read by `currentFrame()` in O(1) without blocking main behind PTY work.
  private var latestFrame: TerminalFrame?
  /// The PTY queue's run. Invalidating from the caller also drops main-queue
  /// publications already waiting when teardown or replacement is requested.
  private var runGeneration: UInt64 = 0
  private let buffer: TerminalBuffer
  private var descriptor: Int32 = -1
  private var child: pid_t = 0
  private var reader: (any DispatchSourceRead)?
  private var writer: (any DispatchSourceWrite)?
  private var process: (any DispatchSourceProcess)?
  private var pending = Data()
  private var columns: Int
  private var rows: Int
  /// Queue-confined: the environment the next start runs with, the
  /// configuration's until `restart(environment:)` replaces it.
  private var launchEnvironment: [String: String]
  private var cellWidth: UInt32 = 1
  private var cellHeight: UInt32 = 1
  private var started = false
  /// Queue-confined: an input encoder is running, so what it writes is input.
  private var encodingInput = false
  /// Queue-confined mirror of `receivedInput`.
  private var inputWritten = false
  /// Queue-confined: the child's process group is stopped (`pause`). A stop
  /// continues it first so it can act on its hangup.
  private var paused = false
  private var scheduledFrame = false
  /// Queue-confined: a redraw's frames wait for its output (`sendRedraw`).
  private var redrawHold: RedrawHold?
  /// Queue-confined; see `setColors`.
  private var appliedColors: TerminalColors?

  public init(configuration: TerminalConfiguration) {
    self.configuration = configuration
    launchEnvironment = configuration.environment
    queue.setSpecific(key: queueKey, value: true)
    columns = configuration.columns
    rows = configuration.rows
    buffer = TerminalBuffer(
      columns: columns, rows: rows, scrollbackLines: configuration.scrollbackLines)
    buffer.connectOutput()
    buffer.output = { [weak self] data in self?.enqueue(data) }
  }
  /// Teardown state moved off `self` in `deinit` so dropping a live session
  /// on main never stalls synchronously behind child reaping or PTY drains.
  private final class DetachedTeardown: @unchecked Sendable {
    let pid: pid_t
    let descriptor: Int32
    let paused: Bool
    let reader: (any DispatchSourceRead)?
    let writer: (any DispatchSourceWrite)?
    let process: (any DispatchSourceProcess)?

    init(
      pid: pid_t, descriptor: Int32, paused: Bool,
      reader: (any DispatchSourceRead)?, writer: (any DispatchSourceWrite)?,
      process: (any DispatchSourceProcess)?
    ) {
      self.pid = pid
      self.descriptor = descriptor
      self.paused = paused
      self.reader = reader
      self.writer = writer
      self.process = process
    }

    func run() {
      TerminalSession.terminateChild(
        pid: pid, descriptor: descriptor, paused: paused,
        closeResources: {
          reader?.cancel()
          writer?.cancel()
          process?.cancel()
          if descriptor >= 0 { close(descriptor) }
        },
        diagnostic: nil)
    }
  }

  deinit {
    guard child > 0 || descriptor >= 0 || reader != nil || writer != nil || process != nil else {
      return
    }
    let teardown = DetachedTeardown(
      pid: child, descriptor: descriptor, paused: paused,
      reader: reader, writer: writer, process: process)
    queue.async { teardown.run() }
  }

  public func start() { queue.async { [self] in startOnQueue() } }
  /// Stops the process and starts it again, with `environment` when given
  /// (a refreshed login environment) and the previous one otherwise.
  public func restart(environment: [String: String]? = nil) {
    let generation = invalidatePublications(clearLatestFrame: true)
    queue.async { [self] in
      if let environment { launchEnvironment = environment }
      stopOnQueue(publishStopped: false)
      runGeneration = generation
      started = false
      buffer.invalidate()
      flash_vt_reset(buffer.handle)
      publishedGeneration = 0
      storeLatestFrame(nil)
      startOnQueue()
    }
  }
  public func stop(completion: (() -> Void)? = nil) {
    let generation = invalidatePublications()
    let completion = completion.map { body in MainQueueCompletion<Void> { body() } }
    queue.async { [self] in
      runGeneration = generation
      stopOnQueue()
      completion?.deliver {}
    }
  }
  /// Reaping uses two 200 ms deadlines; delayed kernel exits are reaped asynchronously.
  public func shutdown() {
    let generation = invalidatePublications()
    let stop = {
      self.runGeneration = generation
      self.stopOnQueue()
    }
    if DispatchQueue.getSpecific(key: queueKey) == true {
      stop()
    } else {
      queue.sync(execute: stop)
    }
  }
  /// Stops every session at once: each child gets its hangup, termination
  /// and reaping deadlines on its own queue, so the whole set takes as long
  /// as its slowest child rather than the sum of them.
  public static func shutdown(_ sessions: [TerminalSession]) {
    let group = DispatchGroup()
    for session in sessions {
      let generation = session.invalidatePublications()
      let stop: @Sendable () -> Void = {
        session.runGeneration = generation
        session.stopOnQueue()
      }
      if DispatchQueue.getSpecific(key: session.queueKey) == true {
        stop()
      } else {
        session.queue.async(group: group, execute: stop)
      }
    }
    group.wait()
  }
  public func resize(columns: Int, rows: Int) {
    let columns = max(1, min(1000, columns))
    let rows = max(1, min(1000, rows))
    queue.async { [self] in
      guard self.columns != columns || self.rows != rows else { return }
      self.columns = columns
      self.rows = rows
      buffer.invalidate()
      flash_vt_resize(buffer.handle, UInt16(columns), UInt16(rows))
      if descriptor >= 0 {
        _ = flash_pty_resize_pixels(
          descriptor, UInt16(columns), UInt16(rows), cellWidth, cellHeight)
      }
      if wantsFrames {
        publishFrame()
      } else if started, hasLatestFrame, let snapshot = buffer.snapshot() {
        storeLatestFrame(snapshot)
      }
    }
  }
  public func setCellSize(width: Int, height: Int) {
    let width = UInt32(clamping: max(1, width))
    let height = UInt32(clamping: max(1, height))
    queue.async { [self] in
      guard cellWidth != width || cellHeight != height else { return }
      cellWidth = width
      cellHeight = height
      flash_vt_cell_size(buffer.handle, width, height)
      if descriptor >= 0 {
        _ = flash_pty_resize_pixels(descriptor, UInt16(columns), UInt16(rows), width, height)
      }
    }
  }
  /// Applying the colors already in effect is free: views rebind on every
  /// hover and configuration applies repeat unchanged styles, and neither
  /// should rebuild or republish the grid.
  public func setColors(foreground: NSColor, background: NSColor) {
    let fg = foreground.terminalRGB
    let bg = background.terminalRGB
    let colors = TerminalColors(foreground: TerminalColor(fg), background: TerminalColor(bg))
    queue.async { [self] in
      guard appliedColors != colors else { return }
      appliedColors = colors
      buffer.invalidate()
      flash_vt_colors(buffer.handle, fg, bg)
      if wantsFrames {
        publishFrame()
      } else if started, hasLatestFrame, let snapshot = buffer.snapshot() {
        storeLatestFrame(snapshot)
      }
    }
  }
  /// Stop the child's process group (SIGSTOP): it runs no code and costs no
  /// CPU until `resume`, and its screen stays as it was. Its PTY keeps its
  /// output buffered meanwhile, and a resize is delivered when it continues.
  public func pause() {
    queue.async { [self] in
      guard child > 0, !paused else { return }
      paused = true
      flash_pty_signal(descriptor, child, SIGSTOP, true)
    }
  }
  /// Continue a paused process group (SIGCONT).
  public func resume() {
    queue.async { [self] in
      guard child > 0, paused else { return }
      paused = false
      flash_pty_signal(descriptor, child, SIGCONT, true)
    }
  }
  public func send(_ data: Data) { queue.async { [self] in encodeInput { enqueue(data) } } }
  /// Send input that redraws the whole screen, a pager's reload. `less`
  /// paints a full repaint in several writes, scrolling each line up from the
  /// bottom, so a frame between two of them shows the page shifted; the
  /// output this input causes publishes once, when it settles.
  public func sendRedraw(_ data: Data) {
    queue.async { [self] in
      let now = DispatchTime.now().uptimeNanoseconds
      redrawHold = RedrawHold(startedAt: now, lastOutputAt: now)
      encodeInput { enqueue(data) }
      checkRedrawHold()
    }
  }
  public func paste(_ text: String) {
    queue.async { [self] in
      var bytes = Array(text.utf8CString)
      let count = bytes.count - 1
      encodeInput {
        bytes.withUnsafeMutableBufferPointer {
          flash_vt_paste(buffer.handle, $0.baseAddress, count)
        }
      }
    }
  }
  public func setFocused(_ focused: Bool) {
    queue.async { [self] in flash_vt_focus(buffer.handle, focused) }
  }
  /// Wheel and trackpad scrolls share the output frame coalescing: the first
  /// scroll after a quiet interval publishes at once, a burst settles at the
  /// frame interval, and only rows whose content moved are rebuilt.
  public func scroll(lines: Int) {
    queue.async { [self] in
      flash_vt_scroll(buffer.handle, Int32(clamping: lines))
      scheduleFrame()
    }
  }
  public func key(code: UInt16, modifiers: UInt16, action: Int32, text: String, unshifted: UInt32) {
    queue.async { [self] in
      encodeInput {
        text.withCString {
          flash_vt_key(buffer.handle, code, modifiers, action, $0, text.utf8.count, unshifted)
        }
      }
    }
  }
  public func mousePosition(action: Int32, button: Int32, modifiers: UInt16, x: Double, y: Double) {
    queue.async { [self] in
      encodeInput { flash_vt_mouse(buffer.handle, action, button, modifiers, x, y) }
    }
  }

  /// Runs an input encoder: whatever it writes to the PTY is input. The VT
  /// writes synchronously, so replies to the child's own queries never count.
  private func encodeInput(_ encode: () -> Void) {
    encodingInput = true
    encode()
    encodingInput = false
  }

  private func startOnQueue() {
    guard !started else { return }
    started = true
    paused = false
    if inputWritten {
      inputWritten = false
      publishOnMain { $0.receivedInput = false }
    }
    guard let command = configuration.command.first, !command.isEmpty,
      !configuration.command.contains(where: { $0.contains("\0") }),
      !launchEnvironment.contains(where: {
        $0.key.contains("=") || $0.key.contains("\0") || $0.value.contains("\0")
      })
    else {
      publishState(.failed(.invalidCommand))
      return
    }
    var environment = launchEnvironment
    environment["TERM"] = "xterm-256color"
    environment["COLORTERM"] = "truecolor"
    // A name no PATH directory holds fails here, without forking a child.
    guard let executable = TerminalExecutable.resolve(command, path: environment["PATH"]) else {
      publishState(.failed(.commandNotFound(command)))
      return
    }
    let argv = configuration.command.map { strdup($0) } + [nil]
    let env = environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
      for pointer in argv { free(pointer) }
      for pointer in env { free(pointer) }
    }
    var failedStep: Int32 = FLASH_PTY_STEP_SPAWN
    descriptor = argv.withUnsafeBufferPointer { args in
      env.withUnsafeBufferPointer { values in
        executable.withCString { path in
          if let directory = configuration.workingDirectory {
            return directory.withCString {
              flash_pty_spawn(
                path, args.baseAddress, values.baseAddress, $0,
                UInt16(columns), UInt16(rows), &child, &failedStep)
            }
          }
          return flash_pty_spawn(
            path, args.baseAddress, values.baseAddress, nil,
            UInt16(columns), UInt16(rows), &child, &failedStep)
        }
      }
    }
    guard descriptor >= 0 else {
      let code = errno
      switch failedStep {
      case FLASH_PTY_STEP_DIRECTORY:
        publishState(.failed(.workingDirectory(configuration.workingDirectory ?? "", errno: code)))
      case FLASH_PTY_STEP_EXEC:
        publishState(.failed(.cannotExecute(executable, errno: code)))
      default:
        publishState(.failed(.spawnFailed(errno: code)))
      }
      return
    }
    let generation = runGeneration
    let reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
    reader.setEventHandler { [weak self] in
      guard let self, self.runGeneration == generation else { return }
      self.readAvailable()
    }
    self.reader = reader
    let process = DispatchSource.makeProcessSource(
      identifier: child, eventMask: .exit, queue: queue)
    let pid = child
    process.setEventHandler { [weak self] in
      guard let self, self.runGeneration == generation else { return }
      self.childExited(expectedPID: pid)
    }
    self.process = process
    reader.resume()
    process.resume()
    publishState(.running(pid: child))
    publishFrame()
  }
  /// Reused across wakeups so a busy PTY never allocates per chunk.
  private var readBuffer = [UInt8](repeating: 0, count: 32 * 1024)

  private func readAvailable() {
    guard descriptor >= 0 else { return }
    var consumed = 0
    while consumed < 256 * 1024 {
      let count = readBuffer.withUnsafeMutableBytes { bytes in
        read(descriptor, bytes.baseAddress, bytes.count)
      }
      if count > 0 {
        readBuffer.withUnsafeBufferPointer { bytes in
          buffer.write(bytes.baseAddress!, count: count)
        }
        consumed += count
      } else if count < 0 && errno == EINTR {
        continue
      } else {
        if count == 0 || (count < 0 && errno != EAGAIN) {
          reader?.cancel()
          reader = nil
        }
        break
      }
    }
    if consumed > 0 { scheduleFrame() }
  }
  private func enqueue(_ data: Data) {
    guard descriptor >= 0 else { return }
    // Bound input queued behind a child that stops reading its PTY.
    guard pending.count + data.count <= 4 * 1024 * 1024 else {
      publishOnMain { $0.onInputRejected?(data.count) }
      return
    }
    pending.append(data)
    if encodingInput, !inputWritten {
      inputWritten = true
      publishOnMain { $0.receivedInput = true }
    }
    flushWrites()
  }
  private func flushWrites() {
    guard descriptor >= 0 else { return }
    while !pending.isEmpty {
      let count = pending.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
      if count > 0 {
        pending.removeFirst(count)
      } else if count < 0 && errno == EINTR {
        continue
      } else {
        break
      }
    }
    if pending.isEmpty {
      writer?.cancel()
      writer = nil
    } else if writer == nil {
      let generation = runGeneration
      let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
      source.setEventHandler { [weak self] in
        guard let self, self.runGeneration == generation else { return }
        self.flushWrites()
      }
      writer = source
      source.resume()
    }
  }
  private func childExited(expectedPID: pid_t) {
    guard child == expectedPID, child > 0 else { return }
    readAvailable()
    // The exit event is the kernel's report that the child is exiting; the
    // blocking reap waits out its last exit steps instead of re-checking.
    guard let status = ProcessExit.reap(child) else {
      child = 0
      closeSources()
      if wantsFrames {
        publishFrame()
      } else if let snapshot = buffer.snapshot() {
        storeLatestFrame(snapshot)
      }
      publishState(.failed(.exitStatusUnavailable))
      return
    }
    flash_pty_signal(descriptor, child, SIGKILL, false)
    child = 0
    closeSources()
    if wantsFrames {
      publishFrame()
    } else if let snapshot = buffer.snapshot() {
      storeLatestFrame(snapshot)
    }
    publishState(.exited(code: status))
  }
  private func closeSources() {
    scheduledFrame = false
    redrawHold = nil
    reader?.cancel()
    reader = nil
    writer?.cancel()
    writer = nil
    process?.cancel()
    process = nil
    if descriptor >= 0 {
      close(descriptor)
      descriptor = -1
    }
    pending.removeAll(keepingCapacity: false)
  }
  private static func terminateChild(
    pid: pid_t, descriptor: Int32, paused: Bool,
    closeResources: () -> Void,
    diagnostic: MainQueueCompletion<TerminalSessionDiagnostic>?
  ) {
    if pid > 0 {
      // A stopped process handles no signal but SIGKILL: continue it so the
      // hangup and termination reach it and it can exit on its own terms.
      if paused {
        flash_pty_signal(descriptor, pid, SIGCONT, true)
      }
      flash_pty_signal(descriptor, pid, SIGHUP, true)
      flash_pty_signal(descriptor, pid, SIGTERM, true)
      let reaped = TerminalChildReaping.wait(pid: pid, timeoutMilliseconds: 200)
      // Group members can outlive their leader. Never signal its PID after reaping it.
      flash_pty_signal(descriptor, pid, SIGKILL, !reaped)
      // Closing the master and cancelling the process source must precede final reaping.
      closeResources()
      if !reaped && !TerminalChildReaping.wait(pid: pid, timeoutMilliseconds: 200) {
        diagnostic?.deliver { .reapDeferred(pid: pid) }
        TerminalChildReaping.reapLater(pid: pid) {
          diagnostic?.deliver { .reaped(pid: pid) }
        }
      }
    } else {
      closeResources()
    }
  }

  private func stopOnQueue(publishStopped: Bool = true) {
    let pid = child
    let wasPaused = paused
    paused = false
    child = 0
    let diagnostic = onDiagnostic.map { MainQueueCompletion($0) }
    Self.terminateChild(
      pid: pid, descriptor: descriptor, paused: wasPaused,
      closeResources: { closeSources() },
      diagnostic: diagnostic)
    if publishStopped { publishState(.stopped) }
  }

  private func invalidatePublications(clearLatestFrame: Bool = false) -> UInt64 {
    publicationLock.withLock {
      publicationGeneration &+= 1
      if clearLatestFrame { latestFrame = nil }
      return publicationGeneration
    }
  }

  private var hasLatestFrame: Bool {
    publicationLock.withLock { latestFrame != nil }
  }

  private func storeLatestFrame(_ snapshot: TerminalFrame?) {
    let generation = runGeneration
    publicationLock.withLock {
      guard publicationGeneration == generation else { return }
      latestFrame = snapshot
    }
  }

  /// Waits for work already enqueued on the PTY queue to finish. Tests use
  /// this barrier without spinning the main run loop.
  func flushQueueForTesting() {
    queue.sync {}
  }

  private func publishOnMain(_ update: @escaping @Sendable (TerminalSession) -> Void) {
    let generation = runGeneration
    DispatchQueue.main.async { [weak self] in
      guard let self,
        self.publicationLock.withLock({ self.publicationGeneration == generation })
      else { return }
      update(self)
    }
  }

  private func publishState(_ state: TerminalSessionState) {
    publishOnMain {
      $0.state = state
      $0.onStateChange?(state)
    }
  }
  /// The most recent frame extracted on the session queue, read in O(1)
  /// without blocking main behind PTY I/O, spawn or child reaping. When a
  /// hidden session becomes visible again, `setWantsFrames(true)` publishes
  /// any newer screen asynchronously.
  public func currentFrame() -> TerminalFrame? {
    dispatchPrecondition(condition: .onQueue(.main))
    let current = publicationLock.withLock { latestFrame }
    if let current, frame == nil || current.generation >= frame!.generation {
      frame = current
    }
    return frame
  }

  /// Whether anything consumes frames. A hidden persistent popup keeps
  /// parsing output but skips the per-frame grid snapshot and the main-thread
  /// hop; re-enabling publishes one frame at once.
  public func setWantsFrames(_ wants: Bool) {
    queue.async { [weak self] in
      guard let self, self.wantsFrames != wants else { return }
      self.wantsFrames = wants
      if wants, self.redrawHold == nil { self.publishFrame() }
    }
  }

  /// Frames publish on the leading edge: output after a quiet period is
  /// snapshotted immediately, and only a burst inside the interval waits for
  /// its end, so a keystroke echo never pays the coalescing window.
  static let frameInterval: UInt64 = 16_000_000
  private var lastFrameUptime: UInt64 = 0
  private var publishedGeneration: UInt64 = 0
  private func scheduleFrame() {
    if redrawHold != nil {
      redrawHold?.output(at: DispatchTime.now().uptimeNanoseconds)
      return
    }
    guard wantsFrames, !scheduledFrame else { return }
    let elapsed = DispatchTime.now().uptimeNanoseconds &- lastFrameUptime
    guard elapsed < Self.frameInterval else {
      publishFrame()
      return
    }
    scheduledFrame = true
    let generation = runGeneration
    queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.frameInterval - elapsed))) {
      [weak self] in
      guard let self, self.runGeneration == generation else { return }
      self.scheduledFrame = false
      self.publishFrame()
    }
  }
  /// A redraw's output settles once it has been quiet for `settle`, or at
  /// `cap` however busy it stays; until then no frame publishes, and then
  /// one does. Each check re-arms at most until the cap.
  struct RedrawHold {
    static let settle: UInt64 = 3 * frameInterval
    static let cap: UInt64 = 500_000_000
    let startedAt: UInt64
    var lastOutputAt: UInt64
    var sawOutput = false
    var checkScheduled = false

    mutating func output(at now: UInt64) {
      lastOutputAt = now
      sawOutput = true
    }

    /// When to look again, or nil once the output has settled.
    func nextCheck(at now: UInt64) -> UInt64? {
      let deadline = startedAt &+ Self.cap
      guard now < deadline else { return nil }
      guard sawOutput else { return min(now &+ Self.settle, deadline) }
      let settled = lastOutputAt &+ Self.settle
      return now >= settled ? nil : min(settled, deadline)
    }
  }

  private func checkRedrawHold() {
    guard var hold = redrawHold, !hold.checkScheduled else { return }
    let now = DispatchTime.now().uptimeNanoseconds
    guard let next = hold.nextCheck(at: now) else {
      redrawHold = nil
      publishFrame()
      return
    }
    hold.checkScheduled = true
    redrawHold = hold
    let generation = runGeneration
    queue.asyncAfter(deadline: .now() + .nanoseconds(Int(next &- now))) { [weak self] in
      guard let self, self.runGeneration == generation, self.redrawHold != nil else { return }
      self.redrawHold?.checkScheduled = false
      self.checkRedrawHold()
    }
  }

  private func publishFrame() {
    guard wantsFrames, let snapshot = buffer.snapshot() else { return }
    lastFrameUptime = DispatchTime.now().uptimeNanoseconds
    storeLatestFrame(snapshot)
    guard snapshot.generation != publishedGeneration else { return }
    publishedGeneration = snapshot.generation
    publishOnMain { session in
      if let current = session.frame, current.generation > snapshot.generation { return }
      session.frame = snapshot
      session.onFrame?(snapshot)
    }
  }
}

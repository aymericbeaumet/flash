import AppKit
import FlashProviders
import Foundation
import os

/// Explicit dictation lifecycle state machine.
enum DictationState: String, Equatable, Sendable {
  case idle
  case recording
  case transcribing
  case enhancing
}

/// Optional short system audio cues played on dictation start/stop.
enum DictationSound: Equatable, Sendable {
  case start
  case stop
}

/// Immutable UI projection published to `StatusBarController` and `OverlayPanel`.
struct DictationSnapshot: Equatable, Sendable {
  static let barCount = DictationAudioMeter.barCount

  var state: DictationState
  var elapsedSeconds: TimeInterval
  /// Smoothed perceptual broadband level in `0...1`.
  var level: Float
  /// Seven center-weighted perceptual voice equalizer bars in `0...1`.
  var bars: [Float]
  /// Monotonic animation frame counter driven by `PollScheduler` while recording
  /// (subtle idle listening breath) or processing (centered orbital spinner).
  var animationFrame: Int = 0
  var microphoneName: String?

  static let idle = DictationSnapshot(
    state: .idle,
    elapsedSeconds: 0,
    level: 0,
    bars: Array(repeating: 0, count: barCount),
    animationFrame: 0,
    microphoneName: nil)
}

/// Pure formatting & luminance choreography helpers shared by `flash.dictation`,
/// `flash.dictation_state`, the inline mode pill (`#{flash.mode}`), and the
/// `OverlayPanel` floating dictation pill.
enum DictationStatusFormatter {
  private static let sparkBlocks: [Character] = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
  /// Codex-style crisp 10-frame Braille orbital used during local ANE ASR.
  static let transcribingSpinnerFrames: [String] = [
    "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏",
  ]
  /// Rich 8-frame Braille swirl (`AppleBraille`, identical 8.20 pt advance width
  /// as `transcribingSpinnerFrames`) used during LLM post-processing.
  static let enhancingSpinnerFrames: [String] = [
    "⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷",
  ]

  static func loadingSpinnerGlyph(for state: DictationState, frame: Int) -> String {
    let normalized = max(0, frame)
    switch state {
    case .transcribing:
      return transcribingSpinnerFrames[normalized % transcribingSpinnerFrames.count]
    case .enhancing:
      return enhancingSpinnerFrames[normalized % enhancingSpinnerFrames.count]
    case .idle, .recording:
      return ""
    }
  }

  /// Display bars for UI rendering: returns the real 7-band perceptual DSP bars
  /// while speaking, smoothly blending a gentle center listening breath (`<= 0.16`)
  /// when the room is completely silent so the mic visibly reads as live.
  static func displayBars(for snapshot: DictationSnapshot) -> [Float] {
    let count = DictationSnapshot.barCount
    var bars: [Float]
    if snapshot.bars.count >= count {
      bars = Array(snapshot.bars.prefix(count))
    } else {
      bars = snapshot.bars + Array(repeating: Float(0), count: count - snapshot.bars.count)
    }
    bars = bars.map { min(max($0, 0), 1) }
    guard snapshot.state == .recording else { return bars }

    let peak = max(snapshot.level, bars.max() ?? 0)
    // Fade the calm listening breath out linearly as soon as speech starts.
    let breathWeight = max(0, 1 - peak / 0.12)
    guard breathWeight > 0 else { return bars }

    // Slow ~1.6 s sinusoidal breath (32 frames @ 20 Hz) centered on bar 3.
    let theta = Float(snapshot.animationFrame % 32) * (2.0 * Float.pi / 32.0)
    let pulse = 0.5 - 0.5 * cosf(theta)
    let centerBoost = pulse * 0.16 * breathWeight
    let flankBoost = pulse * 0.06 * breathWeight
    let center = count / 2
    bars[center] = max(bars[center], centerBoost)
    if center > 0 { bars[center - 1] = max(bars[center - 1], flankBoost) }
    if center + 1 < count { bars[center + 1] = max(bars[center + 1], flankBoost) }
    return bars
  }

  static func statusText(for snapshot: DictationSnapshot) -> String {
    switch snapshot.state {
    case .idle:
      return ""
    case .recording:
      let bars = displayBars(for: snapshot)
      return
        "● \(formattedElapsed(snapshot.elapsedSeconds)) \(sparkline(bars, count: DictationSnapshot.barCount))"
    case .transcribing:
      return
        "\(loadingSpinnerGlyph(for: .transcribing, frame: snapshot.animationFrame)) Transcribing"
    case .enhancing:
      return "\(loadingSpinnerGlyph(for: .enhancing, frame: snapshot.animationFrame)) Enhancing"
    }
  }

  /// Compact fixed-width inline readout substituted directly inside
  /// `#[pill]#{flash.mode}#[nopill]` while preserving exact mode color and
  /// base-mode pill width (zero shift of adjacent status-bar segments):
  /// - Recording: 7-bar real-time voice equalizer (`▁▂▄█▆▃▁`, 51.93 pt exact).
  /// - Processing: centered Braille orbital spinner (`⠋`…`⠏` while transcribing,
  ///   `⣾`…`⣷` while enhancing, 8.20 pt exact across every frame and stage).
  static func inlineModeText(for snapshot: DictationSnapshot) -> String {
    switch snapshot.state {
    case .idle:
      return ""
    case .recording:
      return sparkline(displayBars(for: snapshot), count: DictationSnapshot.barCount)
    case .transcribing, .enhancing:
      return loadingSpinnerGlyph(for: snapshot.state, frame: snapshot.animationFrame)
    }
  }

  /// Per-glyph luminance choreography paired with `inlineModeText(for:)`.
  static func pillVisual(for snapshot: DictationSnapshot) -> ModePillDictationVisual {
    switch snapshot.state {
    case .idle:
      return .none
    case .recording:
      return .levelBars(displayBars(for: snapshot))
    case .transcribing:
      return .loadingSpinner(phase: snapshot.animationFrame, eightDot: false)
    case .enhancing:
      return .loadingSpinner(phase: snapshot.animationFrame, eightDot: true)
    }
  }

  /// Foreground opacity multiplier for an equalizer bar at normalized `level` (`0...1`).
  static func barAlpha(level: Float) -> CGFloat {
    let clamped = min(max(level.isFinite ? level : 0, 0), 1)
    return 0.52 + 0.48 * CGFloat(powf(clamped, 0.72))
  }

  /// Subtle breathing foreground opacity multiplier for the centered orbital
  /// loading spinner (`0.78...1.0`), keeping it crisp across every phase.
  static func spinnerAlpha(phase: Int) -> CGFloat {
    let step = max(0, phase)
    let pulse = 0.5 + 0.5 * cos(Double(step) * 0.45)
    return CGFloat(0.78 + 0.22 * pulse)
  }

  static func statusState(for state: DictationState) -> String {
    state == .idle ? "" : state.rawValue
  }

  static func formattedElapsed(_ seconds: TimeInterval) -> String {
    let clamped = max(0, Int(seconds.rounded(.down)))
    let minutes = clamped / 60
    let remainder = clamped % 60
    return "\(minutes):\(remainder < 10 ? "0" : "")\(remainder)"
  }

  static func sparkline(_ bars: [Float], count: Int = DictationSnapshot.barCount) -> String {
    guard count > 0 else { return "" }
    let slice: [Float]
    if bars.count >= count {
      slice = Array(bars.suffix(count))
    } else {
      slice = Array(repeating: Float(0), count: count - bars.count) + bars
    }
    return String(
      slice.map { raw in
        let clamped = min(max(raw.isFinite ? raw : 0, 0), 1)
        let index = min(
          sparkBlocks.count - 1,
          max(0, Int((clamped * Float(sparkBlocks.count - 1)).rounded())))
        return sparkBlocks[index]
      })
  }
}

/// Main-thread owner of local dictation: manages the explicit state machine,
/// microphone capture, `DictationPipeline` streaming + prewarming, `PollScheduler`
/// meter and thinking-spinner ticks, and smart transcript delivery.
///
/// `@unchecked Sendable`: every mutable property is main-thread-owned except
/// `meterLock` (`OSAllocatedUnfairLock`); every off-main callback hops back to
/// `DispatchQueue.main` / `MainActor` before touching controller state.
final class DictationController: @unchecked Sendable {
  static let meterPollClientID = "core:dictation-meter"
  static let spinnerPollClientID = "core:dictation-spinner"
  static let prewarmPollClientID = "core:dictation-prewarm"
  static let startTimeoutClientID = "core:dictation-start-timeout"
  static let meterIntervalMs = 50
  static let spinnerIntervalMs = 80
  static let startupPrewarmDelayMs = 1_500
  /// Upper bound for off-main CoreAudio startup so a wedged audio daemon can
  /// never lock up dictation or freeze the main thread.
  static let defaultStartTimeoutMs = 3_000

  private(set) var config: Config.Dictation
  private(set) var state: DictationState = .idle
  private(set) var snapshot: DictationSnapshot = .idle
  private(set) var activeMicrophoneName: String?
  private(set) var wasCommandLineOpenAtStart = false

  /// Hooks wired by `AppDelegate` (and stubbed in unit tests).
  var onSnapshotChanged: ((DictationSnapshot) -> Void)?
  var onAlert: ((StatusAlert) -> Void)?
  var onDeliverText: ((String) -> Void)?
  var isCommandLineOpen: () -> Bool = { false }

  private var pipeline: DictationPipeline
  private let makePipeline: (Config.Dictation) -> DictationPipeline
  private let audioCapture: any DictationAudioCapturing
  private let microphoneAuth: any DictationMicrophoneAuthorizing
  private let resolveInputDevice: ([String]) -> AudioInputDeviceDescriptor?
  private let validateModels: (DictationPipeline) -> VoiceModelPaths.ValidationReport
  private let playSound: (DictationSound) -> Void
  private let scheduler: PollScheduler
  private let now: () -> TimeInterval
  private let audioQueue: DispatchQueue
  private let startTimeoutMs: Int

  private let meterLock = OSAllocatedUnfairLock(initialState: DictationAudioMeter())
  private var sessionGeneration: UInt64 = 0
  private var pendingStartGeneration: UInt64?
  private var recordingStartedAt: TimeInterval = 0
  private var thinkingFrame: Int = 0
  private var finishTask: Task<Void, Never>?
  private var prewarmTask: Task<Void, Never>?
  private var pendingPipelineRebuild = false
  private lazy var startTimeoutDeadline = PollDeadline(
    Self.startTimeoutClientID, priority: .high, on: .main, scheduler: scheduler)

  init(
    config: Config.Dictation = Config.Dictation(),
    pipeline: DictationPipeline? = nil,
    makePipeline: @escaping (Config.Dictation) -> DictationPipeline = {
      DictationPipeline(config: $0.pipelineConfig)
    },
    audioCapture: any DictationAudioCapturing = DictationAudioCapture(),
    microphoneAuth: any DictationMicrophoneAuthorizing = SystemMicrophoneAuthorizer(),
    resolveInputDevice: @escaping ([String]) -> AudioInputDeviceDescriptor? = { priority in
      CoreAudioDevices().resolvePreferredInputDevice(priority: priority)
    },
    validateModels: @escaping (DictationPipeline) -> VoiceModelPaths.ValidationReport = {
      $0.paths.validate()
    },
    playSound: @escaping (DictationSound) -> Void = DictationController.playSystemSound,
    scheduler: PollScheduler = .shared,
    now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    audioQueue: DispatchQueue = DispatchQueue(
      label: "com.flash.dictation.audio", qos: .userInitiated),
    startTimeoutMs: Int = DictationController.defaultStartTimeoutMs
  ) {
    self.config = config
    self.makePipeline = makePipeline
    self.pipeline = pipeline ?? makePipeline(config)
    self.audioCapture = audioCapture
    self.microphoneAuth = microphoneAuth
    self.resolveInputDevice = resolveInputDevice
    self.validateModels = validateModels
    self.playSound = playSound
    self.scheduler = scheduler
    self.now = now
    self.audioQueue = audioQueue
    self.startTimeoutMs = max(50, startTimeoutMs)
  }

  deinit {
    shutdown()
  }

  // MARK: - Lifecycle & Configuration

  func applyConfig(_ newConfig: Config.Dictation) {
    guard newConfig != config else { return }
    let previous = config
    let pipelineChanged = previous.pipelineConfig != newConfig.pipelineConfig
    config = newConfig

    if !newConfig.enabled, state != .idle {
      cancel()
    }
    if pipelineChanged {
      if state == .idle {
        rebuildPipeline()
      } else {
        pendingPipelineRebuild = true
      }
    }
    if newConfig.enabled, newConfig.prewarm,
      !previous.enabled || !previous.prewarm || pipelineChanged
    {
      prewarmIfEnabled(reason: "config_reload")
    }
  }

  /// Lightly delays startup prewarming on the shared clock so launch stays instant.
  func scheduleStartupPrewarm() {
    guard config.enabled, config.prewarm else { return }
    scheduler.scheduleOnce(
      Self.prewarmPollClientID,
      afterMs: Self.startupPrewarmDelayMs,
      priority: .low,
      on: .main
    ) { [weak self] in
      self?.prewarmIfEnabled(reason: "launch")
    }
  }

  /// Warms Silero VAD + Parakeet Ultra CoreML models off-main when enabled and ready.
  func prewarmIfEnabled(reason: String) {
    guard config.enabled, config.prewarm else { return }
    let activePipeline = pipeline
    guard validateModels(activePipeline).parakeetReady else {
      FlashLog.debug("[dictation] prewarm_skipped reason=\(reason) missing_models=true")
      return
    }
    prewarmTask?.cancel()
    prewarmTask = Task(priority: .utility) {
      do {
        try await activePipeline.prewarm()
        FlashLog.debug("[dictation] prewarm_complete reason=\(reason)")
      } catch is CancellationError {
        return
      } catch {
        FlashLog.warn("[dictation] prewarm_failed reason=\(reason) error=\(error)")
      }
    }
  }

  func shutdown() {
    scheduler.unregister(Self.meterPollClientID)
    scheduler.unregister(Self.spinnerPollClientID)
    scheduler.unregister(Self.prewarmPollClientID)
    startTimeoutDeadline.cancel()
    pendingStartGeneration = nil
    prewarmTask?.cancel()
    prewarmTask = nil
    finishTask?.cancel()
    finishTask = nil
    sessionGeneration &+= 1
    audioCapture.stop()
    pipeline.cancelSession()
    state = .idle
    thinkingFrame = 0
    activeMicrophoneName = nil
    snapshot = .idle
  }

  // MARK: - Commands (`dictate toggle|start|stop|cancel`)

  func toggle() {
    if pendingStartGeneration != nil {
      cancel()
      return
    }
    switch state {
    case .idle:
      start()
    case .recording:
      stop()
    case .transcribing, .enhancing:
      // Processing is already underway; explicit `dictate cancel` aborts.
      break
    }
  }

  func start() {
    guard state == .idle, pendingStartGeneration == nil else { return }

    guard config.enabled else {
      onAlert?(
        StatusAlert(
          title: "Dictation is disabled",
          value: "Set [dictation] enabled = true in flash.toml",
          style: .warning))
      return
    }

    switch microphoneAuth.authorizationStatus() {
    case .authorized:
      sessionGeneration &+= 1
      startAfterMicrophoneAuthorized(generation: sessionGeneration)
    case .notDetermined:
      sessionGeneration &+= 1
      let generation = sessionGeneration
      microphoneAuth.requestAccess { [weak self] granted in
        guard let controller = self else { return }
        DispatchQueue.main.async {
          guard controller.sessionGeneration == generation, controller.state == .idle else {
            return
          }
          guard granted else {
            controller.presentMicrophoneDeniedAlert()
            return
          }
          controller.startAfterMicrophoneAuthorized(generation: generation)
        }
      }
    case .denied, .restricted:
      presentMicrophoneDeniedAlert()
    }
  }

  func stop() {
    guard state == .recording else { return }
    let generation = sessionGeneration
    let activePipeline = pipeline

    // Release the microphone and stop the 20 Hz meter tick immediately.
    audioCapture.stop()
    scheduler.unregister(Self.meterPollClientID)
    if config.sounds { playSound(.stop) }

    let elapsed = max(0, now() - recordingStartedAt)
    state = .transcribing
    thinkingFrame = 0
    publishSnapshot(
      DictationSnapshot(
        state: .transcribing,
        elapsedSeconds: elapsed,
        level: 0,
        bars: Array(repeating: 0, count: DictationSnapshot.barCount),
        animationFrame: thinkingFrame,
        microphoneName: activeMicrophoneName))

    // Processing-scoped 12.5 Hz orbital spinner + shimmer tick on the shared
    // clock; unregistered the moment processing completes, fails, or cancels.
    scheduler.register(
      Self.spinnerPollClientID,
      everyMs: Self.spinnerIntervalMs,
      priority: .normal,
      on: .main
    ) { [weak self] in
      self?.spinnerTick()
    }

    FlashLog.info("[dictation] stop elapsed_s=\(String(format: "%.2f", elapsed))")

    let onEnhancing: @Sendable () -> Void = { [weak self] in
      guard let controller = self else { return }
      DispatchQueue.main.async {
        controller.transitionToEnhancingIfCurrent(generation: generation)
      }
    }

    finishTask?.cancel()
    finishTask = Task { [weak self] in
      do {
        let result = try await activePipeline.finishSession(onEnhancing: onEnhancing)
        guard let controller = self else { return }
        await MainActor.run {
          controller.completeSession(result: result, generation: generation)
        }
      } catch is CancellationError {
        guard let controller = self else { return }
        await MainActor.run {
          controller.finishIfCancelled(generation: generation)
        }
      } catch DictationPipelineError.cancelled {
        guard let controller = self else { return }
        await MainActor.run {
          controller.finishIfCancelled(generation: generation)
        }
      } catch {
        guard let controller = self else { return }
        await MainActor.run {
          controller.failSession(error: error, generation: generation)
        }
      }
    }
  }

  func cancel() {
    guard state != .idle || pendingStartGeneration != nil else { return }
    sessionGeneration &+= 1
    pendingStartGeneration = nil
    startTimeoutDeadline.cancel()
    audioCapture.stop()
    scheduler.unregister(Self.meterPollClientID)
    scheduler.unregister(Self.spinnerPollClientID)
    finishTask?.cancel()
    finishTask = nil
    pipeline.cancelSession()
    resetToIdle()
    FlashLog.info("[dictation] cancelled")
  }

  /// Cancels an active or starting recording on bare Escape. Returns true when
  /// Escape was consumed by dictation so callers know not to dismiss Flashlight
  /// or route Escape further.
  @discardableResult
  func cancelRecordingIfActive() -> Bool {
    guard state == .recording || pendingStartGeneration != nil else { return false }
    cancel()
    return true
  }

  // MARK: - Private Flow

  private func startAfterMicrophoneAuthorized(generation: UInt64) {
    guard sessionGeneration == generation, state == .idle, pendingStartGeneration == nil else {
      return
    }

    let validation = validateModels(pipeline)
    guard validation.parakeetReady else {
      onAlert?(
        StatusAlert(
          title: "Dictation models missing",
          value: config.modelDir,
          style: .warning))
      FlashLog.warn(
        "[dictation] missing_models dir=\(config.modelDir) "
          + "missing=\(validation.missingRequiredFiles.joined(separator: ","))")
      return
    }

    wasCommandLineOpenAtStart = isCommandLineOpen()
    pendingStartGeneration = generation
    meterLock.withLock { $0 = DictationAudioMeter() }

    let activePipeline = pipeline
    activePipeline.beginSession()

    let priority = config.microphones
    let resolveDevice = resolveInputDevice
    let capture = audioCapture
    let timeoutMs = startTimeoutMs

    startTimeoutDeadline.arm(afterMs: timeoutMs) { [weak self] in
      guard let self, self.sessionGeneration == generation,
        self.pendingStartGeneration == generation
      else { return }
      self.pendingStartGeneration = nil
      self.sessionGeneration &+= 1
      activePipeline.cancelSession()
      self.activeMicrophoneName = nil
      self.onAlert?(
        StatusAlert(
          title: "Dictation could not start",
          value: "Audio input timed out — macOS CoreAudio did not respond.",
          style: .error))
      FlashLog.error("[dictation] capture_start_timed_out timeout_ms=\(timeoutMs)")
    }

    // Never run CoreAudio device enumeration or audio-unit/queue startup on the
    // main thread: a slow or wedged coreaudiod IPC must never freeze the app or
    // keyboard tap.
    audioQueue.async { [weak self] in
      let selectedDevice = resolveDevice(priority)
      let startError: Error?
      do {
        try capture.start(device: selectedDevice) { [weak self, activePipeline] samples in
          _ = activePipeline.appendAudio(samples)
          self?.recordAudioSamples(samples)
        }
        startError = nil
      } catch {
        startError = error
      }

      DispatchQueue.main.async { [weak self] in
        guard let self else {
          if startError == nil { capture.stop() }
          return
        }
        guard self.sessionGeneration == generation, self.pendingStartGeneration == generation else {
          if startError == nil { capture.stop() }
          return
        }
        self.pendingStartGeneration = nil
        self.startTimeoutDeadline.cancel()

        if let startError {
          activePipeline.cancelSession()
          self.activeMicrophoneName = nil
          self.onAlert?(
            StatusAlert(
              title: "Dictation could not start",
              value: startError.localizedDescription,
              style: .error))
          FlashLog.error("[dictation] capture_start_failed error=\(startError)")
          return
        }

        self.activeMicrophoneName = selectedDevice?.name
        self.recordingStartedAt = self.now()
        if self.config.sounds { self.playSound(.start) }

        self.state = .recording
        self.publishSnapshot(
          DictationSnapshot(
            state: .recording,
            elapsedSeconds: 0,
            level: 0,
            bars: Array(repeating: 0, count: DictationSnapshot.barCount),
            microphoneName: self.activeMicrophoneName))

        // Recording-scoped 20 Hz UI meter tick on the shared clock; unregistered
        // the moment recording stops or cancels.
        self.scheduler.register(
          Self.meterPollClientID,
          everyMs: Self.meterIntervalMs,
          priority: .normal,
          on: .main
        ) { [weak self] in
          self?.meterTick()
        }

        FlashLog.info(
          "[dictation] start mic=\(selectedDevice?.name ?? "system-default") "
            + "command_line=\(self.wasCommandLineOpenAtStart)")
      }
    }
  }

  private func recordAudioSamples(_ samples: [Float]) {
    let metrics = VoiceAudioDSP.speechFrameMetrics(samples)
    meterLock.withLock { meter in
      meter.ingest(metrics)
    }
  }

  /// Driven by `PollScheduler` at 20 Hz while recording (and callable directly
  /// by unit tests to verify deterministic perceptual meter smoothing).
  func meterTick() {
    guard state == .recording else { return }
    let reading = meterLock.withLock { meter in
      meter.stepTick(dt: Float(Self.meterIntervalMs) / 1_000.0)
    }
    publishSnapshot(
      DictationSnapshot(
        state: .recording,
        elapsedSeconds: max(0, now() - recordingStartedAt),
        level: reading.level,
        bars: reading.bars,
        animationFrame: reading.frame,
        microphoneName: activeMicrophoneName))
  }

  /// Driven by `PollScheduler` at 12.5 Hz while transcribing or enhancing
  /// (and callable directly by unit tests to advance the orbital spinner and
  /// shimmer wave deterministically).
  func spinnerTick() {
    guard state == .transcribing || state == .enhancing else {
      scheduler.unregister(Self.spinnerPollClientID)
      return
    }
    thinkingFrame &+= 1
    publishSnapshot(
      DictationSnapshot(
        state: state,
        elapsedSeconds: snapshot.elapsedSeconds,
        level: 0,
        bars: Array(repeating: 0, count: DictationSnapshot.barCount),
        animationFrame: thinkingFrame,
        microphoneName: activeMicrophoneName))
  }

  private func transitionToEnhancingIfCurrent(generation: UInt64) {
    guard sessionGeneration == generation, state == .transcribing else { return }
    state = .enhancing
    publishSnapshot(
      DictationSnapshot(
        state: .enhancing,
        elapsedSeconds: snapshot.elapsedSeconds,
        level: 0,
        bars: Array(repeating: 0, count: DictationSnapshot.barCount),
        animationFrame: thinkingFrame,
        microphoneName: activeMicrophoneName))
  }

  private func completeSession(result: VoiceTranscriptionResult, generation: UInt64) {
    guard sessionGeneration == generation else { return }
    finishTask = nil
    resetToIdle()

    let text = result.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
    FlashLog.info(
      "[dictation] finish chars=\(text.count) enhanced=\(result.enhanced) "
        + "asr_ms=\(Int(result.timings.totalASRMs.rounded())) "
        + "enhance_ms=\(Int(result.timings.enhanceMs.rounded())) "
        + "total_ms=\(Int(result.timings.totalFinishMs.rounded()))")
    guard !text.isEmpty else { return }
    onDeliverText?(text)
  }

  private func finishIfCancelled(generation: UInt64) {
    guard sessionGeneration == generation else { return }
    finishTask = nil
    resetToIdle()
  }

  private func failSession(error: Error, generation: UInt64) {
    guard sessionGeneration == generation else { return }
    finishTask = nil
    resetToIdle()
    FlashLog.error("[dictation] transcription_failed error=\(error)")
    onAlert?(
      StatusAlert(
        title: "Dictation failed",
        value: error.localizedDescription,
        style: .error))
  }

  private func resetToIdle() {
    scheduler.unregister(Self.meterPollClientID)
    scheduler.unregister(Self.spinnerPollClientID)
    state = .idle
    thinkingFrame = 0
    activeMicrophoneName = nil
    publishSnapshot(.idle)
    if pendingPipelineRebuild {
      pendingPipelineRebuild = false
      rebuildPipeline()
    }
  }

  private func rebuildPipeline() {
    pipeline = makePipeline(config)
  }

  private func publishSnapshot(_ next: DictationSnapshot) {
    snapshot = next
    onSnapshotChanged?(next)
  }

  private func presentMicrophoneDeniedAlert() {
    onAlert?(
      StatusAlert(
        title: "Microphone access required",
        value: "System Settings › Privacy & Security › Microphone",
        style: .warning))
  }

  static func playSystemSound(_ cue: DictationSound) {
    guard NSClassFromString("XCTestCase") == nil else { return }
    let name: NSSound.Name = cue == .start ? NSSound.Name("Tink") : NSSound.Name("Pop")
    guard let sound = NSSound(named: name)?.copy() as? NSSound else { return }
    sound.volume = 0.35
    sound.play()
  }
}

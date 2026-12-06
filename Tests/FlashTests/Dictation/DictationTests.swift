import AppKit
import CoreAudio
import CoreText
import FlashCore
import FlashProviders
import Foundation
import XCTest
import os

@testable import flash

final class DictationTests: XCTestCase {
  // MARK: - Test Doubles

  private final class FakeVAD: VADProvider, @unchecked Sendable {
    let id = "fake_vad"
    let locality: ExecutionLocality = .local
    let probability: Float
    private(set) var prewarmCount = 0

    init(probability: Float = 0.9) {
      self.probability = probability
    }

    func healthCheck() async -> ProviderHealth {
      ProviderHealth(available: true, locality: .local, detail: "fake vad ready")
    }

    func prewarm() async throws {
      prewarmCount += 1
    }

    func reset() {}

    func speechProbability(for samples: [Float]) throws -> Float {
      probability
    }
  }

  private final class FakeSTT: STTProvider, @unchecked Sendable {
    let id = "fake_stt"
    let locality: ExecutionLocality = .local
    let transcript: String
    private(set) var prewarmCount = 0

    init(transcript: String) {
      self.transcript = transcript
    }

    func healthCheck() async -> ProviderHealth {
      ProviderHealth(available: true, locality: .local, detail: "fake stt ready")
    }

    func prewarm() async throws {
      prewarmCount += 1
    }

    func transcribe(samples: [Float], sampleRate: Int) async throws -> STTResult {
      STTResult(
        text: transcript, tokenCount: transcript.split(separator: " ").count, durationMs: 12)
    }
  }

  private final class FakePostProcessor: DictationPostProcessor, @unchecked Sendable {
    let transform: @Sendable (String) -> String
    let gate: (@Sendable () async -> Void)?

    init(
      transform: @escaping @Sendable (String) -> String = { $0 },
      gate: (@Sendable () async -> Void)? = nil
    ) {
      self.transform = transform
      self.gate = gate
    }

    func prewarm() async {}

    func polish(raw: String, vocabulary: [String], timeoutMs: Int) async -> TranscriptPolishResult {
      if let gate { await gate() }
      return TranscriptPolishResult(
        text: transform(raw), wasEnhanced: true, fallbackReason: nil, durationMs: 25)
    }

    func checkLLMStatus() async -> LLMServiceStatus? {
      LLMServiceStatus(
        reachable: true, modelAvailable: true, endpoint: "http://127.0.0.1:11434",
        model: "ministral-3:8b")
    }
  }

  private final class FakeAudioCapture: DictationAudioCapturing, @unchecked Sendable {
    private struct State {
      var capturing = false
      var startCount = 0
      var stopCount = 0
      var boundDevice: AudioInputDeviceDescriptor?
      var callback: (@Sendable ([Float]) -> Void)?
      var startError: Error?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var isCapturing: Bool { lock.withLock(\.capturing) }
    var startCount: Int { lock.withLock(\.startCount) }
    var stopCount: Int { lock.withLock(\.stopCount) }
    var boundDevice: AudioInputDeviceDescriptor? { lock.withLock(\.boundDevice) }

    func setStartError(_ error: Error?) {
      lock.withLock { $0.startError = error }
    }

    func start(
      device: AudioInputDeviceDescriptor?,
      onSamples: @escaping @Sendable ([Float]) -> Void
    ) throws {
      try lock.withLock { state in
        if let error = state.startError { throw error }
        state.capturing = true
        state.startCount += 1
        state.boundDevice = device
        state.callback = onSamples
      }
    }

    func stop() {
      lock.withLock { state in
        guard state.capturing else { return }
        state.capturing = false
        state.stopCount += 1
        state.callback = nil
      }
    }

    func emitSamples(_ samples: [Float]) {
      let cb = lock.withLock { $0.capturing ? $0.callback : nil }
      cb?(samples)
    }
  }

  private final class FakeMicAuth: DictationMicrophoneAuthorizing, @unchecked Sendable {
    private let lock:
      OSAllocatedUnfairLock<
        (
          status: DictationMicrophoneAuthorization,
          grantOnRequest: Bool,
          requestCount: Int
        )
      >

    init(status: DictationMicrophoneAuthorization, grantOnRequest: Bool = true) {
      self.lock = OSAllocatedUnfairLock(initialState: (status, grantOnRequest, 0))
    }

    var requestCount: Int { lock.withLock(\.requestCount) }

    func authorizationStatus() -> DictationMicrophoneAuthorization {
      lock.withLock(\.status)
    }

    func requestAccess(completion: @escaping @Sendable (Bool) -> Void) {
      let granted = lock.withLock { state -> Bool in
        state.requestCount += 1
        if state.grantOnRequest { state.status = .authorized }
        return state.grantOnRequest
      }
      completion(granted)
    }
  }

  private final class RecordingOverlayCoordinator: OverlayCoordinator {
    var lastFocusedApplicationPID: pid_t? = nil
    var cancelCommandLineCalls = 0
    var cancelDictationResult = false
    var cancelDictationCalls = 0
    var updatedLines: [(text: String, cursor: Int, reset: Bool)] = []

    func overlayDidCancel() {}
    func overlayDidCancelByPointer(_ intent: OverlayPointerIntent) {}
    func overlayDidCommit(prefix: String, clickModifiers: ClickModifiers) {}
    func overlayDidPointer(_ command: PointerModeCommand) {}
    func overlayDidSearch(_ command: HintSearchCommand, clickModifiers: ClickModifiers) {}
    func overlayDidBigram(_ command: HintBigramCommand) {}
    func overlayDidGrid(_ command: MouseGridKeyCommand) {}
    func overlayDidConfirm(accepted: Bool) {}
    func overlayDidUpdatePrefix(_ prefix: String) {}
    func overlayDidHandleNormalMode(_ action: MappingCommand?, repeatCount: Int) {}
    func handleLeaderHoldKeyDown(_ event: NSEvent) -> Bool { false }
    func handleLeaderKeyUp(_ event: NSEvent) -> Bool { false }
    func overlayDidHandleMapping(_ event: NSEvent) -> Bool { false }
    func overlayDidCancelCommandLine() { cancelCommandLineCalls += 1 }
    func overlayDidCancelDictationIfRecording() -> Bool {
      cancelDictationCalls += 1
      return cancelDictationResult
    }
    func overlayDidUpdateCommandLine(_ command: String, cursorIndex: Int, resetSelection: Bool) {
      updatedLines.append((command, cursorIndex, resetSelection))
    }
    func overlayDidMoveCommandLineSelection(_ delta: Int) -> Bool { false }
    func overlayDidInsertCommandLineSelection() -> Bool { false }
    func overlayDidSubmitCommandLine(_ command: String) {}
    func overlayDidForceSubmitCommandLineSelection() {}
    func overlayExpandFlashlightAlias(
      _ text: String, cursorIndex: Int
    ) -> (text: String, cursorIndex: Int)? { nil }
  }

  private static func readyValidation(modelDir: String = "/tmp/models")
    -> VoiceModelPaths.ValidationReport
  {
    VoiceModelPaths.ValidationReport(
      rootDirectory: URL(fileURLWithPath: modelDir, isDirectory: true),
      missingRequiredFiles: [],
      missingOptionalFiles: [])
  }

  private static func missingModelsValidation(modelDir: String = "/tmp/missing-models")
    -> VoiceModelPaths.ValidationReport
  {
    VoiceModelPaths.ValidationReport(
      rootDirectory: URL(fileURLWithPath: modelDir, isDirectory: true),
      missingRequiredFiles: ["parakeet-ultra/Encoder.mlmodelc"],
      missingOptionalFiles: [])
  }

  private static func makeSpeechSamples(amplitude: Float = 0.25, count: Int = 8_192) -> [Float] {
    (0..<count).map { idx in
      amplitude * sinf(2 * Float.pi * 440 * Float(idx) / 16_000)
    }
  }

  // MARK: - 1. CoreAudio Priority Microphone Matching

  func testPriorityMicrophoneMatchesUIDModelUIDNameAndSkipsDisconnected() {
    let macbook = AudioInputDeviceDescriptor(
      deviceID: 10,
      uid: "BuiltInMicrophoneDevice",
      modelUID: "MacBookProMicModel",
      name: "MacBook Pro Microphone",
      isDefault: true)
    let studioDisplay = AudioInputDeviceDescriptor(
      deviceID: 20,
      uid: "AppleUSBAudioEngine:StudioDisplay",
      modelUID: "StudioDisplayModelUID",
      name: "Studio Display Microphone",
      isDefault: false)
    let shure = AudioInputDeviceDescriptor(
      deviceID: 30,
      uid: "Shure-MV7-Serial-42",
      modelUID: "ShureMV7Model",
      name: "Shure MV7",
      isDefault: false)

    let connected = [macbook, studioDisplay, shure]

    // Priority order skips disconnected Sennheiser and selects Shure MV7 by case-insensitive name.
    let byName = CoreAudioDevices.resolvePreferredInputDevice(
      priority: [
        "Sennheiser Profile",
        "shure mv7",
        "Studio Display Microphone",
        "MacBook Pro Microphone",
      ],
      in: connected)
    XCTAssertEqual(byName, shure)

    // Exact UID match wins first in priority list.
    let byUID = CoreAudioDevices.resolvePreferredInputDevice(
      priority: ["AppleUSBAudioEngine:StudioDisplay", "Shure MV7"],
      in: connected)
    XCTAssertEqual(byUID, studioDisplay)

    // Exact modelUID match works when neither UID nor name matches.
    let byModel = CoreAudioDevices.resolvePreferredInputDevice(
      priority: ["DisconnectedModel", "StudioDisplayModelUID", "Shure MV7"],
      in: connected)
    XCTAssertEqual(byModel, studioDisplay)

    // Disconnected list falls back to system default input without mutating anything.
    let fallback = CoreAudioDevices.resolvePreferredInputDevice(
      priority: ["Sennheiser Profile", "Elgato Wave:3"],
      in: connected)
    XCTAssertEqual(fallback, macbook)

    // Empty priority list falls back to system default input.
    let emptyPriority = CoreAudioDevices.resolvePreferredInputDevice(priority: [], in: connected)
    XCTAssertEqual(emptyPriority, macbook)

    // No connected input devices returns nil.
    XCTAssertNil(CoreAudioDevices.resolvePreferredInputDevice(priority: ["Shure MV7"], in: []))
  }

  // MARK: - 2. DictationController State Machine & Guards

  func testStartWhenDisabledShowsConfigAlertAndNeverTouchesMicrophone() {
    var cfg = Config.Dictation()
    cfg.enabled = false
    let capture = FakeAudioCapture()
    let auth = FakeMicAuth(status: .notDetermined)
    var alerts: [StatusAlert] = []

    let controller = DictationController(
      config: cfg,
      pipeline: DictationPipeline(
        config: cfg.pipelineConfig,
        vad: FakeVAD(),
        stt: FakeSTT(transcript: "hello"),
        postProcessor: FakePostProcessor()),
      audioCapture: capture,
      microphoneAuth: auth,
      validateModels: { _ in Self.readyValidation() },
      playSound: { _ in })
    controller.onAlert = { alerts.append($0) }

    controller.toggle()

    XCTAssertEqual(controller.state, .idle)
    XCTAssertEqual(capture.startCount, 0)
    XCTAssertEqual(auth.requestCount, 0)
    XCTAssertEqual(alerts.count, 1)
    XCTAssertTrue(alerts[0].value?.contains("enabled = true") == true)
    controller.shutdown()
  }

  func testStartWhenMicrophoneDeniedShowsSettingsAlert() {
    var cfg = Config.Dictation()
    cfg.enabled = true
    let capture = FakeAudioCapture()
    let auth = FakeMicAuth(status: .denied)
    var alerts: [StatusAlert] = []

    let controller = DictationController(
      config: cfg,
      pipeline: DictationPipeline(
        config: cfg.pipelineConfig,
        vad: FakeVAD(),
        stt: FakeSTT(transcript: "hello"),
        postProcessor: FakePostProcessor()),
      audioCapture: capture,
      microphoneAuth: auth,
      validateModels: { _ in Self.readyValidation() },
      playSound: { _ in })
    controller.onAlert = { alerts.append($0) }

    controller.start()

    XCTAssertEqual(controller.state, .idle)
    XCTAssertEqual(capture.startCount, 0)
    XCTAssertEqual(alerts.count, 1)
    XCTAssertTrue(alerts[0].value?.contains("Microphone") == true)
    controller.shutdown()
  }

  func testStartWhenModelsMissingShowsModelDirAlertWithoutHanging() {
    var cfg = Config.Dictation()
    cfg.enabled = true
    cfg.modelDir = "/tmp/my-custom-models"
    let capture = FakeAudioCapture()
    let auth = FakeMicAuth(status: .authorized)
    var alerts: [StatusAlert] = []

    let controller = DictationController(
      config: cfg,
      pipeline: DictationPipeline(
        config: cfg.pipelineConfig,
        vad: FakeVAD(),
        stt: FakeSTT(transcript: "hello"),
        postProcessor: FakePostProcessor()),
      audioCapture: capture,
      microphoneAuth: auth,
      validateModels: { _ in Self.missingModelsValidation(modelDir: cfg.modelDir) },
      playSound: { _ in })
    controller.onAlert = { alerts.append($0) }

    controller.start()

    XCTAssertEqual(controller.state, .idle)
    XCTAssertEqual(capture.startCount, 0)
    XCTAssertEqual(alerts.count, 1)
    XCTAssertEqual(alerts[0].value, "/tmp/my-custom-models")
    controller.shutdown()
  }

  func testStartRequestsMicrophoneAccessOnlyOnDemandWhenNotDetermined() {
    var cfg = Config.Dictation()
    cfg.enabled = true
    let capture = FakeAudioCapture()
    let auth = FakeMicAuth(status: .notDetermined, grantOnRequest: true)

    let controller = DictationController(
      config: cfg,
      pipeline: DictationPipeline(
        config: cfg.pipelineConfig,
        vad: FakeVAD(),
        stt: FakeSTT(transcript: "hello"),
        postProcessor: FakePostProcessor()),
      audioCapture: capture,
      microphoneAuth: auth,
      validateModels: { _ in Self.readyValidation() },
      playSound: { _ in })

    XCTAssertEqual(auth.requestCount, 0, "launching controller must never prompt for mic")

    let started = expectation(description: "entered recording after mic granted")
    controller.onSnapshotChanged = { snap in
      if snap.state == .recording { started.fulfill() }
    }

    controller.start()
    wait(for: [started], timeout: 2.0)

    XCTAssertEqual(auth.requestCount, 1)
    XCTAssertEqual(controller.state, .recording)
    XCTAssertTrue(capture.isCapturing)
    controller.cancel()
    XCTAssertFalse(capture.isCapturing)
    controller.shutdown()
  }

  func testToggleStartStopTransitionsThroughTranscribingEnhancingAndDeliversText() {
    var cfg = Config.Dictation()
    cfg.enabled = true
    cfg.enhance = true
    cfg.sounds = true
    let capture = FakeAudioCapture()
    let auth = FakeMicAuth(status: .authorized)
    let scheduler = PollScheduler()
    var sounds: [DictationSound] = []
    var states: [DictationState] = []
    var delivered: [String] = []
    var fakeTime: TimeInterval = 100.0
    let shure = AudioInputDeviceDescriptor(
      deviceID: 77, uid: "shure-uid", modelUID: "shure-model", name: "Shure MV7", isDefault: false)

    let deliveredExpectation = expectation(description: "transcript delivered")
    let pipeline = DictationPipeline(
      config: cfg.pipelineConfig,
      vad: FakeVAD(probability: 0.95),
      stt: FakeSTT(transcript: "bonjour le monde"),
      postProcessor: FakePostProcessor(transform: { _ in "Bonjour le monde." }))

    let controller = DictationController(
      config: cfg,
      pipeline: pipeline,
      audioCapture: capture,
      microphoneAuth: auth,
      resolveInputDevice: { _ in shure },
      validateModels: { _ in Self.readyValidation() },
      playSound: { sounds.append($0) },
      scheduler: scheduler,
      now: { fakeTime })

    let recordingExpectation = expectation(description: "entered recording off-main")
    var notifiedRecording = false
    controller.onSnapshotChanged = { snap in
      if states.last != snap.state {
        states.append(snap.state)
      }
      if snap.state == .recording, !notifiedRecording {
        notifiedRecording = true
        recordingExpectation.fulfill()
      }
    }
    controller.onDeliverText = { text in
      delivered.append(text)
      deliveredExpectation.fulfill()
    }

    controller.toggle()
    wait(for: [recordingExpectation], timeout: 2.0)
    XCTAssertEqual(controller.state, .recording)
    XCTAssertEqual(capture.boundDevice, shure)
    XCTAssertEqual(sounds, [.start])

    // Emit speech samples and step meter tick to verify smoothing and elapsed time.
    capture.emitSamples(Self.makeSpeechSamples(amplitude: 0.35))
    fakeTime = 104.2
    controller.meterTick()
    XCTAssertGreaterThan(controller.snapshot.level, 0.1)
    XCTAssertEqual(controller.snapshot.elapsedSeconds, 4.2, accuracy: 0.01)
    XCTAssertEqual(controller.snapshot.microphoneName, "Shure MV7")

    // Stop immediately releases mic and transitions to transcribing -> enhancing -> idle.
    controller.toggle()
    XCTAssertFalse(capture.isCapturing, "mic must stop immediately on stop()")
    XCTAssertEqual(capture.stopCount, 1)
    XCTAssertEqual(sounds, [.start, .stop])
    XCTAssertEqual(controller.state, .transcribing)

    // Toggle while processing is ignored.
    controller.toggle()
    XCTAssertEqual(capture.startCount, 1)

    wait(for: [deliveredExpectation], timeout: 2.0)

    XCTAssertEqual(controller.state, .idle)
    XCTAssertEqual(delivered, ["Bonjour le monde."])
    XCTAssertEqual(states, [.recording, .transcribing, .enhancing, .idle])

    let pollDone = expectation(description: "poll ids checked")
    scheduler.registeredIDs { ids in
      XCTAssertFalse(ids.contains(DictationController.meterPollClientID))
      pollDone.fulfill()
    }
    wait(for: [pollDone], timeout: 1.0)
    controller.shutdown()
  }

  func testPureSilenceDoesNotDeliverText() {
    var cfg = Config.Dictation()
    cfg.enabled = true
    cfg.enhance = false
    let capture = FakeAudioCapture()
    let auth = FakeMicAuth(status: .authorized)
    var delivered: [String] = []
    let idleAgain = expectation(description: "returned to idle")

    let pipeline = DictationPipeline(
      config: cfg.pipelineConfig,
      vad: FakeVAD(probability: 0.05),
      stt: FakeSTT(transcript: ""),
      postProcessor: FakePostProcessor())

    let controller = DictationController(
      config: cfg,
      pipeline: pipeline,
      audioCapture: capture,
      microphoneAuth: auth,
      validateModels: { _ in Self.readyValidation() },
      playSound: { _ in })

    var sawTranscribing = false
    let recordingReady = expectation(description: "entered recording")
    controller.onSnapshotChanged = { snap in
      if snap.state == .recording { recordingReady.fulfill() }
      if snap.state == .transcribing { sawTranscribing = true }
      if sawTranscribing, snap.state == .idle { idleAgain.fulfill() }
    }
    controller.onDeliverText = { delivered.append($0) }

    controller.start()
    wait(for: [recordingReady], timeout: 2.0)
    capture.emitSamples([Float](repeating: 0, count: 4_096))
    controller.stop()

    wait(for: [idleAgain], timeout: 2.0)
    XCTAssertEqual(controller.state, .idle)
    XCTAssertTrue(delivered.isEmpty, "pure silence must never paste")
    controller.shutdown()
  }

  func testCancelAndEscapeCancelStopMicAndNeverPaste() {
    var cfg = Config.Dictation()
    cfg.enabled = true
    let capture = FakeAudioCapture()
    let auth = FakeMicAuth(status: .authorized)
    var delivered: [String] = []

    let pipeline = DictationPipeline(
      config: cfg.pipelineConfig,
      vad: FakeVAD(probability: 0.9),
      stt: FakeSTT(transcript: "should never paste"),
      postProcessor: FakePostProcessor())

    let controller = DictationController(
      config: cfg,
      pipeline: pipeline,
      audioCapture: capture,
      microphoneAuth: auth,
      validateModels: { _ in Self.readyValidation() },
      playSound: { _ in })
    let recordingReady = expectation(description: "entered recording")
    controller.onSnapshotChanged = { snap in
      if snap.state == .recording { recordingReady.fulfill() }
    }
    controller.onDeliverText = { delivered.append($0) }

    XCTAssertFalse(controller.cancelRecordingIfActive(), "no-op while idle")

    controller.start()
    wait(for: [recordingReady], timeout: 2.0)
    capture.emitSamples(Self.makeSpeechSamples())
    XCTAssertEqual(controller.state, .recording)

    // Escape cancellation while recording.
    XCTAssertTrue(controller.cancelRecordingIfActive())
    XCTAssertEqual(controller.state, .idle)
    XCTAssertFalse(capture.isCapturing)
    XCTAssertFalse(pipeline.isSessionActive)
    XCTAssertTrue(delivered.isEmpty)
    controller.shutdown()
  }

  /// Regression test: a wedged CoreAudio startup must never block the main
  /// thread, must time out cleanly via `PollDeadline`, and must immediately
  /// stop the capture if the blocked call eventually returns.
  func testHungAudioCaptureStartNeverFreezesMainAndTimesOutCleanly() {
    final class BlockingAudioCapture: DictationAudioCapturing, @unchecked Sendable {
      let gate = DispatchSemaphore(value: 0)
      let started = DispatchSemaphore(value: 0)
      var onStop: (@Sendable () -> Void)?
      private let flag = OSAllocatedUnfairLock(initialState: false)
      var isCapturing: Bool { flag.withLock { $0 } }

      func start(
        device: AudioInputDeviceDescriptor?,
        onSamples: @escaping @Sendable ([Float]) -> Void
      ) throws {
        started.signal()
        gate.wait()
        flag.withLock { $0 = true }
      }

      func stop() {
        flag.withLock { $0 = false }
        onStop?()
      }
    }

    var cfg = Config.Dictation()
    cfg.enabled = true
    let capture = BlockingAudioCapture()
    let stoppedExpectation = expectation(description: "stale capture stopped after timeout")
    capture.onStop = { stoppedExpectation.fulfill() }
    let auth = FakeMicAuth(status: .authorized)
    let scheduler = PollScheduler()
    let timedOut = expectation(description: "startup timeout alert posted")
    var alerts: [StatusAlert] = []

    let controller = DictationController(
      config: cfg,
      pipeline: DictationPipeline(
        config: cfg.pipelineConfig,
        vad: FakeVAD(),
        stt: FakeSTT(transcript: "never"),
        postProcessor: FakePostProcessor()),
      audioCapture: capture,
      microphoneAuth: auth,
      validateModels: { _ in Self.readyValidation() },
      playSound: { _ in },
      scheduler: scheduler,
      startTimeoutMs: 120)
    controller.onAlert = { alert in
      alerts.append(alert)
      timedOut.fulfill()
    }

    let t0 = DispatchTime.now()
    controller.toggle()
    let mainElapsedMs =
      Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000.0
    XCTAssertLessThan(mainElapsedMs, 50.0, "start() must never block main on CoreAudio")
    XCTAssertEqual(capture.started.wait(timeout: .now() + 1.0), .success)

    wait(for: [timedOut], timeout: 2.0)
    XCTAssertEqual(controller.state, .idle)
    XCTAssertEqual(alerts.count, 1)
    XCTAssertEqual(alerts[0].title, "Dictation could not start")
    XCTAssertTrue(alerts[0].value?.contains("timed out") == true)

    // Unblock the wedged CoreAudio call: controller must reject the stale
    // generation and immediately stop the capture so the mic is not left open.
    capture.gate.signal()
    wait(for: [stoppedExpectation], timeout: 2.0)
    XCTAssertFalse(capture.isCapturing)
    capture.onStop = nil
    controller.shutdown()
  }

  func testKeyboardCaptureTapCancelsDictationOnBareEscapeOutsideCommandLine() {
    // NORMAL mode + recording -> Escape cancels dictation.
    XCTAssertEqual(
      KeyboardCaptureTap.decide(
        isTerminal: false, flashMode: .normal, inputMode: .normal,
        aboutWindowVisible: false, aboutWindowOwnsKeyboard: false,
        nativeSurfaceSuspended: false, isModifiedChord: false,
        isBareEscape: true, dictationRecording: true),
      .cancelDictation)

    // INSERT mode + recording -> Escape cancels dictation.
    XCTAssertEqual(
      KeyboardCaptureTap.decide(
        isTerminal: false, flashMode: .insert, inputMode: .passive,
        aboutWindowVisible: false, aboutWindowOwnsKeyboard: false,
        nativeSurfaceSuspended: false, isModifiedChord: false,
        isBareEscape: true, dictationRecording: true),
      .cancelDictation)

    // Command line / Flashlight open + recording -> tap passes Escape to command line
    // so command line cancels dictation without closing Flashlight.
    XCTAssertEqual(
      KeyboardCaptureTap.decide(
        isTerminal: false, flashMode: .normal, inputMode: .commandLine,
        aboutWindowVisible: false, aboutWindowOwnsKeyboard: false,
        nativeSurfaceSuspended: false, isModifiedChord: false,
        isBareEscape: true, dictationRecording: true),
      .pass)
  }

  // MARK: - 3. Smart Delivery (Flashlight Command Cursor vs External Pasteboard)

  func testInsertTextAtCommandCursorFlattensNewlinesAndKeepsFlashlightOpen() {
    let overlay = OverlayPanel()
    let coordinator = RecordingOverlayCoordinator()
    overlay.coordinator = coordinator
    defer {
      overlay.hideDictationPill()
      overlay.hide(renderPersistent: false)
      overlay.orderOut(nil)
    }

    overlay.inputMode = .commandLine
    overlay.displayCommandLine(":flashlight ")
    XCTAssertTrue(overlay.commandPromptVisible)

    let inserted = overlay.insertTextAtCommandCursor("Safari\nsettings")
    XCTAssertTrue(inserted)
    XCTAssertTrue(overlay.commandPromptVisible, "Flashlight must stay open")
    XCTAssertEqual(overlay.commandLineText, ":flashlight Safari settings")
    XCTAssertEqual(overlay.commandLineCursorIndex, ":flashlight Safari settings".count)
    XCTAssertEqual(coordinator.updatedLines.last?.text, ":flashlight Safari settings")
    XCTAssertEqual(coordinator.cancelCommandLineCalls, 0)

    // Mid-line insertion respects explicit cursor position.
    overlay.displayCommandLine(":open foo", cursorIndex: 6)
    XCTAssertTrue(overlay.insertTextAtCommandCursor("bar "))
    XCTAssertEqual(overlay.commandLineText, ":open bar foo")
    XCTAssertEqual(overlay.commandLineCursorIndex, 10)

    // Escape while recording cancels dictation without dismissing Flashlight.
    coordinator.cancelDictationResult = true
    let textView = NSTextView()
    let handled = overlay.control(
      overlay.commandTextField,
      textView: textView,
      doCommandBy: #selector(NSResponder.cancelOperation(_:)))
    XCTAssertTrue(handled)
    XCTAssertEqual(coordinator.cancelDictationCalls, 1)
    XCTAssertEqual(coordinator.cancelCommandLineCalls, 0)
    XCTAssertTrue(overlay.commandPromptVisible)

    // Once idle, Escape dismisses Flashlight normally.
    coordinator.cancelDictationResult = false
    let handledAfterIdle = overlay.control(
      overlay.commandTextField,
      textView: textView,
      doCommandBy: #selector(NSResponder.cancelOperation(_:)))
    XCTAssertTrue(handledAfterIdle)
    XCTAssertEqual(coordinator.cancelCommandLineCalls, 1)
  }

  func testDeliverDictationTextRoutesToCommandLineOrPasteboard() {
    let delegate = AppDelegate()
    let overlay = OverlayPanel()
    let coordinator = RecordingOverlayCoordinator()
    overlay.coordinator = coordinator
    delegate.overlay = overlay
    defer {
      overlay.hideDictationPill()
      overlay.hide(renderPersistent: false)
      overlay.orderOut(nil)
    }

    // 1. Open Flashlight / command line -> inserts directly without touching pasteboard.
    overlay.inputMode = .commandLine
    overlay.displayCommandLine(":flashlight ")
    let beforeCount = NSPasteboard.general.changeCount
    delegate.deliverDictationText("hello world")
    XCTAssertEqual(overlay.commandLineText, ":flashlight hello world")
    XCTAssertEqual(
      NSPasteboard.general.changeCount, beforeCount,
      "command-line insertion must not touch the system pasteboard")

    // 2. Closed command line -> borrows pasteboard with TransientType.
    overlay.hide(renderPersistent: false)
    XCTAssertFalse(overlay.commandPromptVisible)
    let saved = PasteboardSnapshot.capture(NSPasteboard.general)
    defer { _ = saved.restore(to: NSPasteboard.general) }

    let giveBack = delegate.borrowPasteboard(for: "dictated external text")
    XCTAssertNotNil(giveBack)
    XCTAssertEqual(NSPasteboard.general.string(forType: .string), "dictated external text")
    XCTAssertNotNil(
      NSPasteboard.general.pasteboardItems?.first?.data(forType: PasteboardSnapshot.transientType),
      "lent dictation text must carry org.nspasteboard.TransientType")
  }

  // MARK: - 4. Status Bar Tokens & Overlay Dictation Pill

  func testStatusBarRendersDictationTokensAndFormatsStates() {
    let recording = DictationSnapshot(
      state: .recording,
      elapsedSeconds: 4.9,
      level: 0.7,
      bars: [0.1, 0.25, 0.55, 0.90, 0.65, 0.35, 0.15],
      microphoneName: "Shure MV7")
    let recordingText = DictationStatusFormatter.statusText(for: recording)
    XCTAssertTrue(recordingText.hasPrefix("● 0:04 "), recordingText)
    XCTAssertEqual(recordingText.count, "● 0:04 ▁▂▃▄▅▆▇".count)
    XCTAssertEqual(DictationStatusFormatter.statusState(for: .recording), "recording")
    XCTAssertEqual(
      DictationStatusFormatter.statusText(
        for: DictationSnapshot(
          state: .transcribing, elapsedSeconds: 4, level: 0, bars: [], animationFrame: 0,
          microphoneName: nil)),
      "⠋ Transcribing")
    XCTAssertEqual(
      DictationStatusFormatter.statusText(
        for: DictationSnapshot(
          state: .enhancing, elapsedSeconds: 4, level: 0, bars: [], animationFrame: 0,
          microphoneName: nil)),
      "⣾ Enhancing")
    XCTAssertEqual(
      DictationStatusFormatter.statusText(
        for: DictationSnapshot(
          state: .enhancing, elapsedSeconds: 4, level: 0, bars: [], animationFrame: 1,
          microphoneName: nil)),
      "⣽ Enhancing")
    XCTAssertEqual(DictationStatusFormatter.statusState(for: .enhancing), "enhancing")
    XCTAssertEqual(DictationStatusFormatter.statusText(for: .idle), "")
    XCTAssertEqual(DictationStatusFormatter.statusState(for: .idle), "")

    // ConfigLoader accepts templates referencing #{flash.dictation} & #{flash.dictation_state}.
    let cfg = ConfigLoader.parse(
      """
      [statusbar]
      template = "#[align=left]#{flash.mode}#[align=right]#{?flash.dictation,#[fg=red]#{flash.dictation} (#{flash.dictation_state}),idle}"
      """)
    XCTAssertEqual(cfg.loadingDiagnostics, [])

    var ctx = FlashStatusBarContext(modeLabel: "NORMAL")
    ctx.dictation = recordingText
    ctx.dictationState = "recording"
    let activeModel = FlashStatusBarTemplateEngine.render(
      template: cfg.statusBar.template, context: ctx)
    let activePlain = activeModel.rightDocument.map(\.text).joined()
    XCTAssertTrue(activePlain.contains(recordingText), activePlain)
    XCTAssertTrue(activePlain.contains("(recording)"), activePlain)

    ctx.dictation = ""
    ctx.dictationState = ""
    let idleModel = FlashStatusBarTemplateEngine.render(
      template: cfg.statusBar.template, context: ctx)
    let idlePlain = idleModel.rightDocument.map(\.text).joined()
    XCTAssertTrue(idlePlain.contains("idle"), idlePlain)
  }

  func testOverlayDictationPillShowsSuppressesAndHidesCleanly() {
    let overlay = OverlayPanel()
    defer {
      overlay.hideDictationPill()
      overlay.orderOut(nil)
    }

    XCTAssertFalse(overlay.dictationPillVisible)
    XCTAssertEqual(overlay.dictationBarLayers.count, DictationSnapshot.barCount)

    let recording = DictationSnapshot(
      state: .recording,
      elapsedSeconds: 12,
      level: 0.6,
      bars: [0.1, 0.2, 0.5, 0.8, 0.6, 0.4, 0.2],
      microphoneName: "Shure MV7")
    overlay.updateDictationPill(recording, suppressedByStatusBar: false)
    XCTAssertTrue(overlay.dictationPillVisible)
    XCTAssertEqual(overlay.dictationLabelLayer.string as? String, "0:12")
    XCTAssertTrue(overlay.dictationBarLayers.allSatisfy { !$0.isHidden })

    let enhancing = DictationSnapshot(
      state: .enhancing,
      elapsedSeconds: 12,
      level: 0,
      bars: Array(repeating: 0, count: 7),
      animationFrame: 2,
      microphoneName: "Shure MV7")
    overlay.updateDictationPill(enhancing, suppressedByStatusBar: false)
    XCTAssertTrue(overlay.dictationPillVisible)
    XCTAssertEqual(overlay.dictationLabelLayer.string as? String, "⣻ Enhancing")
    XCTAssertTrue(overlay.dictationBarLayers.allSatisfy(\.isHidden))

    // Suppressed when status bar already displays #{flash.dictation}.
    overlay.updateDictationPill(recording, suppressedByStatusBar: true)
    XCTAssertFalse(overlay.dictationPillVisible)

    // Idle hides and orders out.
    overlay.updateDictationPill(recording, suppressedByStatusBar: false)
    XCTAssertTrue(overlay.dictationPillVisible)
    overlay.updateDictationPill(.idle, suppressedByStatusBar: false)
    XCTAssertFalse(overlay.dictationPillVisible)
  }

  func testDictationReplacesModePillTextWhilePreservingModeColor() throws {
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let snapshot = OverlayPanel.ScreenSnapshot(
      screens: [(scale: 2, frame: screen, visibleFrame: screen, notch: nil)],
      unionFrame: screen, mainFrame: screen, mainScale: 2, mainVisibleFrame: screen,
      nativeStatusBarFallbackHeight: 26)
    let panel = OverlayPanel()
    defer {
      panel.setModeDictationText("")
      panel.setModeSurface(.initial, render: false)
      panel.hideStatusBarClickWindows()
      panel.orderOut(nil)
    }
    panel.setFrame(screen, display: false)
    let cfg = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      template = "#[align=left]#[pill]#{flash.mode}#[nopill] · #{flash.focused_app_name}"
      """)
    let model = FlashStatusBarTemplateEngine.render(
      template: cfg.statusBar.template,
      context: FlashStatusBarContext(focusedAppName: "Alacritty", modeLabel: "NORMAL"))
    panel.setStatusBarModel(model)

    func pillItem() throws -> (
      text: String, frame: CGRect, pill: StatusRunRenderer.PillDrawSpec,
      visual: ModePillDictationVisual
    ) {
      panel.configureModeBadge(panelFrame: snapshot.unionFrame, screenSnapshot: snapshot)
      let surface = panel.primaryStatusBarSurface
      let modeIndex = try XCTUnwrap(surface.visibleRuns.firstIndex { $0.segment.isModeLabel })
      let item = surface.renderedItems[modeIndex]
      return (item.style.text, item.frame, try XCTUnwrap(item.pill), item.dictationVisual)
    }

    // Idle NORMAL mode: mode text and NORMAL pill color.
    panel.setModeSurface(
      ModeSurface(label: "NORMAL", style: .normal, barVisible: true, capturesInput: false),
      render: false)
    let normalIdle = try pillItem()
    XCTAssertEqual(normalIdle.text, "NORMAL")
    XCTAssertEqual(normalIdle.visual, .none)

    // Recording while in NORMAL: text becomes the 7-bar audio equalizer,
    // preserving exact NORMAL pill color AND exact pill width (zero bar shift).
    let recordingSnapshot = DictationSnapshot(
      state: .recording, elapsedSeconds: 4, level: 0.72,
      bars: [0.15, 0.40, 0.75, 0.95, 0.68, 0.35, 0.12],
      microphoneName: "Mic")
    let readout = DictationStatusFormatter.inlineModeText(for: recordingSnapshot)
    let recordingVisual = DictationStatusFormatter.pillVisual(for: recordingSnapshot)
    XCTAssertEqual(readout.count, DictationSnapshot.barCount)
    panel.setModeDictationText(readout, visual: recordingVisual)
    let normalDictating = try pillItem()
    XCTAssertEqual(normalDictating.text, readout)
    XCTAssertEqual(normalDictating.pill, normalIdle.pill)
    XCTAssertEqual(normalDictating.visual, recordingVisual)
    XCTAssertEqual(normalDictating.frame.width, normalIdle.frame.width, accuracy: 0.01)

    // Processing while in INSERT: text becomes pure centered orbital spinner glyph,
    // adopting INSERT color while keeping exact base-mode pill width.
    let processingSnapshot = DictationSnapshot(
      state: .enhancing, elapsedSeconds: 4, level: 0,
      bars: Array(repeating: 0, count: 7), animationFrame: 3, microphoneName: "Mic")
    let processingReadout = DictationStatusFormatter.inlineModeText(for: processingSnapshot)
    let processingVisual = DictationStatusFormatter.pillVisual(for: processingSnapshot)
    XCTAssertEqual(processingReadout, "⢿")
    XCTAssertEqual(processingVisual, .loadingSpinner(phase: 3, eightDot: true))
    panel.setModeSurface(
      ModeSurface(label: "INSERT", style: .insert, barVisible: true, capturesInput: false),
      render: false)
    panel.setModeDictationText(processingReadout, visual: processingVisual)
    let insertProcessing = try pillItem()
    XCTAssertEqual(insertProcessing.text, processingReadout)
    XCTAssertNotEqual(insertProcessing.pill, normalIdle.pill)
    XCTAssertEqual(insertProcessing.visual, processingVisual)
    XCTAssertEqual(insertProcessing.frame.width, normalIdle.frame.width, accuracy: 0.01)

    // Stopping dictation restores INSERT text with the same INSERT pill color, width, and .none visual.
    panel.setModeDictationText("")
    let insertIdle = try pillItem()
    XCTAssertEqual(insertIdle.text, "INSERT")
    XCTAssertEqual(insertIdle.pill, insertProcessing.pill)
    XCTAssertEqual(insertIdle.visual, .none)
    XCTAssertEqual(insertIdle.frame.width, normalIdle.frame.width, accuracy: 0.01)
  }

  func testPerceptualAudioMeterSeparatesFrequenciesAdaptsNoiseFloorAndSmoothsBallistics() {
    func tone(frequency: Double, amplitude: Float, count: Int = 512) -> [Float] {
      (0..<count).map { index in
        amplitude * sinf(Float(2.0 * Double.pi * frequency * Double(index) / 16_000.0))
      }
    }

    // 1. Digital silence stays cleanly at 0 with finite output.
    var silentMeter = DictationAudioMeter()
    silentMeter.ingest(samples: [Float](repeating: 0, count: 512))
    let silentReading = silentMeter.stepTick()
    XCTAssertEqual(silentReading.level, 0)
    XCTAssertEqual(silentReading.bars, Array(repeating: 0, count: DictationAudioMeter.barCount))
    XCTAssertTrue(silentReading.bars.allSatisfy(\.isFinite))

    // 2. Distinct vocal frequencies peak at their corresponding center-out spectrum bars.
    var vowelMeter = DictationAudioMeter()
    vowelMeter.ingest(samples: tone(frequency: 600, amplitude: 0.30))
    let vowelReading = vowelMeter.stepTick()
    XCTAssertGreaterThan(vowelReading.level, 0.45)
    // Band 2 (453–797 Hz) sits at visual center index 3.
    let vowelPeakIndex = vowelReading.bars.enumerated().max(by: { $0.element < $1.element })?.offset
    XCTAssertEqual(
      vowelPeakIndex, 3, "600 Hz vowel F1 should peak at center bar: \(vowelReading.bars)")

    var sibilantMeter = DictationAudioMeter()
    sibilantMeter.ingest(samples: tone(frequency: 4_500, amplitude: 0.30))
    let sibilantReading = sibilantMeter.stepTick()
    // Band 6 (3.6–6.4 kHz) sits at outer edge index 6.
    let sibilantPeakIndex =
      sibilantReading.bars.enumerated().max(by: { $0.element < $1.element })?.offset
    XCTAssertEqual(
      sibilantPeakIndex, 6, "4.5 kHz sibilant should peak at outer edge: \(sibilantReading.bars)")

    // 3. Asymmetric ballistics: fast attack snaps upward; smooth release decays gracefully.
    let decay1 = vowelMeter.stepTick()
    let decay2 = vowelMeter.stepTick()
    XCTAssertLessThan(decay1.level, vowelReading.level)
    XCTAssertGreaterThan(decay1.level, vowelReading.level * 0.45)
    XCTAssertLessThan(decay2.level, decay1.level)
    for _ in 0..<25 { _ = vowelMeter.stepTick() }
    XCTAssertEqual(vowelMeter.smoothedLevel, 0, accuracy: 0.001)

    // 4. Adaptive noise floor absorbs steady ambient room hum while keeping speech crisp.
    var ambientMeter = DictationAudioMeter()
    // Steady ~-44 dBFS ambient fan tone (amplitude ~0.009).
    let ambient = tone(frequency: 200, amplitude: 0.009)
    var lastAmbient = DictationAudioMeter.Reading(level: 0, bars: [], frame: 0)
    for _ in 0..<120 {
      ambientMeter.ingest(samples: ambient)
      lastAmbient = ambientMeter.stepTick()
    }
    XCTAssertGreaterThan(ambientMeter.broadbandFloorDB, -50.0)
    XCTAssertLessThan(lastAmbient.level, 0.20, "steady room hum should settle softly near baseline")

    // Normal speech right after ambient calibration still jumps expressively.
    ambientMeter.ingest(samples: tone(frequency: 600, amplitude: 0.25))
    let speechReading = ambientMeter.stepTick()
    XCTAssertGreaterThan(speechReading.level, 0.55)
  }

  func testLoadingSpinnerRegistersOnPollSchedulerAdvancesFramesAndHoldsExactGlyphWidths() {
    // 1. Verify exact fixed CTLine width across every recording bar frame and
    //    every transcribing + enhancing centered spinner glyph in the pill's bold font.
    let pillFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
    func lineWidth(_ text: String) -> CGFloat {
      let line = CTLineCreateWithAttributedString(
        NSAttributedString(string: text, attributes: [.font: pillFont]))
      return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    let barBaseline = lineWidth("▁▁▁▁▁▁▁")
    for sampleBars in [
      [Float](repeating: 0, count: 7),
      [0.1, 0.3, 0.6, 1.0, 0.7, 0.4, 0.2],
      [Float](repeating: 1, count: 7),
    ] {
      let text = DictationStatusFormatter.inlineModeText(
        for: DictationSnapshot(
          state: .recording, elapsedSeconds: 1, level: 0.5, bars: sampleBars,
          microphoneName: "Mic"))
      XCTAssertEqual(lineWidth(text), barBaseline, accuracy: 0.01, "bar jitter for \(text)")
    }

    let spinnerBaseline = lineWidth(
      DictationStatusFormatter.inlineModeText(
        for: DictationSnapshot(
          state: .transcribing, elapsedSeconds: 1, level: 0, bars: [], animationFrame: 0,
          microphoneName: nil)))
    for state in [DictationState.transcribing, DictationState.enhancing] {
      for frame in 0..<16 {
        let text = DictationStatusFormatter.inlineModeText(
          for: DictationSnapshot(
            state: state, elapsedSeconds: 1, level: 0, bars: [], animationFrame: frame,
            microphoneName: nil))
        XCTAssertEqual(
          text.count, 1, "inline processing indicator should be a single glyph: \(text)")
        XCTAssertEqual(
          lineWidth(text), spinnerBaseline, accuracy: 0.01,
          "spinner jitter for \(state) frame \(frame): \(text)")
      }
    }

    // 2. Spinner luminance pulse stays crisp (`0.78...1.0`) across every phase
    //    and actually modulates between bright and soft beats.
    let alphas = (0..<24).map { DictationStatusFormatter.spinnerAlpha(phase: $0) }
    XCTAssertTrue(alphas.allSatisfy { $0 >= 0.779 && $0 <= 1.001 })
    XCTAssertGreaterThan((alphas.max() ?? 0) - (alphas.min() ?? 1), 0.18)

    // 3. PollScheduler registration lifecycle: meter during recording, spinner during processing,
    //    both unregistered cleanly on cancel/idle.
    var cfg = Config.Dictation()
    cfg.enabled = true
    cfg.enhance = true
    let capture = FakeAudioCapture()
    let auth = FakeMicAuth(status: .authorized)
    let scheduler = PollScheduler()
    let polisher = FakePostProcessor(gate: {
      try? await Task.sleep(nanoseconds: 5_000_000_000)
    })
    let controller = DictationController(
      config: cfg,
      pipeline: DictationPipeline(
        config: cfg.pipelineConfig,
        vad: FakeVAD(probability: 0.95),
        stt: FakeSTT(transcript: "hello world"),
        postProcessor: polisher),
      audioCapture: capture,
      microphoneAuth: auth,
      validateModels: { _ in Self.readyValidation() },
      playSound: { _ in },
      scheduler: scheduler)

    func registeredIDs() -> [String] {
      let exp = expectation(description: "registeredIDs")
      var ids: [String] = []
      scheduler.registeredIDs { result in
        ids = result
        exp.fulfill()
      }
      wait(for: [exp], timeout: 1.0)
      return ids
    }

    let started = expectation(description: "started recording")
    var sawRecording = false
    let enhancing = expectation(description: "entered enhancing")
    var sawEnhancing = false
    controller.onSnapshotChanged = { snap in
      if snap.state == .recording, !sawRecording {
        sawRecording = true
        started.fulfill()
      } else if snap.state == .enhancing, !sawEnhancing {
        sawEnhancing = true
        enhancing.fulfill()
      }
    }

    controller.start()
    wait(for: [started], timeout: 2.0)
    XCTAssertTrue(registeredIDs().contains(DictationController.meterPollClientID))
    XCTAssertFalse(registeredIDs().contains(DictationController.spinnerPollClientID))

    capture.emitSamples(Self.makeSpeechSamples(amplitude: 0.35))
    controller.stop()
    XCTAssertEqual(controller.state, .transcribing)
    XCTAssertFalse(registeredIDs().contains(DictationController.meterPollClientID))
    XCTAssertTrue(registeredIDs().contains(DictationController.spinnerPollClientID))

    let frame0 = controller.snapshot.animationFrame
    controller.spinnerTick()
    XCTAssertGreaterThan(controller.snapshot.animationFrame, frame0)

    wait(for: [enhancing], timeout: 2.0)
    XCTAssertEqual(controller.state, .enhancing)
    XCTAssertTrue(registeredIDs().contains(DictationController.spinnerPollClientID))
    let enhancingFrameBefore = controller.snapshot.animationFrame
    controller.spinnerTick()
    XCTAssertEqual(controller.snapshot.animationFrame, enhancingFrameBefore + 1)

    controller.cancel()
    XCTAssertEqual(controller.state, .idle)
    XCTAssertFalse(registeredIDs().contains(DictationController.meterPollClientID))
    XCTAssertFalse(registeredIDs().contains(DictationController.spinnerPollClientID))
    controller.shutdown()
  }

  // MARK: - 5. [dictation] Config Parsing & Commands

  func testDictationConfigParsesAndRejectsRetiredOllamaKeys() {
    let parsed = ConfigLoader.parse(
      """
      [dictation]
      enabled = true
      microphones = ["Sennheiser Profile", "Shure MV7", "MacBook Pro Microphone"]
      vocabulary = ["Flash", "CoreML", "Parakeet"]
      model_dir = "~/Models/Voice"
      enhance = true
      prewarm = false
      sounds = false

      [dictation.replacements]
      "flash light" = "Flashlight"
      "claude code" = "Claude Code"
      """)
    XCTAssertEqual(parsed.loadingDiagnostics, [])
    XCTAssertTrue(parsed.dictation.enabled)
    XCTAssertEqual(
      parsed.dictation.microphones,
      ["Sennheiser Profile", "Shure MV7", "MacBook Pro Microphone"])
    XCTAssertEqual(parsed.dictation.vocabulary, ["Flash", "CoreML", "Parakeet"])
    XCTAssertEqual(
      parsed.dictation.replacements,
      ["flash light": "Flashlight", "claude code": "Claude Code"])
    XCTAssertEqual(parsed.dictation.modelDir, "~/Models/Voice")
    XCTAssertTrue(parsed.dictation.resolvedModelDir.hasSuffix("/Models/Voice"))
    XCTAssertFalse(parsed.dictation.resolvedModelDir.hasPrefix("~"))
    XCTAssertTrue(parsed.dictation.enhance)
    XCTAssertFalse(parsed.dictation.prewarm)
    XCTAssertFalse(parsed.dictation.sounds)

    // Retired Ollama keys under [dictation] produce unknown-key diagnostics (now in [plugins.ollama]).
    let retired = ConfigLoader.parse(
      """
      [dictation]
      ollama_url = "http://127.0.0.1:11434"
      ollama_model = "ministral-3:8b"
      allow_remote = false
      """)
    XCTAssertEqual(retired.loadingDiagnostics.count, 3, "\(retired.loadingDiagnostics)")
  }

  func testDictateCommandsParseRoundTripAndRejectExtraneousArgs() {
    for action in DictationCommand.allCases {
      let parsed = URLEventHandler.parse(words: ["dictate", action.rawValue])
      XCTAssertEqual(parsed, .dictate(action))
      XCTAssertEqual(parsed?.argv, ["flash", "dictate", action.rawValue])
      XCTAssertFalse((parsed?.explanation ?? "").isEmpty)
      XCTAssertNil(
        URLEventHandler.parse(words: ["dictate", action.rawValue, "--bogus=1"]),
        "dictate \(action.rawValue) must reject unknown arguments")
    }
    XCTAssertTrue(URLEventHandler.isTopic("dictate"))
    XCTAssertEqual(URLEventHandler.topicCategories["dictate"], .modes)
  }

  // MARK: - 6. Doctor Dictation Checks

  func testDoctorReportsDictationChecksOnlyWhenEnabled() {
    let base = Doctor.Inputs(
      accessibilityTrusted: true, tapInstalled: true, secureInputEnabled: false,
      signature: .certificate("Flash Dev"), configPath: "/tmp/flash.toml",
      plugins: PluginDoctor.Report(lines: ["protocol v1; 0 plugin(s)"], issues: 0),
      hintKeys: Array("asdfghjkl"), gridKeys: Array("12345qwertasdfgzxcvb"),
      readLayout: .usANSI)

    // Disabled -> zero dictation checks.
    let disabledReport = Doctor.run(base)
    XCTAssertFalse(disabledReport.checks.contains { $0.id.hasPrefix("dictation_") })

    // Fully healthy enabled dictation.
    var healthy = base
    healthy.dictation = Doctor.DictationState(
      enabled: true,
      microphone: .authorized,
      models: Self.readyValidation(),
      asrSupportedOnOS: true,
      enhance: true,
      llmStatus: LLMServiceStatus(
        reachable: true,
        modelAvailable: true,
        endpoint: "http://127.0.0.1:11434",
        model: "ministral-3:8b"))
    let healthyReport = Doctor.run(healthy)
    XCTAssertEqual(healthyReport.issues, 0)
    XCTAssertEqual(healthyReport.warnings, 0)
    XCTAssertEqual(
      healthyReport.checks.first { $0.id == "dictation_microphone" }?.status, .ok)
    XCTAssertEqual(
      healthyReport.checks.first { $0.id == "dictation_models" }?.status, .ok)
    XCTAssertEqual(
      healthyReport.checks.first { $0.id == "dictation_llm" }?.status, .ok)

    // Denied mic + missing Parakeet models + unreachable LLM.
    var broken = base
    broken.dictation = Doctor.DictationState(
      enabled: true,
      microphone: .denied,
      models: Self.missingModelsValidation(),
      asrSupportedOnOS: true,
      enhance: true,
      llmStatus: LLMServiceStatus(
        reachable: false,
        modelAvailable: false,
        endpoint: "http://127.0.0.1:11434",
        model: "ministral-3:8b",
        detail: "Connection refused"))
    let brokenReport = Doctor.run(broken)
    XCTAssertEqual(
      brokenReport.checks.first { $0.id == "dictation_microphone" }?.status, .error)
    XCTAssertEqual(
      brokenReport.checks.first { $0.id == "dictation_models" }?.status, .error)
    XCTAssertEqual(
      brokenReport.checks.first { $0.id == "dictation_llm" }?.status, .warn)

    // enhance = false omits dictation_llm check; missing Silero VAD warns only.
    var noEnhance = base
    noEnhance.dictation = Doctor.DictationState(
      enabled: true,
      microphone: .notDetermined,
      models: VoiceModelPaths.ValidationReport(
        rootDirectory: URL(fileURLWithPath: "/tmp/models", isDirectory: true),
        missingRequiredFiles: [],
        missingOptionalFiles: ["silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc"]),
      asrSupportedOnOS: true,
      enhance: false,
      llmStatus: nil)
    let noEnhanceReport = Doctor.run(noEnhance)
    XCTAssertEqual(
      noEnhanceReport.checks.first { $0.id == "dictation_microphone" }?.status, .warn)
    XCTAssertEqual(
      noEnhanceReport.checks.first { $0.id == "dictation_models" }?.status, .warn)
    XCTAssertNil(noEnhanceReport.checks.first { $0.id == "dictation_llm" })
  }
}

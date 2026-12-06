import AppKit
import CoreGraphics
import FlashCore
import FlashProviders
import XCTest
import os

@testable import flash

final class DiscoveryOCRIntegrationTests: XCTestCase {
  private final class CountingOCRProvider: OCRProvider, Sendable {
    let id: String = "counting_mock"
    let locality: ExecutionLocality = .local
    private let spans: [OCRTextSpan]
    private let state = OSAllocatedUnfairLock<(calls: Int, lastOptions: OCROptions?)>(
      initialState: (0, nil))

    init(spans: [OCRTextSpan]) {
      self.spans = spans
    }

    var callCount: Int { state.withLock { $0.calls } }
    var lastOptions: OCROptions? { state.withLock { $0.lastOptions } }

    func healthCheck() async -> ProviderHealth {
      ProviderHealth(available: true, locality: .local, detail: "counting mock ready")
    }

    func recognize(region: OCRCaptureRegion, options: OCROptions) async throws -> [OCRTextSpan] {
      state.withLock {
        $0.calls += 1
        $0.lastOptions = options
      }
      return spans
    }
  }

  private final class StubAXSource: FlashSource, @unchecked Sendable {
    let identifier: String = "accessibility"
    let displayName: String = "accessibility"
    let priority: Int = 10
    let capabilities: FlashSourceCapabilities = [.jumpTargets]
    let readinessPolicy: FlashSourceReadinessPolicy = .continuous
    let fallsBackOnEmptyDiscovery: Bool = true
    var targets: [JumpTarget]

    init(targets: [JumpTarget]) {
      self.targets = targets
    }

    func supports(_ context: AppContext) -> Bool { true }

    func discover(in context: AppContext) throws -> [JumpTarget] {
      targets
    }
  }

  private let windowFrame = CGRect(x: 100, y: 100, width: 1200, height: 800)
  private let windowNumber: CGWindowID = 707

  private func makeContext(
    pid: pid_t = 42424,
    bundleID: String = "org.alacritty"
  ) -> AppContext {
    AppContext(
      bundleIdentifier: bundleID,
      processID: pid,
      runningApp: NSRunningApplication.current,
      frontWindowFrame: windowFrame,
      allScreensFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
      displays: [
        AppContext.Display(frame: CGRect(x: 0, y: 0, width: 2560, height: 1440), scale: 2)
      ],
      walkRoot: .focusedWindow,
      activeWindowNumber: windowNumber,
      visibleRegions: [windowFrame])
  }

  private func makeWindowEntries(pid: pid_t = 42424) -> [WindowSnapshot.Entry] {
    [
      WindowSnapshot.Entry(
        pid: pid, layer: 0, nsBounds: windowFrame, alpha: 1, windowNumber: windowNumber)
    ]
  }

  private func chromeOnlyTargets(pid: pid_t = 42424) -> [JumpTarget] {
    [
      JumpTarget(
        id: "close", frame: CGRect(x: 112, y: 874, width: 14, height: 14), role: "AXButton",
        accessibilityLabel: "Close", pid: pid, isWindowChrome: true, providerID: "accessibility"),
      JumpTarget(
        id: "min", frame: CGRect(x: 132, y: 874, width: 14, height: 14), role: "AXButton",
        accessibilityLabel: "Minimize", pid: pid, isWindowChrome: true, providerID: "accessibility"),
      JumpTarget(
        id: "zoom", frame: CGRect(x: 152, y: 874, width: 14, height: 14), role: "AXButton",
        accessibilityLabel: "Zoom", pid: pid, isWindowChrome: true, providerID: "accessibility"),
    ]
  }

  private func richAXTargets(pid: pid_t = 42424) -> [JumpTarget] {
    (0..<5).map { idx in
      JumpTarget(
        id: "ax-btn-\(idx)",
        frame: CGRect(x: CGFloat(140 + idx * 140), y: 500, width: 100, height: 32),
        role: "AXButton",
        accessibilityLabel: "Action \(idx)",
        pid: pid,
        isWindowChrome: false,
        providerID: "accessibility")
    }
  }

  private func makeMonitor(
    axTargets: [JumpTarget],
    ocrSpans: [OCRTextSpan],
    config: Config = Config(),
    hasPermission: Bool = true,
    secureInput: Bool = false
  ) -> (AppMonitor, CountingOCRProvider, OCRHintSource) {
    let provider = CountingOCRProvider(spans: ocrSpans)
    let ocr = OCRHintSource(
      isEnabled: config.hints.ocrFallback,
      options: OCROptions(recognitionLevel: config.hints.ocrRecognitionLevel),
      provider: provider,
      permissionCheck: { hasPermission },
      secureInputCheck: { secureInput })
    let ax = StubAXSource(targets: axTargets)
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "accessibility", activationPolicy: .always) { ax }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [NSRunningApplication.current],
      ocrSource: ocr)
    let monitor = AppMonitor(registry: registry, config: config)
    return (monitor, provider, ocr)
  }

  private func sampleOCRSpans() -> [OCRTextSpan] {
    [
      OCRTextSpan(
        text: "Open https://flash.example/run",
        normalizedRect: CGRect(x: 0.1, y: 0.6, width: 0.4, height: 0.05),
        confidence: 0.98),
      OCRTextSpan(
        text: "Submit",
        normalizedRect: CGRect(x: 0.1, y: 0.25, width: 0.12, height: 0.05),
        confidence: 0.99),
    ]
  }

  func testPreparedModelBuildNeverRunsOCRProviderEvenOnChromeOnlyWindow() {
    let (monitor, backend, _) = makeMonitor(
      axTargets: chromeOnlyTargets(), ocrSpans: sampleOCRSpans())
    let ctx = makeContext()
    let plan = monitor.registry.hintProviderPlan(for: ctx)

    XCTAssertEqual(plan.preparedProviders.map(\.identifier), ["accessibility"])
    XCTAssertEqual(plan.fallbackProviders.map(\.identifier), ["ocr"])

    let built = monitor.buildPreparedModel(
      context: ctx,
      providers: plan.preparedProviders,
      cfg: Config(),
      primaryH: 1440,
      dirtyToken: 0,
      configRevision: 0,
      windowEntries: makeWindowEntries())

    XCTAssertEqual(backend.callCount, 0, "Background prepared builds must never invoke OCR")
    XCTAssertEqual(built.targets.count, 3)
    XCTAssertTrue(built.targets.allSatisfy { $0.providerID == "accessibility" })
  }

  func testActivationTriggersOCRFallbackOnChromeOnlyAXAndMergesWithChromeTargets() {
    let (monitor, backend, _) = makeMonitor(
      axTargets: chromeOnlyTargets(), ocrSpans: sampleOCRSpans())
    let ctx = makeContext()
    let done = expectation(description: "activation discovery completes")
    var discoveredHints: [AssignedHint] = []

    monitor.discoverAsync(context: ctx, windowEntries: makeWindowEntries()) { hints, _ in
      discoveredHints = hints
      done.fulfill()
    }
    wait(for: [done], timeout: 3)

    XCTAssertEqual(backend.callCount, 1)
    let targets = discoveredHints.map(\.target)
    XCTAssertEqual(targets.filter(\.isWindowChrome).count, 3)
    XCTAssertTrue(
      targets.contains {
        $0.role == JumpTarget.ocrLinkRole && $0.url == "https://flash.example/run"
      })
    XCTAssertTrue(
      targets.contains { $0.role == JumpTarget.ocrTextRole && $0.accessibilityLabel == "Submit" })
  }

  func testActivationSkipsOCRFallbackOnRichAXResults() {
    let (monitor, backend, _) = makeMonitor(
      axTargets: richAXTargets(), ocrSpans: sampleOCRSpans())
    let ctx = makeContext()
    let done = expectation(description: "rich AX discovery completes")
    var discoveredHints: [AssignedHint] = []

    monitor.discoverAsync(context: ctx, windowEntries: makeWindowEntries()) { hints, _ in
      discoveredHints = hints
      done.fulfill()
    }
    wait(for: [done], timeout: 3)

    XCTAssertEqual(backend.callCount, 0, "Rich AX windows must not trigger OCR fallback")
    XCTAssertEqual(discoveredHints.count, 5)
    XCTAssertTrue(discoveredHints.allSatisfy { $0.target.providerID == "accessibility" })
  }

  func testTryPreparedDiscoveryDoesNotShortCircuitChromeOnlyModelWhenOCRFallbackEligible() {
    let pid: pid_t = 42424
    let entries = makeWindowEntries(pid: pid)
    let ctx = makeContext(pid: pid, bundleID: "com.figma.Desktop")
    let (monitor, backend, _) = makeMonitor(
      axTargets: chromeOnlyTargets(pid: pid), ocrSpans: sampleOCRSpans())

    let plan = monitor.registry.hintProviderPlan(for: ctx)
    let built = monitor.buildPreparedModel(
      context: ctx,
      providers: plan.preparedProviders,
      cfg: Config(),
      primaryH: 1440,
      dirtyToken: 0,
      configRevision: monitor.configRevision,
      windowEntries: entries)
    XCTAssertEqual(backend.callCount, 0)
    XCTAssertTrue(monitor.preparedModels.store(built))

    // Chrome-only prepared model must NOT short-circuit when OCR fallback is eligible.
    XCTAssertNil(
      monitor.tryPreparedDiscovery(context: ctx, windowEntries: entries),
      "Chrome-only prepared model must fall through so activation-time OCR can run")

    // Falling through to discoverAsync runs OCR supplement and merges with chrome targets.
    let done = expectation(description: "prepared chrome model supplemented with OCR")
    var outcome: DiscoveryOutcome?
    var hints: [AssignedHint] = []
    monitor.discoverAsync(context: ctx, windowEntries: entries) { discovered, result in
      hints = discovered
      outcome = result
      done.fulfill()
    }
    wait(for: [done], timeout: 3)

    XCTAssertEqual(backend.callCount, 1)
    XCTAssertEqual(outcome?.path, "activation_ocr_fallback")
    XCTAssertEqual(hints.count, 5)
    XCTAssertTrue(hints.contains { $0.target.role == JumpTarget.ocrLinkRole })

    // When OCR fallback is disabled, tryPreparedDiscovery serves the prepared model directly.
    var disabledCfg = Config()
    disabledCfg.hints.ocrFallback = false
    monitor.updateConfig(disabledCfg)
    let rebuilt = monitor.buildPreparedModel(
      context: ctx,
      providers: plan.preparedProviders,
      cfg: disabledCfg,
      primaryH: 1440,
      dirtyToken: 0,
      configRevision: monitor.configRevision,
      windowEntries: entries)
    XCTAssertTrue(monitor.preparedModels.store(rebuilt))
    let preparedHit = monitor.tryPreparedDiscovery(context: ctx, windowEntries: entries)
    XCTAssertEqual(preparedHit?.outcome.path, "prepared_model")
    XCTAssertEqual(preparedHit?.hints.count, 3)
    XCTAssertEqual(backend.callCount, 1)
  }

  func testForceOCRRunsEvenOnRichAXAndWhenAutomaticFallbackDisabled() {
    var cfg = Config()
    cfg.hints.ocrFallback = false
    cfg.hints.ocrRecognitionLevel = .fast

    // One OCR span overlaps ax-btn-0 at (140, 500, 100, 32) inside window (100, 100, 1200, 800)
    // -> normalized x=(40/1200)=0.033, y=(400/800)=0.50; the second sits cleanly outside AX.
    let spans = [
      OCRTextSpan(
        text: "Action 0",
        normalizedRect: CGRect(x: 0.035, y: 0.502, width: 0.08, height: 0.038),
        confidence: 0.99),
      OCRTextSpan(
        text: "Canvas Action",
        normalizedRect: CGRect(x: 0.65, y: 0.20, width: 0.15, height: 0.05),
        confidence: 0.99),
    ]
    let (monitor, backend, _) = makeMonitor(
      axTargets: richAXTargets(), ocrSpans: spans, config: cfg)
    let ctx = makeContext(bundleID: "com.apple.Safari")
    let done = expectation(description: "forced OCR completes")
    var hints: [AssignedHint] = []
    var outcome: DiscoveryOutcome?

    monitor.discoverAsync(
      context: ctx, windowEntries: makeWindowEntries(), forceOCR: true
    ) { discovered, result in
      hints = discovered
      outcome = result
      done.fulfill()
    }
    wait(for: [done], timeout: 3)

    XCTAssertEqual(backend.callCount, 1)
    XCTAssertEqual(backend.lastOptions?.recognitionLevel, .fast)
    XCTAssertEqual(outcome?.path, "activation_ocr_forced")
    let labels = hints.compactMap(\.target.accessibilityLabel)
    XCTAssertTrue(labels.contains("Canvas Action"))
    // Existing 5 AX buttons + 1 non-overlapping OCR target (overlapping "Action 0" deduplicated).
    XCTAssertEqual(hints.count, 6)
  }

  func testConfigureRuntimeUpdatesOCRProviderEnablementAndRecognitionLevel() {
    let (monitor, _, ocr) = makeMonitor(axTargets: [], ocrSpans: [])
    var cfg = Config()
    cfg.hints.ocrFallback = false
    cfg.hints.ocrRecognitionLevel = .fast
    monitor.configureRuntime(for: cfg)
    XCTAssertFalse(ocr.isEnabled)
    XCTAssertEqual(ocr.options.recognitionLevel, .fast)

    cfg.hints.ocrFallback = true
    cfg.hints.ocrRecognitionLevel = .accurate
    monitor.configureRuntime(for: cfg)
    XCTAssertTrue(ocr.isEnabled)
    XCTAssertEqual(ocr.options.recognitionLevel, .accurate)
  }

  func testMouseTargetOCRCLIFlagParsingArgvAndWindowFrameLookup() {
    func parse(_ flags: [String]) -> URLCommand? {
      parseMappingCommand(argv: ["flash", "mouse", "target"] + flags)?.command
    }

    XCTAssertEqual(parse(["--ocr"]), .mouseTargetOCR(.click(.leftClick, modifiers: [])))
    XCTAssertEqual(
      parse(["--ocr", "--double"]), .mouseTargetOCR(.click(.doubleClick, modifiers: [])))
    XCTAssertEqual(parse(["--ocr", "--copy-url"]), .mouseTargetOCR(.copyURL))
    XCTAssertEqual(
      URLCommand.mouseTargetOCR(.click(.leftClick, modifiers: [])).argv,
      ["flash", "mouse", "target", "--ocr"])
    XCTAssertEqual(
      URLCommand.mouseTargetOCR(.click(.doubleClick, modifiers: [])).argv,
      ["flash", "mouse", "target", "--ocr", "--double"])

    XCTAssertNil(parse(["--ocr", "--words"]))
    XCTAssertNil(parse(["--ocr", "--scope=screen"]))

    let entries = makeWindowEntries(pid: 42424)
    XCTAssertEqual(WindowSnapshot.windowFrame(for: windowNumber, in: entries), windowFrame)
    XCTAssertNil(WindowSnapshot.windowFrame(for: 99999, in: entries))
    XCTAssertNil(WindowSnapshot.windowFrame(for: kCGNullWindowID, in: entries))
  }
}

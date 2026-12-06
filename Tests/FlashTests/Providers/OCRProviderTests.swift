import AppKit
import CoreGraphics
import FlashCore
import Vision
import XCTest
import os

@testable import FlashProviders

final class OCRProviderTests: XCTestCase {

  // MARK: - Helpers

  private func makeContext(
    bundleID: String = "org.alacritty",
    windowFrame: CGRect = CGRect(x: 100, y: 200, width: 1000, height: 600),
    activeWindowNumber: CGWindowID? = 42,
    visibleRegions: [CGRect]? = nil,
    displays: [AppContext.Display] = [
      AppContext.Display(frame: CGRect(x: 0, y: 0, width: 2560, height: 1440), scale: 2.0)
    ],
    cancellationToken: WalkCancellationToken? = nil
  ) -> AppContext {
    AppContext(
      bundleIdentifier: bundleID,
      processID: getpid(),
      runningApp: NSRunningApplication.current,
      frontWindowFrame: windowFrame,
      allScreensFrame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
      displays: displays,
      activeWindowNumber: activeWindowNumber,
      visibleRegions: visibleRegions,
      cancellationToken: cancellationToken)
  }

  private func makeAXTarget(
    id: String = "ax-1",
    frame: CGRect,
    role: String = "AXButton",
    label: String? = "Button",
    isWindowChrome: Bool = false
  ) -> JumpTarget {
    JumpTarget(
      id: id,
      frame: frame,
      role: role,
      accessibilityLabel: label,
      pid: getpid(),
      isTextInput: false,
      isWindowChrome: isWindowChrome,
      providerID: "accessibility")
  }

  private final class MockOCRProvider: OCRProvider, Sendable {
    let id: String
    let locality: ExecutionLocality
    private let handler: @Sendable (OCRCaptureRegion, OCROptions) async throws -> [OCRTextSpan]
    private let recordedState = OSAllocatedUnfairLock<
      (count: Int, lastRegion: OCRCaptureRegion?, lastOptions: OCROptions?)
    >(initialState: (0, nil, nil))

    init(
      id: String = "mock_local",
      locality: ExecutionLocality = .local,
      spans: [OCRTextSpan] = [],
      handler: (@Sendable (OCRCaptureRegion, OCROptions) async throws -> [OCRTextSpan])? = nil
    ) {
      self.id = id
      self.locality = locality
      self.handler = handler ?? { _, _ in spans }
    }

    var callCount: Int { recordedState.withLock { $0.count } }
    var lastRegion: OCRCaptureRegion? { recordedState.withLock { $0.lastRegion } }
    var lastOptions: OCROptions? { recordedState.withLock { $0.lastOptions } }

    func healthCheck() async -> ProviderHealth {
      ProviderHealth(available: true, locality: locality, detail: "mock ready")
    }

    func recognize(
      region: OCRCaptureRegion,
      options: OCROptions
    ) async throws -> [OCRTextSpan] {
      recordedState.withLock {
        $0.count += 1
        $0.lastRegion = region
        $0.lastOptions = options
      }
      return try await handler(region, options)
    }
  }

  // MARK: - OCRFallbackPolicy

  func testFallbackPolicyBlocksDisabledMissingPermissionSecureInputAndEmptyRegions() {
    let frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
    let ctx = makeContext(windowFrame: frame)

    XCTAssertFalse(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: ctx, existingTargets: [], visibleRegions: [frame],
        secureInputActive: false, enabled: false, hasPermission: true))
    XCTAssertFalse(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: ctx, existingTargets: [], visibleRegions: [frame],
        secureInputActive: false, enabled: true, hasPermission: false))
    XCTAssertFalse(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: ctx, existingTargets: [], visibleRegions: [frame],
        secureInputActive: true, enabled: true, hasPermission: true))
    XCTAssertFalse(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: ctx, existingTargets: [], visibleRegions: [],
        secureInputActive: false, enabled: true, hasPermission: true))

    let noWindowCtx = makeContext(windowFrame: frame, activeWindowNumber: nil)
    XCTAssertFalse(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: noWindowCtx, existingTargets: [], visibleRegions: [frame],
        secureInputActive: false, enabled: true, hasPermission: true))
  }

  func testFallbackPolicyBlocksAllSensitivePasswordAndSecurityApps() {
    let frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
    let sensitiveBundles = [
      "com.apple.SecurityAgent",
      "com.apple.LocalAuthentication.UIAgent",
      "com.apple.Passwords",
      "com.apple.keychainaccess",
      "com.1password.1password",
      "com.agilebits.onepassword7",
      "com.bitwarden.desktop",
      "org.keepassxc.keepassxc",
      "com.dashlane.Dashlane",
      "com.apple.loginwindow",
    ]

    for bundleID in sensitiveBundles {
      let ctx = makeContext(bundleID: bundleID, windowFrame: frame)
      XCTAssertFalse(
        OCRFallbackPolicy.shouldTriggerFallback(
          context: ctx, existingTargets: [], visibleRegions: [frame],
          secureInputActive: false, enabled: true, hasPermission: true),
        "Expected OCR fallback blocked for sensitive bundle \(bundleID)")
    }
  }

  func testFallbackPolicyTriggersOnChromeOnlyAndLowCoverageOpaqueCanvas() {
    let frame = CGRect(x: 0, y: 0, width: 1200, height: 800)  // 960,000 sq pt
    let ctx = makeContext(bundleID: "com.figma.Desktop", windowFrame: frame)

    // Traffic lights only (bare Alacritty / Figma / VNC).
    let chromeOnly = [
      makeAXTarget(
        id: "close", frame: CGRect(x: 12, y: 774, width: 14, height: 14), isWindowChrome: true),
      makeAXTarget(
        id: "min", frame: CGRect(x: 32, y: 774, width: 14, height: 14), isWindowChrome: true),
      makeAXTarget(
        id: "zoom", frame: CGRect(x: 52, y: 774, width: 14, height: 14), isWindowChrome: true),
    ]
    XCTAssertTrue(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: ctx, existingTargets: chromeOnly, visibleRegions: [frame],
        secureInputActive: false, enabled: true, hasPermission: true))

    // Large opaque canvas with <= 2 tiny non-chrome controls (< 1.5% visible area).
    let tinyNonChrome =
      chromeOnly + [
        makeAXTarget(id: "btn-1", frame: CGRect(x: 20, y: 720, width: 40, height: 40)),
        makeAXTarget(id: "btn-2", frame: CGRect(x: 70, y: 720, width: 40, height: 40)),
      ]
    XCTAssertTrue(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: ctx, existingTargets: tinyNonChrome, visibleRegions: [frame],
        secureInputActive: false, enabled: true, hasPermission: true))
  }

  func testFallbackPolicySkipsRichAXSmallDialogsAndLargeContentTargets() {
    let frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
    let ctx = makeContext(bundleID: "com.apple.Safari", windowFrame: frame)

    // Rich AX page (3+ non-chrome controls).
    let richTargets = (0..<5).map { idx in
      makeAXTarget(
        id: "ax-\(idx)",
        frame: CGRect(x: CGFloat(idx * 60), y: 500, width: 40, height: 24))
    }
    XCTAssertFalse(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: ctx, existingTargets: richTargets, visibleRegions: [frame],
        secureInputActive: false, enabled: true, hasPermission: true))

    // Single large AXTextArea covering > 1.5% of visible area.
    let largeEditor = [
      makeAXTarget(
        id: "editor",
        frame: CGRect(x: 40, y: 40, width: 1100, height: 700),
        role: "AXTextArea")
    ]
    XCTAssertFalse(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: ctx, existingTargets: largeEditor, visibleRegions: [frame],
        secureInputActive: false, enabled: true, hasPermission: true))

    // Small dialog (< 160,000 sq pt) with 1 non-chrome button.
    let smallFrame = CGRect(x: 0, y: 0, width: 320, height: 200)
    let smallCtx = makeContext(bundleID: "com.example.Dialog", windowFrame: smallFrame)
    let oneButton = [makeAXTarget(id: "ok", frame: CGRect(x: 220, y: 16, width: 60, height: 24))]
    XCTAssertFalse(
      OCRFallbackPolicy.shouldTriggerFallback(
        context: smallCtx, existingTargets: oneButton, visibleRegions: [smallFrame],
        secureInputActive: false, enabled: true, hasPermission: true))
  }

  // MARK: - OCRLinkExtractor

  func testLinkExtractorExtractsURLSchemesGitHostsAndUnixPaths() {
    let cases: [(input: String, expectedText: String, expectedURL: String)] = [
      (
        "open https://example.com/docs?q=1#top now", "https://example.com/docs?q=1#top",
        "https://example.com/docs?q=1#top"
      ),
      (
        "http://admin.test.com:8080/health!", "http://admin.test.com:8080/health",
        "http://admin.test.com:8080/health"
      ),
      (
        "open file:///Users/ab/workspace/flash.", "file:///Users/ab/workspace/flash",
        "file:///Users/ab/workspace/flash"
      ),
      (
        "email mailto:alice+dev@example.com,", "mailto:alice+dev@example.com",
        "mailto:alice+dev@example.com"
      ),
      (
        "clone ssh://git@github.com:22/org/repo.git;", "ssh://git@github.com:22/org/repo.git",
        "ssh://git@github.com:22/org/repo.git"
      ),
      (
        "git clone git@github.com:org/repo.git!", "git@github.com:org/repo.git",
        "git@github.com:org/repo.git"
      ),
      ("dev server at localhost:3000 right now", "localhost:3000", "http://localhost:3000"),
      ("hit 127.0.0.1:8080/api!", "127.0.0.1:8080/api", "http://127.0.0.1:8080/api"),
      ("ipv6 ([::1]:8080).", "[::1]:8080", "http://[::1]:8080"),
      ("ipv6 [::1]:8080/ws?tok=abc==", "[::1]:8080/ws?tok=abc==", "http://[::1]:8080/ws?tok=abc=="),
      ("run /usr/local/bin/tmux --version", "/usr/local/bin/tmux", "/usr/local/bin/tmux"),
      ("cd ~/workspace/flash && ls", "~/workspace/flash", "~/workspace/flash"),
      ("exec ./bin/deploy now", "./bin/deploy", "./bin/deploy"),
      ("jump ../foo/bar:42:7: error", "../foo/bar:42:7", "../foo/bar:42:7"),
      (
        "check ~/workspace/flash/Makefile:10.", "~/workspace/flash/Makefile:10",
        "~/workspace/flash/Makefile:10"
      ),
    ]

    for testCase in cases {
      let matches = OCRLinkExtractor.extract(from: testCase.input)
      XCTAssertEqual(matches.count, 1, "Expected 1 match in \(testCase.input), got \(matches)")
      guard let first = matches.first else { continue }
      XCTAssertEqual(first.text, testCase.expectedText, "Input: \(testCase.input)")
      XCTAssertEqual(first.url, testCase.expectedURL, "Input: \(testCase.input)")
      XCTAssertEqual(String(testCase.input[first.range]), testCase.expectedText)
    }

    // Multiple colon-delimited paths on one line.
    let pathMatches = OCRLinkExtractor.extract(from: "PATH=/opt/homebrew/bin/tmux:/etc/hosts")
    XCTAssertEqual(pathMatches.map(\.text), ["/opt/homebrew/bin/tmux", "/etc/hosts"])
  }

  func testLinkExtractorTrimsPunctuationBackticksBoxDrawingAndPreservesBalancedBrackets() {
    let cases: [(input: String, expected: String)] = [
      (
        "https://en.wikipedia.org/wiki/Rust_(programming_language).",
        "https://en.wikipedia.org/wiki/Rust_(programming_language)"
      ),
      (
        "(https://en.wikipedia.org/wiki/Rust_(programming_language))",
        "https://en.wikipedia.org/wiki/Rust_(programming_language)"
      ),
      ("https://[::1]:8080/api?a[0]=1&tok=abc==", "https://[::1]:8080/api?a[0]=1&tok=abc=="),
      ("`https://example.com/docs`", "https://example.com/docs"),
      ("`~/workspace/flash`", "~/workspace/flash"),
      ("│https://example.com/box│", "https://example.com/box"),
      ("┃~/workspace/flash┃", "~/workspace/flash"),
      ("║./bin/deploy║", "./bin/deploy"),
      ("┌─https://example.com/a─┐", "https://example.com/a"),
    ]

    for testCase in cases {
      let matches = OCRLinkExtractor.extract(from: testCase.input)
      XCTAssertEqual(matches.first?.text, testCase.expected, "Input: \(testCase.input)")
    }
  }

  func testLinkExtractorRejectsInvalidPortsAndNoiseTokens() {
    let noiseInputs = [
      "bad 999.0.0.1:8080 or localhost:99999 or localhost:0",
      "a / b",
      "use /help or /compact or /x",
      "//comment/foo/bar",
      "choose yes/no or read/write",
      "date 12/31/2026 ok",
      "tiny /a/b here",
      "bare ~/ ./ ../ tokens",
    ]
    for noise in noiseInputs {
      XCTAssertTrue(
        OCRLinkExtractor.extract(from: noise).isEmpty,
        "Expected no links in \(noise), got \(OCRLinkExtractor.extract(from: noise))")
    }
  }

  // MARK: - OCRTargetBuilder

  func testTargetBuilderMapsVisionBottomLeftCoordsAndAttachesLinkURLs() {
    let windowFrame = CGRect(x: 100, y: 200, width: 1000, height: 500)
    let spans = [
      OCRTextSpan(
        text: "Visit https://example.com/docs",
        normalizedRect: CGRect(x: 0.1, y: 0.8, width: 0.4, height: 0.05),
        confidence: 0.98,
        subSpans: [
          OCRSubSpan(
            text: "https://example.com/docs",
            url: "https://example.com/docs",
            normalizedRect: CGRect(x: 0.2, y: 0.8, width: 0.3, height: 0.05))
        ]),
      // Backend without precomputed subSpans still extracts path links.
      OCRTextSpan(
        text: "Run ./bin/deploy",
        normalizedRect: CGRect(x: 0.1, y: 0.6, width: 0.32, height: 0.05),
        confidence: 0.95),
      // Short UI label.
      OCRTextSpan(
        text: "Export PNG",
        normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.15, height: 0.06),
        confidence: 0.99),
    ]

    let result = OCRTargetBuilder.buildTargets(
      from: spans,
      windowFrame: windowFrame,
      visibleRegions: [windowFrame],
      pid: 1234,
      windowNumber: 77)

    XCTAssertEqual(result.targets.count, 3)

    let webLink = result.targets.first { $0.accessibilityLabel == "https://example.com/docs" }
    XCTAssertEqual(webLink?.role, OCRTargetBuilder.linkRole)
    XCTAssertEqual(webLink?.url, "https://example.com/docs")
    XCTAssertEqual(webLink?.isTextInput, false)
    XCTAssertEqual(webLink?.frame.minX ?? -1, 300, accuracy: 0.01)
    XCTAssertEqual(webLink?.frame.minY ?? -1, 600, accuracy: 0.01)
    XCTAssertEqual(webLink?.frame.width ?? -1, 300, accuracy: 0.01)
    XCTAssertEqual(webLink?.frame.height ?? -1, 25, accuracy: 0.01)

    let pathLink = result.targets.first { $0.accessibilityLabel == "./bin/deploy" }
    XCTAssertEqual(pathLink?.role, OCRTargetBuilder.linkRole)
    XCTAssertEqual(pathLink?.url, "./bin/deploy")
    XCTAssertEqual(pathLink?.isTextInput, false)

    let labelTarget = result.targets.first { $0.accessibilityLabel == "Export PNG" }
    XCTAssertEqual(labelTarget?.role, OCRTargetBuilder.textRole)
    XCTAssertNil(labelTarget?.url)
    XCTAssertEqual(labelTarget?.frame.minX ?? -1, 200, accuracy: 0.01)
    XCTAssertEqual(labelTarget?.frame.minY ?? -1, 300, accuracy: 0.01)
    XCTAssertEqual(labelTarget?.frame.width ?? -1, 150, accuracy: 0.01)
    XCTAssertEqual(labelTarget?.frame.height ?? -1, 30, accuracy: 0.01)
  }

  func testTargetBuilderFiltersProsePunctuationAndCapsAtMaxLabelTargets() {
    let windowFrame = CGRect(x: 0, y: 0, width: 1000, height: 1000)

    XCTAssertTrue(OCRTargetBuilder.isActionableUILabel("OK"))
    XCTAssertTrue(OCRTargetBuilder.isActionableUILabel("Export PNG"))
    XCTAssertTrue(OCRTargetBuilder.isActionableUILabel("Check for Updates..."))
    XCTAssertTrue(OCRTargetBuilder.isActionableUILabel("1. Settings"))

    XCTAssertFalse(OCRTargetBuilder.isActionableUILabel("X"))
    XCTAssertFalse(OCRTargetBuilder.isActionableUILabel("..."))
    XCTAssertFalse(OCRTargetBuilder.isActionableUILabel("─────"))
    XCTAssertFalse(OCRTargetBuilder.isActionableUILabel("First sentence. Second sentence."))
    XCTAssertFalse(
      OCRTargetBuilder.isActionableUILabel("This sentence has four words ending cleanly."))
    XCTAssertFalse(OCRTargetBuilder.isActionableUILabel("one two three four five six seven"))
    XCTAssertFalse(
      OCRTargetBuilder.isActionableUILabel(
        "This paragraph of explanatory body text is definitely much longer than forty eight characters"
      ))

    // 140 valid labels should be capped at 120.
    var manySpans: [OCRTextSpan] = []
    for idx in 0..<140 {
      let col = idx % 10
      let row = idx / 10
      manySpans.append(
        OCRTextSpan(
          text: "Item \(idx)",
          normalizedRect: CGRect(
            x: CGFloat(col) * 0.095 + 0.01,
            y: CGFloat(row) * 0.06 + 0.02,
            width: 0.08,
            height: 0.03),
          confidence: 0.9))
    }

    let result = OCRTargetBuilder.buildTargets(
      from: manySpans,
      windowFrame: windowFrame,
      visibleRegions: [windowFrame])
    XCTAssertEqual(result.targets.count, OCRTargetBuilder.maxLabelTargets)
  }

  func testTargetBuilderDedupsAgainstExistingNonChromeAndClipsToVisibleRegions() {
    let windowFrame = CGRect(x: 0, y: 0, width: 1000, height: 800)
    // Right half is occluded by another window.
    let visibleRegions = [CGRect(x: 0, y: 0, width: 500, height: 800)]

    let existingTargets = [
      // Non-chrome AX button at (100, 400, 120, 40).
      makeAXTarget(
        id: "ax-save", frame: CGRect(x: 100, y: 400, width: 120, height: 40), label: "Save"),
      // Window chrome at (10, 760, 80, 24) should NOT suppress OCR.
      makeAXTarget(
        id: "chrome", frame: CGRect(x: 10, y: 760, width: 80, height: 24),
        label: "Close", isWindowChrome: true),
    ]

    let spans = [
      // Overlaps existing AX "Save" button (IoU > 0.35 / center inside) -> dropped.
      OCRTextSpan(
        text: "Save", normalizedRect: CGRect(x: 0.11, y: 0.505, width: 0.10, height: 0.04)),
      // Visible & un-overlapped -> kept.
      OCRTextSpan(
        text: "Cancel", normalizedRect: CGRect(x: 0.25, y: 0.505, width: 0.10, height: 0.04)),
      // In occluded right half -> dropped by TargetFinalizer.
      OCRTextSpan(
        text: "Hidden", normalizedRect: CGRect(x: 0.70, y: 0.505, width: 0.10, height: 0.04)),
      // Wide target straddling the occlusion edge -> kept with visibleFrame clipped to left half.
      OCRTextSpan(
        text: "Wide Control", normalizedRect: CGRect(x: 0.35, y: 0.25, width: 0.30, height: 0.05)),
    ]

    let result = OCRTargetBuilder.buildTargets(
      from: spans,
      windowFrame: windowFrame,
      visibleRegions: visibleRegions,
      existingTargets: existingTargets)

    let labels = result.targets.compactMap(\.accessibilityLabel)
    XCTAssertFalse(labels.contains("Save"))
    XCTAssertTrue(labels.contains("Cancel"))
    XCTAssertFalse(labels.contains("Hidden"))

    let wide = result.targets.first { $0.accessibilityLabel == "Wide Control" }
    XCTAssertNotNil(wide)
    XCTAssertEqual(wide?.effectiveVisibleFrame.maxX ?? -1, 500, accuracy: 0.01)
  }

  // MARK: - AppleVisionOCR Helpers

  func testVisionProviderMetadataPixelClampingAndCropMath() async {
    let provider = AppleVisionOCR(permissionCheck: { true })
    XCTAssertEqual(provider.id, "apple_vision")
    XCTAssertEqual(provider.locality, .local)
    XCTAssertEqual(provider.capabilities, [.ocr])
    let health = await provider.healthCheck()
    XCTAssertEqual(health.locality, .local)

    // Retina 6K window clamps longest edge to maxCaptureDimension preserving aspect ratio.
    let clamped = AppleVisionOCR.capturePixelSize(
      windowSize: CGSize(width: 3000, height: 1500),
      displayScale: 2.0,
      maxDimension: 2048)
    XCTAssertEqual(clamped.width, 2048)
    XCTAssertEqual(clamped.height, 1024)

    // Smaller window preserves exact retina pixels.
    let exact = AppleVisionOCR.capturePixelSize(
      windowSize: CGSize(width: 800, height: 600),
      displayScale: 2.0,
      maxDimension: 2048)
    XCTAssertEqual(exact.width, 1600)
    XCTAssertEqual(exact.height, 1200)

    // Crop rect normalized to visible region inside windowFrame.
    let crop = OCRCaptureRegion.cropRectNormalized(
      windowFrame: CGRect(x: 100, y: 200, width: 1000, height: 500),
      visibleRegions: [CGRect(x: 100, y: 200, width: 500, height: 250)])
    XCTAssertEqual(crop.minX, 0.0, accuracy: 0.001)
    XCTAssertEqual(crop.minY, 0.0, accuracy: 0.001)
    XCTAssertEqual(crop.width, 0.5, accuracy: 0.001)
    XCTAssertEqual(crop.height, 0.5, accuracy: 0.001)

    if #available(macOS 14.0, *) {
      let region = OCRCaptureRegion(
        windowNumber: 1,
        windowFrame: CGRect(x: 0, y: 0, width: 1000, height: 600),
        cropRectNormalized: crop)
      let defaultRequest = AppleVisionOCR.makeTextRequest(
        region: region, options: OCROptions())
      XCTAssertEqual(defaultRequest.revision, VNRecognizeTextRequestRevision3)
      XCTAssertEqual(defaultRequest.recognitionLevel, .accurate)
      XCTAssertFalse(defaultRequest.usesLanguageCorrection)
      XCTAssertFalse(defaultRequest.automaticallyDetectsLanguage)
      XCTAssertEqual(defaultRequest.regionOfInterest.width, 0.5, accuracy: 0.001)

      let multiLangRequest = AppleVisionOCR.makeTextRequest(
        region: region,
        options: OCROptions(
          recognitionLevel: .fast,
          languages: ["en-US", "fr-FR"],
          usesLanguageCorrection: true,
          minimumTextHeight: 0.012))
      XCTAssertEqual(multiLangRequest.recognitionLevel, .fast)
      XCTAssertTrue(multiLangRequest.usesLanguageCorrection)
      XCTAssertTrue(multiLangRequest.automaticallyDetectsLanguage)
      XCTAssertEqual(multiLangRequest.recognitionLanguages, ["en-US", "fr-FR"])
      XCTAssertEqual(multiLangRequest.minimumTextHeight, 0.012, accuracy: 0.0001)
    }
  }

  // MARK: - OCRHintSource End-to-End

  func testOCRHintSourceEndToEndMockRecognitionAndForceSemantics() throws {
    let windowFrame = CGRect(x: 100, y: 200, width: 1000, height: 600)
    let spans = [
      OCRTextSpan(
        text: "Deploy https://flash.example/run",
        normalizedRect: CGRect(x: 0.1, y: 0.7, width: 0.5, height: 0.05),
        confidence: 0.97),
      OCRTextSpan(
        text: "Submit",
        normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.12, height: 0.06),
        confidence: 0.99),
    ]
    let mock = MockOCRProvider(id: "mock_local", locality: .local, spans: spans)
    let source = OCRHintSource(
      isEnabled: true,
      options: OCROptions(recognitionLevel: .fast),
      provider: mock,
      permissionCheck: { true },
      secureInputCheck: { false })

    XCTAssertEqual(source.identifier, "ocr")
    XCTAssertEqual(source.readinessPolicy, .activationOnly)
    XCTAssertEqual(source.priority, 5)
    XCTAssertTrue(source.fallsBackOnEmptyDiscovery)
    XCTAssertTrue(source.isLocalProvider)
    XCTAssertEqual(source.providerLocality, .local)
    XCTAssertEqual(source.providerID, "mock_local")

    let ctx = makeContext(windowFrame: windowFrame, visibleRegions: [windowFrame])
    XCTAssertTrue(source.supports(ctx))

    let targets = try source.discover(in: ctx)
    XCTAssertEqual(mock.callCount, 1)
    XCTAssertEqual(mock.lastRegion?.windowNumber, 42)
    XCTAssertEqual(mock.lastRegion?.windowFrame, windowFrame)
    XCTAssertEqual(mock.lastRegion?.displayScale, 2.0)
    XCTAssertEqual(mock.lastOptions?.recognitionLevel, .fast)
    XCTAssertEqual(targets.count, 2)
    XCTAssertTrue(
      targets.contains {
        $0.role == OCRTargetBuilder.linkRole && $0.url == "https://flash.example/run"
      })
    XCTAssertTrue(
      targets.contains { $0.role == OCRTargetBuilder.textRole && $0.accessibilityLabel == "Submit" }
    )

    // Rich AX page skips fallback unless force == true.
    let richAX = (0..<5).map { idx in
      makeAXTarget(
        id: "ax-\(idx)", frame: CGRect(x: CGFloat(700 + idx * 40), y: 220, width: 30, height: 20))
    }
    let skipped = try source.recognizeTargets(
      context: ctx, existingTargets: richAX, visibleRegions: [windowFrame], force: false)
    XCTAssertTrue(skipped.isEmpty)
    XCTAssertEqual(mock.callCount, 1)

    let forced = try source.recognizeTargets(
      context: ctx, existingTargets: richAX, visibleRegions: [windowFrame], force: true)
    XCTAssertEqual(forced.count, 2)
    XCTAssertEqual(mock.callCount, 2)

    // Even force == true never captures sensitive password managers.
    let sensitiveCtx = makeContext(bundleID: "com.1password.1password", windowFrame: windowFrame)
    let blocked = try source.recognizeTargets(
      context: sensitiveCtx, existingTargets: [], visibleRegions: [windowFrame], force: true)
    XCTAssertTrue(blocked.isEmpty)
    XCTAssertEqual(mock.callCount, 2)
  }

  func testOCRHintSourceRespectsCancellationToken() throws {
    let preCancelled = WalkCancellationToken()
    preCancelled.cancel()
    let mock = MockOCRProvider(
      spans: [
        OCRTextSpan(text: "Never", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1))
      ])
    let source = OCRHintSource(
      provider: mock,
      permissionCheck: { true },
      secureInputCheck: { false })

    let ctx = makeContext(cancellationToken: preCancelled)
    let results = try source.discover(in: ctx)
    XCTAssertTrue(results.isEmpty)
    XCTAssertEqual(mock.callCount, 0)

    // Mid-flight cancellation while provider is awaiting work.
    let midToken = WalkCancellationToken()
    let started = DispatchSemaphore(value: 0)
    let slowMock = MockOCRProvider { _, _ in
      started.signal()
      try await Task.sleep(nanoseconds: 2_000_000_000)
      return [
        OCRTextSpan(text: "Late", normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1))
      ]
    }
    let slowSource = OCRHintSource(
      provider: slowMock,
      permissionCheck: { true },
      secureInputCheck: { false },
      recognitionTimeoutMs: 2000)

    let cancelQueue = DispatchQueue(label: "ocr.test.cancel")
    cancelQueue.async {
      _ = started.wait(timeout: .now() + .seconds(1))
      midToken.cancel()
    }

    let slowCtx = makeContext(cancellationToken: midToken)
    let cancelledResults = try slowSource.discover(in: slowCtx)
    XCTAssertTrue(cancelledResults.isEmpty)
  }

  func testOCRHintSourceCommitRevalidationTracksWindowMoveRejectsResizeMissingAndSecureInput()
    throws
  {
    let initialWindow = CGRect(x: 100, y: 200, width: 1000, height: 600)
    let currentWindowLock = OSAllocatedUnfairLock<CGRect?>(initialState: initialWindow)
    let secureInputLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    let mock = MockOCRProvider(
      spans: [
        OCRTextSpan(
          text: "Continue",
          normalizedRect: CGRect(x: 0.2, y: 0.5, width: 0.1, height: 0.05))
      ])

    let source = OCRHintSource(
      provider: mock,
      permissionCheck: { true },
      secureInputCheck: { secureInputLock.withLock { $0 } },
      windowFrameLookup: { windowNumber in
        guard windowNumber == 42 else { return nil }
        return currentWindowLock.withLock { $0 }
      })

    let ctx = makeContext(
      windowFrame: initialWindow, activeWindowNumber: 42, visibleRegions: [initialWindow])
    let targets = try source.discover(in: ctx)
    guard let target = targets.first else {
      return XCTFail("Expected one OCR target")
    }

    // Target frame: x=300..400, y=500..530 -> center (350, 515).
    let preferred = CGPoint(x: target.frame.midX, y: target.frame.midY)
    XCTAssertEqual(preferred.x, 350, accuracy: 0.01)
    XCTAssertEqual(preferred.y, 515, accuracy: 0.01)

    // 1. Unchanged window frame resolves exact click point.
    let same = target.resolvedClickPoint(preferred: preferred)
    XCTAssertEqual(same?.x ?? -1, 350, accuracy: 0.01)
    XCTAssertEqual(same?.y ?? -1, 515, accuracy: 0.01)

    // 2. Relocated window translates click point by (dx, dy).
    currentWindowLock.withLock { $0 = initialWindow.offsetBy(dx: 120, dy: -40) }
    let moved = target.resolvedClickPoint(preferred: preferred)
    XCTAssertEqual(moved?.x ?? -1, 470, accuracy: 0.01)
    XCTAssertEqual(moved?.y ?? -1, 475, accuracy: 0.01)

    // 3. Significantly resized window cancels commit.
    currentWindowLock.withLock { $0 = CGRect(x: 100, y: 200, width: 1200, height: 600) }
    XCTAssertNil(target.resolvedClickPoint(preferred: preferred))

    // 4. Closed / missing window cancels commit.
    currentWindowLock.withLock { $0 = nil }
    XCTAssertNil(target.resolvedClickPoint(preferred: preferred))

    // 5. Secure Input becoming active after capture cancels commit even if window is intact.
    currentWindowLock.withLock { $0 = initialWindow }
    secureInputLock.withLock { $0 = true }
    XCTAssertNil(target.resolvedClickPoint(preferred: preferred))
  }

  func testCustomRemoteProviderExposesRemoteLocality() {
    let remote = MockOCRProvider(id: "custom_remote", locality: .remote)
    let source = OCRHintSource(
      provider: remote, permissionCheck: { true }, secureInputCheck: { false })
    XCTAssertFalse(source.isLocalProvider)
    XCTAssertEqual(source.providerLocality, .remote)
    XCTAssertEqual(source.providerID, "custom_remote")
  }
}

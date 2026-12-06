import AppKit
import CoreGraphics
import FlashCore
import QuartzCore
import XCTest

@testable import flash

final class OverlayRenderingOptimizationTests: XCTestCase {
  private func makeTarget(
    id: String,
    frame: CGRect = CGRect(x: 100, y: 100, width: 60, height: 24),
    role: String = "AXButton",
    providerID: String = "test",
    priority: FlashPriority = .normal
  ) -> JumpTarget {
    JumpTarget(
      id: id, frame: frame, role: role, pid: 42, priority: priority, providerID: providerID)
  }

  private func spriteImage(of layer: CALayer) throws -> CGImage {
    let raw = try XCTUnwrap(layer.contents)
    XCTAssertEqual(CFGetTypeID(raw as CFTypeRef), CGImage.typeID)
    return raw as! CGImage
  }

  private func rgbaBytes(of image: CGImage) -> [UInt8] {
    let width = image.width
    let height = image.height
    var data = [UInt8](repeating: 0, count: width * height * 4)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo =
      CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    data.withUnsafeMutableBytes { ptr in
      if let ctx = CGContext(
        data: ptr.baseAddress,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo)
      {
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      }
    }
    return data
  }

  func testOverlayDidCommitSkipsFilterOnFinalMatchAndZeroMatchCancel() {
    _ = NSApplication.shared
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    defer {
      delegate.overlay.setActiveWindowBorder(around: nil)
      delegate.overlay.hide()
      delegate.overlay.orderOut(nil)
      delegate.overlay.statusBarWindow.orderOut(nil)
    }

    let hints = [
      AssignedHint(target: makeTarget(id: "aa"), label: "aa"),
      AssignedHint(target: makeTarget(id: "ab"), label: "ab"),
      AssignedHint(target: makeTarget(id: "s"), label: "s"),
    ]

    // 0-match mismatch skips overlay.filter and cancels immediately.
    delegate.hintSession.hints = hints
    delegate.hintSession.prefix = ""
    delegate.overlay.display(hints: hints)
    delegate.overlay.hintFilterRenderCount = 0
    delegate.overlayDidCommit(prefix: "z", clickModifiers: [])
    XCTAssertEqual(delegate.overlay.hintFilterRenderCount, 0)
    XCTAssertFalse(delegate.hintSession.isActive)

    // Partial prefix with >1 match filters; final exact match skips filter.
    delegate.hintSession.hints = hints
    delegate.hintSession.prefix = ""
    delegate.hintSession.command = .copyText
    delegate.overlay.display(hints: hints)
    delegate.overlay.hintFilterRenderCount = 0
    delegate.overlayDidCommit(prefix: "a", clickModifiers: [])
    XCTAssertEqual(delegate.overlay.hintFilterRenderCount, 1)
    XCTAssertFalse(delegate.overlay.hintLayers[0].isHidden)
    XCTAssertFalse(delegate.overlay.hintLayers[1].isHidden)
    XCTAssertTrue(delegate.overlay.hintLayers[2].isHidden)

    delegate.overlayDidCommit(prefix: "b", clickModifiers: [])
    XCTAssertEqual(
      delegate.overlay.hintFilterRenderCount, 1,
      "exact final match must skip redundant filter render before commit")
  }

  func testSetModeSurfaceNoOpGuardSkipsRedundantRendersAndBorderRestyles() {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.setActiveWindowBorder(around: nil)
      panel.hide()
      panel.orderOut(nil)
      panel.statusBarWindow.orderOut(nil)
    }

    let window = CGRect(x: 40, y: 40, width: 400, height: 300)
    panel.setActiveWindowBorder(around: window)
    let borderRendersBefore = panel.activeWindowBorderRenderCount

    let normal = ModeSurface(
      label: "NORMAL", style: .normal, barVisible: false, capturesInput: false)
    panel.setModeSurface(normal)
    XCTAssertEqual(panel.modeSurfaceRenderCount, 1)
    XCTAssertEqual(
      panel.activeWindowBorderRenderCount, borderRendersBefore + 1,
      "style change must restyle the border once, not twice")

    // Identical ModeSurface is a pure no-op.
    panel.setModeSurface(normal)
    XCTAssertEqual(panel.modeSurfaceRenderCount, 1)
    XCTAssertEqual(panel.activeWindowBorderRenderCount, borderRendersBefore + 1)

    // Style transition renders once and restyles border once.
    let insert = ModeSurface(
      label: "INSERT", style: .insert, barVisible: false, capturesInput: false)
    panel.setModeSurface(insert)
    XCTAssertEqual(panel.modeSurfaceRenderCount, 2)
    XCTAssertEqual(panel.activeWindowBorderRenderCount, borderRendersBefore + 2)

    // render: false records the surface without marking it rendered, so a
    // following render: true call with the same value still paints.
    let command = ModeSurface(
      label: "COMMAND", style: .command, barVisible: false, capturesInput: false)
    panel.setModeSurface(command, render: false)
    XCTAssertEqual(panel.modeSurfaceRenderCount, 2)
    panel.setModeSurface(command, render: true)
    XCTAssertEqual(panel.modeSurfaceRenderCount, 3)

    // Config change invalidates the rendered flag so the next apply paints.
    panel.overlayConfig.fontSize += 1
    panel.setModeSurface(command, render: true)
    XCTAssertEqual(panel.modeSurfaceRenderCount, 4)
  }

  func testSetActiveWindowBorderSkipsIdenticalUpdatesAndRedundantClears() {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.setActiveWindowBorder(around: nil)
      panel.orderOut(nil)
      panel.statusBarWindow.orderOut(nil)
    }

    // Already hidden: clearing is a no-op.
    panel.setActiveWindowBorder(around: nil)
    XCTAssertEqual(panel.activeWindowBorderRenderCount, 0)

    let frame = CGRect(x: 80, y: 80, width: 500, height: 320)
    panel.setActiveWindowBorder(around: frame)
    XCTAssertEqual(panel.activeWindowBorderRenderCount, 1)

    // Identical frame, style and bands skip path rebuild and sublayer churn.
    let tokenAfterFirst = panel.activeWindowBorderToken
    panel.setActiveWindowBorder(around: frame)
    XCTAssertEqual(panel.activeWindowBorderRenderCount, 1)
    XCTAssertEqual(panel.activeWindowBorderToken, tokenAfterFirst)

    // Moved frame redraws once.
    panel.setActiveWindowBorder(around: frame.offsetBy(dx: 20, dy: 0))
    XCTAssertEqual(panel.activeWindowBorderRenderCount, 2)

    // Clearing removes the border; repeating nil is a no-op.
    panel.setActiveWindowBorder(around: nil)
    let tokenAfterClear = panel.activeWindowBorderToken
    panel.setActiveWindowBorder(around: nil)
    XCTAssertEqual(panel.activeWindowBorderToken, tokenAfterClear)
  }

  func testTapCaptureKeyboardInputSkipsRedundantOrderFront() {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.setActiveWindowBorder(around: nil)
      panel.hide()
      panel.orderOut(nil)
      panel.statusBarWindow.orderOut(nil)
    }

    panel.keyboardCaptureActive = true
    panel.inputMode = .normal
    panel.tapCaptureOrderFrontCount = 0

    // An empty overlay panel stays off screen while the session tap captures keys.
    panel.captureKeyboardInput()
    XCTAssertEqual(panel.tapCaptureOrderFrontCount, 0)
    XCTAssertFalse(panel.isVisible)
    XCTAssertTrue(panel.keyboardCaptureIsActive)

    // Once the overlay actually draws content (e.g. an active-window border),
    // tap capture orders it front once and skips redundant orderFront calls.
    panel.setActiveWindowBorder(around: CGRect(x: 10, y: 10, width: 200, height: 100))
    panel.tapCaptureOrderFrontCount = 0
    panel.orderOut(nil)

    panel.captureKeyboardInput()
    XCTAssertEqual(panel.tapCaptureOrderFrontCount, 1)
    XCTAssertTrue(panel.isVisible)

    // Repeated capture at identical mode and level skips orderFrontRegardless.
    panel.captureKeyboardInput()
    XCTAssertEqual(panel.tapCaptureOrderFrontCount, 1)

    // Switching to transient hints raises window level and re-orders once.
    panel.transientContentVisible = true
    panel.inputMode = .hints
    panel.captureKeyboardInput()
    XCTAssertEqual(panel.tapCaptureOrderFrontCount, 2)
    panel.captureKeyboardInput()
    XCTAssertEqual(panel.tapCaptureOrderFrontCount, 2)

    // Ordering out resets capture state so next capture orders front again.
    panel.orderOut(nil)
    panel.captureKeyboardInput()
    XCTAssertEqual(panel.tapCaptureOrderFrontCount, 3)
  }

  func testIdleCancelOverlayShortCircuitsWithoutReRendering() {
    _ = NSApplication.shared
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    defer {
      delegate.overlay.setActiveWindowBorder(around: nil)
      delegate.overlay.hide()
      delegate.overlay.orderOut(nil)
      delegate.overlay.statusBarWindow.orderOut(nil)
    }

    delegate.overlay.setModeSurface(
      ModeSurface(label: "NORMAL", style: .normal, barVisible: false, capturesInput: false))
    let rendersBefore = delegate.overlay.modeSurfaceRenderCount

    // Idle app switch with no transient overlay performs zero renders.
    delegate.cancelOverlay(departure: .activated(1234))
    XCTAssertEqual(delegate.overlay.modeSurfaceRenderCount, rendersBefore)

    // A transient banner IS torn down by cancelOverlay.
    delegate.overlay.displayBanner("Copied", durationMs: 0)
    XCTAssertTrue(delegate.overlay.hasTransientOverlay)
    delegate.cancelOverlay()
    XCTAssertNil(delegate.overlay.toast)
    XCTAssertFalse(delegate.overlay.hasTransientOverlay)
  }

  func testHasActiveStatusPopupPreviewDoesNotInstantiateStatusPopupController() {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.orderOut(nil)
      panel.statusBarWindow.orderOut(nil)
    }

    XCTAssertFalse(panel.hasInstantiatedStatusPopupController)
    XCTAssertFalse(panel.hasActiveStatusPopupPreview)
    XCTAssertFalse(panel.hasInstantiatedStatusPopupController)

    var style = Config.PopupStyle()
    style.cornerRadius = 12
    panel.popupStyle = style
    panel.setStatusBarModel(FlashStatusBarModel(appText: "App", modeText: "NORMAL", rightText: ""))
    XCTAssertFalse(panel.hasInstantiatedStatusPopupController)
    XCTAssertFalse(panel.hasActiveStatusPopupPreview)
  }

  func testSingleLayerSpriteHintChipsCacheRetinaImagesAndPoolMouseGridCells() throws {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.setActiveWindowBorder(around: nil)
      panel.hide()
      panel.orderOut(nil)
      panel.statusBarWindow.orderOut(nil)
    }

    let hints = [
      AssignedHint(target: makeTarget(id: "a"), label: "a"),
      AssignedHint(target: makeTarget(id: "ab-accent", priority: .important), label: "ab"),
      AssignedHint(target: makeTarget(id: "ab-normal"), label: "ab"),
      AssignedHint(target: makeTarget(id: "abc"), label: "abc"),
    ]
    panel.display(hints: hints)

    XCTAssertEqual(panel.hintLayers.count, 4)
    for layer in panel.hintLayers {
      XCTAssertFalse(layer is CAGradientLayer, "regular/accent chip must be 1 plain CALayer")
      XCTAssertNil(layer.sublayers, "sprite chip must not host a CATextLayer sublayer")
      let image = try spriteImage(of: layer)
      XCTAssertGreaterThan(image.width, 0)
      XCTAssertGreaterThan(image.height, 0)
    }

    let firstNormalImage = try spriteImage(of: panel.hintLayers[0])
    let firstAccentAB = try spriteImage(of: panel.hintLayers[1])
    let firstNormalAB = try spriteImage(of: panel.hintLayers[2])
    // Same-sized normal and accent sprites render distinct pixels (background/border/fg).
    XCTAssertEqual(firstAccentAB.width, firstNormalAB.width)
    XCTAssertEqual(firstAccentAB.height, firstNormalAB.height)
    XCTAssertNotEqual(rgbaBytes(of: firstNormalAB), rgbaBytes(of: firstAccentAB))

    // Filtering prefix swaps to a distinct dimmed-prefix sprite on matching chips.
    panel.filter(prefix: "a", hints: hints)
    let dimmedAccentAB = try spriteImage(of: panel.hintLayers[1])
    XCTAssertFalse(dimmedAccentAB === firstAccentAB)
    XCTAssertNotEqual(rgbaBytes(of: firstAccentAB), rgbaBytes(of: dimmedAccentAB))

    // Re-displaying reuses cached CGImage sprites by pointer identity.
    panel.display(hints: hints)
    let secondNormalImage = try spriteImage(of: panel.hintLayers[0])
    XCTAssertTrue(secondNormalImage === firstNormalImage)

    // Switching dark appearance invalidates the palette and sprite cache.
    var config = panel.overlayConfig
    config.dark.hintBGTop = "#112233"
    config.dark.hintBGBottom = "#112233"
    panel.overlayConfig = config
    panel.darkAppearance = true
    panel.display(hints: hints)
    let darkNormalImage = try spriteImage(of: panel.hintLayers[0])
    XCTAssertFalse(darkNormalImage === firstNormalImage)
    XCTAssertNotEqual(rgbaBytes(of: firstNormalImage), rgbaBytes(of: darkNormalImage))

    // Mouse-grid cells pool both the CAGradientLayer backdrop and its nested sprite chip.
    let gridHints = [
      AssignedHint(
        target: makeTarget(
          id: "g0", frame: CGRect(x: 0, y: 0, width: 120, height: 80),
          role: MouseGrid.cellRole, providerID: "mouse_grid"),
        label: "q"),
      AssignedHint(
        target: makeTarget(
          id: "g1", frame: CGRect(x: 120, y: 0, width: 120, height: 80),
          role: MouseGrid.previewCellRole, providerID: "mouse_grid"),
        label: "qw"),
      AssignedHint(
        target: makeTarget(
          id: "g2", frame: CGRect(x: 240, y: 0, width: 18, height: 16),
          role: MouseGrid.finalChipRole, providerID: "mouse_grid"),
        label: "e"),
    ]
    panel.display(hints: gridHints)
    let cell0 = try XCTUnwrap(panel.hintLayers[0] as? CAGradientLayer)
    let cell0Label = try XCTUnwrap(cell0.sublayers?.first)
    XCTAssertFalse(cell0Label is CAGradientLayer)
    XCTAssertNil(cell0Label.sublayers)
    XCTAssertNotNil(cell0Label.contents)
    XCTAssertFalse(panel.hintLayers[2] is CAGradientLayer)
    XCTAssertNil(panel.hintLayers[2].sublayers)

    panel.recycleAll()
    XCTAssertGreaterThanOrEqual(panel.mouseGridCellLayerPool.count, 2)
    panel.display(hints: gridHints)
    XCTAssertTrue(
      panel.hintLayers[0] === cell0 || panel.hintLayers[1] === cell0,
      "recycled mouse-grid cell layer must be reused from the pool")
  }

  func testWindowSwitcherReusesPooledLayersAndCachesFontMetrics() throws {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.setActiveWindowBorder(around: nil)
      panel.hide()
      panel.orderOut(nil)
      panel.statusBarWindow.orderOut(nil)
    }

    let rows = ["D", "S", "F"].enumerated().map { index, label in
      WindowSwitcherDisplay.Row(
        label: label, app: "App \(index)", title: "Window Title \(index)",
        badge: index == 2 ? "minimized" : nil, icon: nil)
    }
    panel.displayWindowSwitcher(.init(rows: rows, selection: 0, typed: "", anchor: nil))
    let firstBox = try XCTUnwrap(panel.contentLayer.sublayers?.first { $0.cornerRadius == 10 })
    let firstSublayers = firstBox.sublayers ?? []
    let measuresAfterFirst = panel.windowSwitcherPool.widthMeasureCount
    XCTAssertGreaterThan(measuresAfterFirst, 0)

    panel.displayWindowSwitcher(.init(rows: rows, selection: 1, typed: "", anchor: nil))
    let secondBox = try XCTUnwrap(panel.contentLayer.sublayers?.first { $0.cornerRadius == 10 })
    let secondSublayers = secondBox.sublayers ?? []
    XCTAssertTrue(firstBox === secondBox, "switcher box layer must be reused")
    XCTAssertEqual(firstSublayers.count, secondSublayers.count)
    let firstChips = firstSublayers.filter { $0 is CAGradientLayer }
    let secondChips = secondSublayers.filter { $0 is CAGradientLayer }
    for (a, b) in zip(firstChips, secondChips) {
      XCTAssertTrue(a === b, "row chip layers must be reused across redraws")
    }
    XCTAssertEqual(
      panel.windowSwitcherPool.widthMeasureCount, measuresAfterFirst,
      "repeated redraw with identical row strings must hit the width cache")
  }

  func testHideIsFastNoOpWhenNothingTransientIsVisible() {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.setActiveWindowBorder(around: nil)
      panel.hide()
      panel.orderOut(nil)
      panel.statusBarWindow.orderOut(nil)
    }

    panel.setModeSurface(
      ModeSurface(label: "NORMAL", style: .normal, barVisible: false, capturesInput: false))
    let rendersBefore = panel.modeSurfaceRenderCount

    panel.hide()
    XCTAssertEqual(
      panel.modeSurfaceRenderCount, rendersBefore,
      "hide() with no transient overlay must not re-render persistent content")

    panel.display(hints: [AssignedHint(target: makeTarget(id: "a"), label: "a")])
    XCTAssertTrue(panel.hasTransientOverlay)
    let rendersBeforeSuppress = panel.modeSurfaceRenderCount
    panel.hide(renderPersistent: false)
    XCTAssertFalse(panel.hasTransientOverlay)
    XCTAssertFalse(panel.hasRenderedModeSurface)
    XCTAssertEqual(
      panel.modeSurfaceRenderCount, rendersBeforeSuppress,
      "hide(renderPersistent: false) leaves rendering to the caller's single pass")
  }

  func testPrewarmHintChipSpritesPopulatesCacheOffMainAndReusesPointerIdentity() throws {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.setActiveWindowBorder(around: nil)
      panel.hide()
      panel.orderOut(nil)
      panel.statusBarWindow.orderOut(nil)
    }

    let labels = OverlayPanel.prewarmHintLabels(from: "asdf", maxTwoCharCount: 6)
    XCTAssertEqual(labels, ["A", "S", "D", "F", "AA", "AS", "AD", "AF", "SA", "SS"])

    let spec = panel.currentResolvedPalette().spriteSpec
    let scale = panel.backingScaleFactor > 0 ? panel.backingScaleFactor : 2
    let scaleBucket = Int((scale * 100).rounded())
    let gen = panel.hintChipPrewarmGeneration.withLock { state -> UInt64 in
      state &+= 1
      return state
    }

    let done = expectation(description: "background prewarm")
    DispatchQueue.global(qos: .utility).async {
      OverlayPanel.rasterizePrewarmSprites(
        labels: labels,
        scales: [scale],
        spec: spec,
        generation: gen,
        generationLock: panel.hintChipPrewarmGeneration,
        cacheLock: panel.hintChipSpriteCacheLock)
      done.fulfill()
    }
    wait(for: [done], timeout: 5)

    let prewarmedA: CGImage? = panel.hintChipSpriteCacheLock.withLock { state in
      state.cache[
        OverlayPanel.HintChipSpriteKey(
          display: "A", typedPrefixLen: 0, style: .normal, scaleBucket: scaleBucket)]
    }
    let unwrappedA = try XCTUnwrap(prewarmedA)

    panel.display(hints: [AssignedHint(target: makeTarget(id: "a"), label: "a")])
    let renderedA = try spriteImage(of: panel.hintLayers[0])
    XCTAssertTrue(
      renderedA === unwrappedA,
      "display(hints:) must reuse the pre-rasterized CGImage sprite directly")
  }

  func testPredictedNormalEvaluationIsReusedOnCommit() throws {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.setActiveWindowBorder(around: nil)
      panel.hide()
      panel.orderOut(nil)
      panel.statusBarWindow.orderOut(nil)
    }
    panel.inputMode = .normal
    panel.normalModeMappings = Config.default.mode.compiledNormal

    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [],
        timestamp: 123.45,
        windowNumber: 0,
        context: nil,
        characters: "f",
        charactersIgnoringModifiers: "f",
        isARepeat: false,
        keyCode: 3))

    let predicted = panel.predictHyperOrNormalAction(
      for: event,
      effectiveMode: .normal,
      currentSpeculative: nil,
      hyperMatcher: nil,
      leaderAtom: nil,
      sequenceTimeoutMs: 1_000,
      whichKeyShown: false,
      mappingAction: { _ in nil })
    XCTAssertNotNil(predicted)
    XCTAssertNotNil(panel.predictedNormalEvaluation)

    let committed = panel.evaluateNormalModeTransition(for: event, commitState: true)
    XCTAssertEqual(committed.action, predicted)
    XCTAssertNil(panel.predictedNormalEvaluation, "cached prediction must be consumed on commit")
  }

  func testScrollGestureRefreshSignalClassifiesTrackpadAndWheelPhases() {
    XCTAssertNil(
      OverlayPanel.scrollGestureRefreshSignal(phase: .changed, momentumPhase: [], hasDelta: true))
    XCTAssertNil(
      OverlayPanel.scrollGestureRefreshSignal(phase: [], momentumPhase: .changed, hasDelta: true))
    XCTAssertEqual(
      OverlayPanel.scrollGestureRefreshSignal(phase: .began, momentumPhase: [], hasDelta: true),
      .active)
    XCTAssertEqual(
      OverlayPanel.scrollGestureRefreshSignal(phase: [], momentumPhase: .began, hasDelta: true),
      .active)
    XCTAssertEqual(
      OverlayPanel.scrollGestureRefreshSignal(phase: .ended, momentumPhase: [], hasDelta: false),
      .settleDebounced)
    XCTAssertEqual(
      OverlayPanel.scrollGestureRefreshSignal(phase: [], momentumPhase: .ended, hasDelta: false),
      .ended)
    XCTAssertEqual(
      OverlayPanel.scrollGestureRefreshSignal(phase: [], momentumPhase: [], hasDelta: true),
      .settleDebounced)
    XCTAssertNil(
      OverlayPanel.scrollGestureRefreshSignal(phase: [], momentumPhase: [], hasDelta: false))
  }
}

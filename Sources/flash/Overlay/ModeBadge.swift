import AppKit
import FlashCore
import QuartzCore

enum StatusBarHintSnapshot {
  case live
  case held(FlashStatusBarModel?)

  mutating func receive(_ model: FlashStatusBarModel) -> Bool {
    guard case .held = self else { return true }
    self = .held(model)
    return false
  }

  mutating func release() -> FlashStatusBarModel? {
    guard case .held(let pending) = self else { return nil }
    self = .live
    return pending
  }
}

/// The advanced-mode status bar (NORMAL / INSERT / COMMAND). When advanced
/// mode is configured it stays on screen continuously; otherwise it's
/// hidden. The historical "mode badge" identifiers now refer to this
/// status-bar layer to keep the surrounding overlay code stable.
extension OverlayPanel {
  static let statusBarEdgePadding: CGFloat = 13

  /// The one write path for what the overlay shows for the mode; only the
  /// mode executor calls it. `render: false` records the surface without
  /// painting it, for command entry, whose first paint (`displayCommandLine`)
  /// follows in the same turn.
  func setModeSurface(_ surface: ModeSurface, render: Bool = true) {
    let staleCommandSurface =
      surface.style != .command && (commandPromptVisible || candidateFinderResultsVisible)
    guard
      surface != modeSurface
        || (render && !hasRenderedModeSurface)
        || staleCommandSurface
    else { return }
    FlashLog.trace(
      "[overlay] set_mode_surface label=\(surface.label) style=\(surface.style) "
        + "bar=\(surface.barVisible) capture=\(surface.capturesInput) input=\(inputMode)")
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let previous = modeSurface
    modeSurface = surface
    if surface.style != .command {
      commandPromptVisible = false
      hideCommandTextField()
      clearCandidateFinderResults()
    }
    if render {
      renderModeSurface()
    } else {
      hasRenderedModeSurface = false
      if previous.style != surface.style { restyleActiveWindowBorder() }
    }
  }

  /// Paint the current `modeSurface`: the bar window (when the bar is enabled),
  /// the command prompt and its results (when shown), the focus border and any
  /// toast, then capture or order the panel.
  func renderModeSurface(forceStatusBarOrderFront: Bool = false) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    guard transientContentVisible else {
      renderPersistentContent(forceStatusBarOrderFront: forceStatusBarOrderFront)
      return
    }
    hasRenderedModeSurface = true
    modeSurfaceRenderCount &+= 1
    // Hint chips are up: keep them, and restack the persistent layers above.
    var sublayers = contentLayer.sublayers ?? []
    let frame = ensurePanelFrame()
    if modeSurface.barVisible {
      configureModeBadge(panelFrame: frame)
    } else {
      hideStatusBarClickWindows()
      setStatusBarPaintedBands([])
    }
    syncStatusBarWindow(forceOrderFront: forceStatusBarOrderFront)
    syncActiveWindowBorderStyle(panelFrame: frame)
    sublayers.removeAll { $0 === commandPromptLayer || $0 === candidateFinderResultsLayer }
    appendCommandSurfaceLayers(to: &sublayers, panelFrame: frame)
    appendActiveWindowBorderLayerIfNeeded(to: &sublayers)
    appendToastLayerIfNeeded(to: &sublayers)
    contentLayer.sublayers = sublayers
    if modeSurface.capturesInput {
      captureKeyboardInput()
    } else {
      refreshWindowLevelForCurrentContent()
    }
  }

  /// Configure and stack the command prompt and its results, each only while
  /// shown; neither depends on the bar being enabled.
  private func appendCommandSurfaceLayers(to sublayers: inout [CALayer], panelFrame: CGRect) {
    if commandPromptVisible {
      configureCommandPrompt(panelFrame: panelFrame)
      sublayers.append(commandPromptLayer)
    }
    if candidateFinderResultsVisible {
      configureCandidateFinderResults(panelFrame: panelFrame)
      sublayers.append(candidateFinderResultsLayer)
    }
  }

  /// Repaint only the editable command surface after a keystroke. The status
  /// bars, click windows, panel ordering, and application activation are stable
  /// for the lifetime of the command field and must not be rebuilt per edit.
  func refreshCommandLineContentInPlace() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    let panelFrame = frame
    configureCommandPrompt(panelFrame: panelFrame)
    if candidateFinderResultsVisible {
      configureCandidateFinderResults(panelFrame: panelFrame)
    }
    var sublayers = contentLayer.sublayers ?? []
    if commandPromptVisible,
      !sublayers.contains(where: { $0 === commandPromptLayer })
    {
      sublayers.append(commandPromptLayer)
    }
    if candidateFinderResultsVisible {
      if !sublayers.contains(where: { $0 === candidateFinderResultsLayer }) {
        sublayers.append(candidateFinderResultsLayer)
      }
    } else {
      sublayers.removeAll { $0 === candidateFinderResultsLayer }
    }
    appendToastLayerIfNeeded(to: &sublayers)
    contentLayer.sublayers = sublayers
  }

  /// Reassert NORMAL capture without relaying out the persistent status bar or
  /// querying window geometry. `modeSurface.capturesInput` is owned solely by
  /// `setModeSurface` (derived from `ModeState`); with the session tap live,
  /// routing is already `.normal`, and the key-window fallback still needs the
  /// full call.
  func recaptureNormalModeKeyboardInput() {
    guard modeSurface.capturesInput else { return }
    guard !keyboardCaptureActive else { return }
    captureKeyboardInput()
  }

  func setStatusBarModel(_ model: FlashStatusBarModel) {
    guard statusBarHintSnapshot.receive(model) else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer {
      CATransaction.commit()
      statusBarDidChange?()
    }

    statusBarModel = model
    statusBarPopupTexts = model.popupTexts
    statusBarPopupDocuments = model.popupDocuments
    _statusPopupController?.stageStandalone(model.popupDocuments)
    statusBarLayoutRevision &+= 1
    guard modeSurface.barVisible || commandPromptVisible || candidateFinderResultsVisible else {
      return
    }
    let frame = ensurePanelFrame()
    if modeSurface.barVisible { configureModeBadge(panelFrame: frame) }
    if commandPromptVisible {
      configureCommandPrompt(panelFrame: frame)
    }
    if candidateFinderResultsVisible {
      configureCandidateFinderResults(panelFrame: frame)
    }
    // A published model must reach the screen: if the bar layer lost its
    // parent or the bar window is not on screen, re-host the layers and
    // re-order the window instead of waiting for the next mode transition.
    if modeSurface.barVisible, modeBadgeLayer.superlayer == nil || !statusBarWindow.isVisible {
      FlashLog.warn(
        "[statusbar] reattach layer_attached=\(modeBadgeLayer.superlayer != nil) "
          + "window_visible=\(statusBarWindow.isVisible)")
      syncStatusBarWindow()
    }
  }

  func captureStatusBarHintSnapshot() {
    statusBarHintSnapshot = .held(nil)
  }

  func releaseStatusBarHintSnapshot() {
    if let pending = statusBarHintSnapshot.release() { setStatusBarModel(pending) }
  }

  /// Re-anchor, re-order and repaint the bar after a space change, a wake, an
  /// unlock, or the bar window coming back on screen. Display geometry may have
  /// changed without `didChangeScreenParameters`, the bar window's z-order is
  /// only reasserted by `orderFrontRegardless`, and text drawn before the bar
  /// went off screen is redrawn rather than trusted: a render only redraws
  /// the runs whose value changed.
  func reassertStatusBar(reason: String) {
    guard modeSurface.barVisible else { return }
    FlashLog.trace("[statusbar] reassert reason=\(reason)")
    primaryStatusBarSurface.invalidateDrawnRuns()
    for bar in secondaryStatusBars { bar.invalidateDrawnRuns() }
    lastModeBadgeLayoutStamp = nil
    OverlayPanel.invalidateScreenSnapshot()
    renderModeSurface(forceStatusBarOrderFront: true)
  }

  /// Each display-change recovery pass re-reads the native menu bars before it
  /// snapshots the window slots. The bars can finish moving after the
  /// notification's own measurement, and re-anchoring the bar here keeps it on
  /// the same band as the slots rather than on that transitional reading.
  func settleNativeMenuBarHeights() {
    guard Self.remeasureNativeMenuBars() else { return }
    FlashLog.debug(
      "[statusbar] native_menu_bar_settled heights="
        + Self.currentScreenSnapshot().nativeMenuBarHeights
        .map { "\(NSStringFromRect($0.screenFrame))=\($0.height)" }.joined(separator: " "))
    statusBarDidChangeScreenParameters()
  }

  /// Rebuild the panel's layers from the persistent content alone (no hint
  /// chips): the focus border, the command surface and any toast. The panel
  /// stays ordered in only while it draws content or owns the key-window
  /// capture fallback (the status bar lives in its own `StatusBarWindow`).
  func renderPersistentContent(forceStatusBarOrderFront: Bool = false) {
    hasRenderedModeSurface = true
    modeSurfaceRenderCount &+= 1
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    let frame = ensurePanelFrame()
    if modeSurface.barVisible {
      configureModeBadge(panelFrame: frame)
    } else {
      hideStatusBarClickWindows()
      setStatusBarPaintedBands([])
    }
    syncStatusBarWindow(forceOrderFront: forceStatusBarOrderFront)
    syncActiveWindowBorderStyle(panelFrame: frame)
    var sublayers: [CALayer] = []
    appendActiveWindowBorderLayerIfNeeded(to: &sublayers)
    appendCommandSurfaceLayers(to: &sublayers, panelFrame: frame)
    appendToastLayerIfNeeded(to: &sublayers)
    contentLayer.sublayers = sublayers.isEmpty ? nil : sublayers
    if modeSurface.capturesInput {
      captureKeyboardInput()
    } else if !sublayers.isEmpty || clickFeedbackRingsInFlight > 0 || dictationPillVisible {
      if isKeyWindow {
        orderOut(nil)
      }
      let previousLevel = level
      refreshWindowLevelForCurrentContent()
      if !isVisible || level != previousLevel {
        orderFrontRegardless()
      }
    } else {
      orderOut(nil)
    }
  }

  /// Re-lay-out the status bar after a display reconfiguration (a monitor
  /// plugged or unplugged). The primary bar anchors to the screen at origin (0, 0), and the
  /// panel window spans the union of all screens; when a display disappears
  /// both of those move, leaving the bar stranded on coordinates that no longer
  /// exist — which reads as the status bar vanishing from the Mac. The caller
  /// invalidates the screen snapshot first; re-issuing the current badge state
  /// rebuilds the union panel frame, re-lays-out the bar across the surviving
  /// screens (pruning bars for removed displays and adding them for new ones),
  /// and re-orders the panel back into view.
  func statusBarDidChangeScreenParameters() {
    // Lay the bar out first so an open popup can hang from the label's new
    // rect on the new visible frame. Hiding it left a pinned terminal on the
    // coordinates of the display that just changed size.
    renderModeSurface()
    if let popup = _statusPopupController, popup.presentation.isStandalone {
      let snapshot = Self.currentScreenSnapshot()
      let centre = CGPoint(
        x: popup.frame.midX, y: popup.frame.midY)
      let screen =
        snapshot.screens.first { $0.frame.contains(centre) }
        ?? snapshot.screens.first { $0.frame.intersects(popup.frame) }
        ?? snapshot.screens.first { $0.frame == snapshot.mainFrame } ?? snapshot.screens.first
      if let screen {
        popup.repositionStandalone(visibleFrame: screen.visibleFrame)
      }
    }
    // Hidden popups sized in percentages refit to the new geometry.
    statusTerminals.refitHidden(excluding: _statusPopupController?.visibleNames ?? [])
  }

  func orderOutIfNoPersistentContent() {
    guard
      !transientContentVisible,
      toast == nil,
      !modeSurface.capturesInput || tapCapturesInput,
      !commandPromptVisible,
      !candidateFinderResultsVisible,
      activeWindowBorderFrame == nil,
      clickFeedbackRingsInFlight == 0,
      !dictationPillVisible
    else { return }
    orderOut(nil)
  }

  /// Transient renders (hints, banners, alerts) rebuild `contentLayer.sublayers`
  /// from scratch: keep the bar window in step and append the command prompt /
  /// candidate layers that stack above the transient content.
  func syncStatusBarForTransientRender(
    appendingPromptLayersTo sublayers: inout [CALayer], panelFrame: CGRect
  ) {
    if modeSurface.barVisible {
      configureModeBadge(panelFrame: panelFrame)
      syncStatusBarWindow()
    }
    appendCommandSurfaceLayers(to: &sublayers, panelFrame: panelFrame)
  }

  /// Replace the displayed mode-pill text with `text` while dictation is active,
  /// keeping `modeSurface.style` (and therefore the pill's color palette) intact.
  /// Passing an empty string restores `modeSurface.label` and clears `visual`.
  func setModeDictationText(_ text: String, visual: ModePillDictationVisual = .none) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedVisual: ModePillDictationVisual = trimmed.isEmpty ? .none : visual
    guard modeDictationText != trimmed || modeDictationVisual != resolvedVisual else { return }
    modeDictationText = trimmed
    modeDictationVisual = resolvedVisual
    guard modeSurface.barVisible else { return }
    renderModeSurface()
  }

  /// Everything `configureModeBadge` reads, so an unchanged input set skips
  /// the per-screen relayout. Model, popup, label, config, and screen changes
  /// bump `statusBarLayoutRevision` / `screenSnapshotRevision`; the remaining
  /// inputs are cheap values compared directly.
  struct ModeBadgeLayoutStamp: Equatable {
    var text: String
    var dictationText: String
    var dictationVisual: ModePillDictationVisual
    var style: OverlayModeBadgeStyle
    var visible: Bool
    var panelFrame: CGRect
    var layoutRevision: UInt64
    var screenRevision: UInt64
  }

  private func configureModeBadge(panelFrame: CGRect) {
    let stamp = ModeBadgeLayoutStamp(
      text: modeSurface.label, dictationText: modeDictationText,
      dictationVisual: modeDictationVisual, style: modeSurface.style,
      visible: modeSurface.barVisible, panelFrame: panelFrame,
      layoutRevision: statusBarLayoutRevision, screenRevision: Self.screenSnapshotRevision)
    guard stamp != lastModeBadgeLayoutStamp else { return }
    lastModeBadgeLayoutStamp = stamp
    configureModeBadge(
      panelFrame: panelFrame,
      screenSnapshot: Self.currentScreenSnapshot())
  }

  /// The status-bar surface layout with display geometry supplied explicitly.
  /// Production passes the cached WindowServer snapshot; tests pass a stable
  /// synthetic screen so notch behavior and lane boundaries are deterministic.
  func configureModeBadge(panelFrame: CGRect, screenSnapshot snapshot: ScreenSnapshot) {
    let fontSize = Self.statusBarFontSize(overlayFontSize: CGFloat(overlayConfig.fontSize))
    let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
    let visible = snapshot.mainVisibleFrame
    let fallbackMainFrame = snapshot.mainFrame ?? visible
    let fallbackMainNotch =
      snapshot.screens.first(where: { $0.frame == snapshot.mainFrame })?.notch ?? nil
    let mainFrame: CGRect
    let mainScale: CGFloat
    let mainNotch: CGRect?
    let extras =
      statusBarMonitor == .all
      ? snapshot.screens.filter { $0.frame != snapshot.mainFrame }
      : []
    switch statusBarMonitor {
    case .all, .primary:
      mainFrame = fallbackMainFrame
      mainScale = snapshot.mainScale
      mainNotch = fallbackMainNotch
    case .index(let number):
      let ordered = snapshot.screens.sorted { lhs, rhs in
        if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
        return lhs.frame.maxY > rhs.frame.maxY
      }
      if ordered.indices.contains(number - 1) {
        let chosen = ordered[number - 1]
        mainFrame = chosen.frame
        mainScale = chosen.scale
        mainNotch = chosen.notch
      } else {
        mainFrame = fallbackMainFrame
        mainScale = snapshot.mainScale
        mainNotch = fallbackMainNotch
      }
    }
    while secondaryStatusBars.count > extras.count {
      secondaryStatusBars.removeLast().backgroundLayer.removeFromSuperlayer()
    }
    while secondaryStatusBars.count < extras.count {
      secondaryStatusBars.append(NativeStatusBarSurface())
    }
    var interactions: [StatusBarScreenInteractions] = []
    let mainHeight = snapshot.statusBarHeight(forScreenFrame: mainFrame)
    let mainBand = CGRect(
      x: mainFrame.minX, y: mainFrame.maxY - mainHeight, width: mainFrame.width, height: mainHeight)
    let extraEntries:
      [(
        surface: NativeStatusBarSurface, screen: CGRect, scale: CGFloat, notch: CGRect?,
        band: CGRect
      )] =
        zip(secondaryStatusBars, extras).map { surface, screen in
          let height = snapshot.statusBarHeight(forScreenFrame: screen.frame)
          let band = CGRect(
            x: screen.frame.minX, y: screen.frame.maxY - height, width: screen.frame.width,
            height: height)
          return (surface, screen.frame, screen.scale, screen.notch, band)
        }
    let bands = [mainBand] + extraEntries.map(\.band)
    let barWindowFrame = Self.statusBarWindowFrame(for: bands)
    applyStatusBarWindowFrame(barWindowFrame)
    let document = statusBarModel.document
    func configure(
      _ surface: NativeStatusBarSurface, screen: CGRect, scale: CGFloat, notch: CGRect?,
      band: CGRect
    ) {
      let barFrame = Self.statusBarFrame(
        screenFrame: screen, height: band.height, panelFrame: barWindowFrame)
      let displayedModeText =
        modeDictationText.isEmpty ? modeSurface.label : modeDictationText
      surface.render(
        document: document, barFrame: barFrame,
        screenFrame: screen, scale: scale, notch: notch, font: font, labels: modeLabels,
        palette: modeBadgePalette(), modeStyle: modeSurface.style, modeText: displayedModeText,
        isDictating: !modeDictationText.isEmpty,
        dictationVisual: modeDictationVisual,
        notchWidth: snapshot.referenceNotchWidth)
      let hits = surface.interactionRects(
        panelFrame: barWindowFrame, popupTexts: statusBarPopupTexts,
        popupDocuments: statusBarPopupDocuments)
      interactions.append(
        .init(
          screenFrame: screen, links: hits.links, popups: hits.popups, hints: hits.hints,
          cycles: hits.cycles))
    }
    configure(
      primaryStatusBarSurface, screen: mainFrame, scale: mainScale, notch: mainNotch,
      band: mainBand)
    let stats = primaryStatusBarSurface.lastRenderStats
    FlashLog.trace(
      "[statusbar] render visible=\(stats.visible) changed=\(stats.changed) "
        + "crossfade=\(stats.crossfades) cycle=\(stats.cycles) "
        + "columns=\(primaryStatusBarSurface.availableColumns)")
    if primaryStatusBarSurface.visibleRuns.isEmpty,
      document.runs.contains(where: { !$0.isStyleBoundary && !$0.text.isEmpty })
    {
      FlashLog.warn(
        "[statusbar] empty_render screens=\(snapshot.screens.count) "
          + "main=\(NSStringFromRect(mainFrame)) visible=\(NSStringFromRect(visible)) "
          + "panel=\(NSStringFromRect(panelFrame)) columns=\(primaryStatusBarSurface.availableColumns) "
          + "notch=\(mainNotch.map(NSStringFromRect) ?? "none")")
    }
    for entry in extraEntries {
      configure(
        entry.surface, screen: entry.screen, scale: entry.scale, notch: entry.notch,
        band: entry.band)
    }
    if modeSurface.barVisible {
      statusBarInteractionsByScreen = interactions
      // Click windows cover exactly the bands just painted.
      syncStatusBarClickWindows(
        bandRects: bands, links: interactions.flatMap(\.links),
        popups: interactions.flatMap(\.popups), cycles: interactions.flatMap(\.cycles))
      setStatusBarPaintedBands(bands)
    } else {
      statusBarInteractionsByScreen = []
      hideStatusBarClickWindows()
      setStatusBarPaintedBands([])
    }
  }

  static var statusBarNotchMargin: CGFloat { CGFloat(FlashTunables.statusBarNotchMargin) }

  static func modeBadgeWidth(
    labels: Config.Mode.Labels,
    currentText _: String,
    fontSize: CGFloat
  ) -> CGFloat {
    max(fontSize + 18, CGFloat(labels.longestCount) * fontSize * 0.66 + 16)
  }

  static func statusBarFontSize(overlayFontSize _: CGFloat) -> CGFloat {
    // `[statusbar] font_size`; the overlay hint size never applied here
    // (the parameter survives only for call-site stability).
    CGFloat(FlashTunables.statusBarFontSize)
  }

  static func modeIndicatorFontSize(statusBarFontSize: CGFloat) -> CGFloat {
    statusBarFontSize
  }

  /// The top band a status bar occupies on a screen: the band macOS reserves
  /// above `visibleFrame` (the native menu bar, when it is not auto-hidden),
  /// or the display's measured native menu bar, whichever is taller.
  static func nativeStatusBarHeight(
    screenFrame: CGRect,
    visibleFrame: CGRect,
    fallbackHeight: CGFloat
  ) -> CGFloat {
    let reservedTopBand = max(0, screenFrame.maxY - visibleFrame.maxY)
    return max(reservedTopBand, max(0, fallbackHeight))
  }

  /// The bar's frame in panel coordinates: `height` points along the top of
  /// `screenFrame`. `height` comes from `ScreenSnapshot.statusBarHeight`, the
  /// one value `window move` also reserves.
  static func statusBarFrame(screenFrame: CGRect, height: CGFloat, panelFrame: CGRect) -> CGRect {
    CGRect(
      x: screenFrame.minX - panelFrame.minX,
      y: screenFrame.maxY - height - panelFrame.minY,
      width: screenFrame.width,
      height: height)
  }
}

extension OverlayPanel {
  func refreshWindowLevelForCurrentContent() {
    let target = Self.windowLevelForOverlayContent(
      inputMode: inputMode,
      commandPromptVisible: commandPromptVisible,
      candidateFinderResultsVisible: candidateFinderResultsVisible,
      transientContentVisible: transientContentVisible || toast != nil
        || clickFeedbackRingsInFlight > 0 || dictationPillVisible)
    if level != target {
      level = target
    }
  }

  static func windowLevelForOverlayContent(
    inputMode: OverlayInputMode,
    commandPromptVisible: Bool,
    candidateFinderResultsVisible: Bool,
    transientContentVisible: Bool
  ) -> NSWindow.Level {
    if transientContentVisible
      || commandPromptVisible
      || candidateFinderResultsVisible
      || inputMode == .commandLine
    {
      return transientOverlayWindowLevel
    }
    return persistentStatusWindowLevel
  }

}

import AppKit
import CoreText
import FlashCore
import QuartzCore
import os

/// The hint-chip render path: renders each `AssignedHint` onto a single pooled
/// `CALayer` backed by a cached Retina `CGImage` chip sprite, dims matched
/// prefixes on every keystroke (`filter`) via sprite swaps, recycles layers
/// into pools, and resolves per-screen backing scales for crisp 1pt borders on
/// mixed-DPI setups.
///
/// Mouse-grid cells pair a pooled tinted `CAGradientLayer` backdrop with a
/// pooled single-layer chip sprite for the centred label.
extension OverlayPanel {
  nonisolated static let maxHintChipSpriteCacheCount = 2048

  func display(hints: [AssignedHint]) {
    FlashLog.trace("[overlay] display hints=\(hints.count) input=\(inputMode)")
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer {
      captureKeyboardInput()
      CATransaction.commit()
    }

    let snapshot = OverlayPanel.currentScreenSnapshot()
    let frame = snapshot.unionFrame
    applyPanelFrame(frame)

    recycleAll()
    hideSelectionMarker()
    hideSearchHUD()
    transientContentVisible = true
    commandPromptVisible = false

    let palette = currentResolvedPalette()
    let gridTints = currentMouseGridTints()
    // `[overlay] hint_placement` moves target chips, kept inside status-bar-safe
    // display bounds with O(N) spatial-hash collision avoidance; grid cells keep
    // their own geometry and status-bar chips clamp to their display and seed first.
    let placement = overlayConfig.hintPlacement
    let barVisible = modeSurface.barVisible
    let screenBounds: [HintBadgeLayout.ScreenBounds] = snapshot.screens.map { s in
      HintBadgeLayout.ScreenBounds(
        frame: s.frame,
        topInset: barVisible ? snapshot.statusBarHeight(forScreenFrame: s.frame) : 0)
    }
    let panelOrigin = frame.origin
    let screensInPanel: [(scale: CGFloat, panelRect: CGRect)] = snapshot.screens.map { s in
      let r = CGRect(
        x: s.frame.minX - panelOrigin.x,
        y: s.frame.minY - panelOrigin.y,
        width: s.frame.width,
        height: s.frame.height
      )
      return (s.scale, r)
    }
    let singleDisplayScale: CGFloat? =
      screensInPanel.count == 1 ? screensInPanel[0].scale : nil
    let fallbackScale = snapshot.mainScale
    let chipHeight = palette.chipHeight
    let chipFrames = HintBadgeLayout.layout(
      hints: hints,
      placement: placement,
      screens: screenBounds
    ) { hint in
      CGSize(width: palette.chipWidth(forLength: hint.display.count), height: chipHeight)
    }

    let debugEnabled = debugConfig.showHintsBounds
    if debugEnabled {
      debugShapeLayer.strokeColor =
        (nsColor(fromHex: debugConfig.hintsBoundsFG) ?? NSColor.systemPink).cgColor
      debugShapeLayer.fillColor =
        (nsColor(fromHex: debugConfig.hintsBoundsBG) ?? NSColor.clear).cgColor
    }
    lastTargetLocalRects.removeAll(keepingCapacity: true)
    if debugEnabled {
      lastTargetLocalRects.reserveCapacity(hints.count)
    }

    var newSublayers: [CALayer] = []
    newSublayers.reserveCapacity(hints.count + 4)
    if debugEnabled {
      newSublayers.append(debugShapeLayer)
    }
    syncStatusBarForTransientRender(appendingPromptLayersTo: &newSublayers, panelFrame: frame)

    hintLayers.reserveCapacity(hints.count)
    displayedHintMeta.reserveCapacity(hints.count)

    for (idx, hint) in hints.enumerated() {
      guard let chipGlobal = chipFrames[idx] else { continue }
      let targetFrame = hint.target.frame
      let isMouseGridHint = hint.target.providerID == "mouse_grid"
      let isMouseGridFinalChip =
        isMouseGridHint && hint.target.role == MouseGrid.finalChipRole
      let gridAppearance = MouseGrid.Appearance.of(role: hint.target.role)
      if debugEnabled {
        lastTargetLocalRects.append(
          CGRect(
            x: targetFrame.minX - frame.minX,
            y: targetFrame.minY - frame.minY,
            width: targetFrame.width,
            height: targetFrame.height))
      }

      let chipW = palette.chipWidth(forLength: hint.display.count)
      let chipLocal = CGRect(
        x: chipGlobal.minX - frame.minX,
        y: chipGlobal.minY - frame.minY,
        width: chipGlobal.width,
        height: chipGlobal.height
      )
      let chipScale: CGFloat
      if let single = singleDisplayScale {
        chipScale = single
      } else {
        let chipMid = CGPoint(x: chipLocal.midX, y: chipLocal.midY)
        var resolved = fallbackScale
        for sp in screensInPanel where sp.panelRect.contains(chipMid) {
          resolved = sp.scale
          break
        }
        chipScale = resolved
      }

      if isMouseGridHint && !isMouseGridFinalChip {
        let cell = dequeueMouseGridCellLayer()
        cell.frame = chipLocal
        cell.contentsScale = chipScale
        let tintEntry = gridTints.entry(
          index: idx, isPreview: hint.target.role == MouseGrid.previewCellRole)
        cell.colors = tintEntry.gradient
        cell.borderColor = tintEntry.border

        let labelChip = dequeueSpriteLayer()
        let labelAbs = Self.snap(
          CGRect(
            x: chipLocal.midX - chipW / 2,
            y: chipLocal.midY - chipHeight / 2,
            width: chipW,
            height: chipHeight),
          scale: chipScale)
        labelChip.frame = CGRect(
          x: labelAbs.minX - chipLocal.minX,
          y: labelAbs.minY - chipLocal.minY,
          width: labelAbs.width,
          height: labelAbs.height)
        labelChip.contentsScale = chipScale
        labelChip.opacity = Float(gridAppearance.label)
        labelChip.contents = hintChipSprite(
          display: hint.display, typedPrefixLen: 0, style: .normal, scale: chipScale,
          palette: palette)
        cell.addSublayer(labelChip)

        newSublayers.append(cell)
        hintLayers.append(cell)
        let labelGlobal = CGRect(
          x: labelAbs.minX + frame.minX,
          y: labelAbs.minY + frame.minY,
          width: labelAbs.width,
          height: labelAbs.height)
        displayedHintMeta.append(
          DisplayedHintMeta(
            hintIndex: idx, sprite: labelChip, style: .normal, scale: chipScale, isGridCell: true,
            chipGlobalFrame: labelGlobal))
      } else {
        let style: HintChipSpriteStyle
        if isMouseGridFinalChip {
          style = .mouseGridFinal
        } else if hint.target.priority.usesAccentHintStyle {
          style = .accent
        } else {
          style = .normal
        }
        let chip = dequeueSpriteLayer()
        let snappedLocal = Self.snap(chipLocal, scale: chipScale)
        chip.frame = snappedLocal
        chip.contentsScale = chipScale
        chip.opacity = isMouseGridFinalChip ? Float(gridAppearance.label) : 1
        chip.contents = hintChipSprite(
          display: hint.display, typedPrefixLen: 0, style: style, scale: chipScale,
          palette: palette)

        newSublayers.append(chip)
        hintLayers.append(chip)
        let snappedGlobal = CGRect(
          x: snappedLocal.minX + frame.minX,
          y: snappedLocal.minY + frame.minY,
          width: snappedLocal.width,
          height: snappedLocal.height)
        displayedHintMeta.append(
          DisplayedHintMeta(
            hintIndex: idx, sprite: chip, style: style, scale: chipScale, isGridCell: false,
            chipGlobalFrame: snappedGlobal))
      }
    }

    appendToastLayerIfNeeded(to: &newSublayers)
    contentLayer.sublayers = newSublayers
    if debugEnabled {
      rebuildDebugPath(visibleIndices: nil)
      debugShapeLayer.isHidden = false
    } else {
      debugShapeLayer.isHidden = true
      debugShapeLayer.path = nil
    }
  }

  /// Returns the rendered global NSScreen chip frame for `hint` from the
  /// current `display(hints:)` pass, or `nil` when not rendered.
  func displayedChipFrame(for hint: AssignedHint, in hints: [AssignedHint]) -> CGRect? {
    guard
      let targetIdx = hints.firstIndex(where: {
        $0.label == hint.label && $0.target.id == hint.target.id
      })
    else { return nil }
    return displayedHintMeta.first(where: { $0.hintIndex == targetIdx })?.chipGlobalFrame
  }

  private func rebuildDebugPath(visibleIndices: Set<Int>?) {
    let path = CGMutablePath()
    for (idx, rect) in lastTargetLocalRects.enumerated() {
      if let visibleIndices, !visibleIndices.contains(idx) { continue }
      path.addRect(rect)
    }
    debugShapeLayer.path = path
  }

  /// Immutable action-disabling dictionary shared across layer creation sites.
  nonisolated(unsafe) static let noActions: [String: CAAction] = [
    "position": NSNull(), "bounds": NSNull(), "frame": NSNull(),
    "transform": NSNull(), "contents": NSNull(), "contentsScale": NSNull(),
    "contentsGravity": NSNull(), "hidden": NSNull(),
    "opacity": NSNull(), "backgroundColor": NSNull(), "cornerRadius": NSNull(),
    "borderWidth": NSNull(), "borderColor": NSNull(), "foregroundColor": NSNull(),
    "masksToBounds": NSNull(), "shadowColor": NSNull(), "shadowOpacity": NSNull(),
    "shadowRadius": NSNull(), "shadowOffset": NSNull(), "shadowPath": NSNull(),
    "onOrderIn": NSNull(), "onOrderOut": NSNull(), "sublayers": NSNull(),
    "path": NSNull(), "strokeColor": NSNull(), "fillColor": NSNull(), "lineWidth": NSNull(),
    "colors": NSNull(), "truncationMode": NSNull(),
  ]

  /// Render (or move) the `--adjust` marker: the matched target's outline plus
  /// a crosshair at the exact point the commit key will click. Coordinates are
  /// NSScreen (bottom-left); layers live in panel-local space. Drawn for the
  /// `--adjust` point and the `--search` selection.
  func showSelectionMarker(at point: CGPoint, targetFrame: CGRect) {
    let origin = frame.origin
    let local = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
    let localFrame = CGRect(
      x: targetFrame.minX - origin.x,
      y: targetFrame.minY - origin.y,
      width: targetFrame.width,
      height: targetFrame.height)
    let path = CGMutablePath()
    path.addRect(localFrame)
    path.addEllipse(in: CGRect(x: local.x - 4, y: local.y - 4, width: 8, height: 8))
    path.move(to: CGPoint(x: local.x - 12, y: local.y))
    path.addLine(to: CGPoint(x: local.x + 12, y: local.y))
    path.move(to: CGPoint(x: local.x, y: local.y - 12))
    path.addLine(to: CGPoint(x: local.x, y: local.y + 12))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    adjustmentMarkerLayer.path = path
    adjustmentMarkerLayer.strokeColor = Self.nordFrost2CG
    adjustmentMarkerLayer.lineWidth = 1.5
    adjustmentMarkerLayer.isHidden = false
    attachSelectionMarker()
    CATransaction.commit()
  }

  func hideSelectionMarker() {
    adjustmentMarkerLayer.isHidden = true
  }

  static let searchHUDHeight: CGFloat = 26
  static let searchHUDTopGap: CGFloat = 12
  private static let searchHUDFillCG = nordPolarNight0.withAlphaComponent(0.94).cgColor
  private static let searchHUDBorderCG = nordFrost2.withAlphaComponent(0.82).cgColor
  private static let searchHUDFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)

  /// Configures the reusable hint-search HUD pill once during `OverlayPanel.init`.
  func configureSearchHUDLayers() {
    searchHUDLayer.actions = Self.noActions
    searchHUDLayer.isHidden = true
    searchHUDLayer.cornerRadius = Self.searchHUDHeight / 2
    searchHUDLayer.borderWidth = 1
    searchHUDLayer.backgroundColor = Self.searchHUDFillCG
    searchHUDLayer.borderColor = Self.searchHUDBorderCG
    searchHUDLayer.masksToBounds = false
    searchHUDLayer.shadowColor = NSColor.black.cgColor
    searchHUDLayer.shadowOpacity = 0.35
    searchHUDLayer.shadowRadius = 10
    searchHUDLayer.shadowOffset = CGSize(width: 0, height: -4)

    searchHUDLabelLayer.actions = Self.noActions
    searchHUDLabelLayer.alignmentMode = .center
    searchHUDLabelLayer.truncationMode = .middle
    searchHUDLabelLayer.foregroundColor = Self.nordSnowStorm2CG
    searchHUDLabelLayer.font = Self.searchHUDFont
    searchHUDLabelLayer.fontSize = 12
    searchHUDLayer.sublayers = [searchHUDLabelLayer]
  }

  /// Pure formatted pill string for hint search (`query · 3/42`).
  static func searchHUDText(
    query: String,
    selectedIndex: Int,
    matchCount: Int,
    totalCount: Int
  ) -> String {
    let prefix = query.isEmpty ? "/" : query
    if matchCount <= 0 {
      return "\(prefix) · 0/\(max(0, totalCount))"
    }
    let clamped = min(max(selectedIndex, 0), matchCount - 1) + 1
    return "\(prefix) · \(clamped)/\(matchCount)"
  }

  /// Draw or update the compact search query HUD pill (`query · 3/42`) on the
  /// overlay while in `.search` mode. Zero new windows.
  func showSearchHUD(
    query: String,
    selectedIndex: Int,
    matchCount: Int,
    totalCount: Int,
    anchor: CGPoint? = nil
  ) {
    let text = Self.searchHUDText(
      query: query, selectedIndex: selectedIndex, matchCount: matchCount, totalCount: totalCount)
    let panelFrame = frame
    let snapshot = Self.currentScreenSnapshot()
    let screen = snapshot.screen(around: anchor)
    let screenFrame = screen?.frame ?? snapshot.mainFrame ?? snapshot.unionFrame
    let visibleFrame = screen?.visibleFrame ?? snapshot.mainVisibleFrame
    let scale = screen?.scale ?? snapshot.mainScale
    let font = Self.searchHUDFont
    let measuredWidth = ceil((text as NSString).size(withAttributes: [.font: font]).width)
    let horizontalPad: CGFloat = 14
    let maxPillWidth = max(140, screenFrame.width * 0.5)
    let pillWidth = min(maxPillWidth, max(88, measuredWidth + horizontalPad * 2))
    let pillHeight = Self.searchHUDHeight
    let topInset: CGFloat
    if modeSurface.barVisible {
      topInset = snapshot.statusBarHeight(forScreenFrame: screenFrame)
    } else {
      topInset = max(0, screenFrame.maxY - visibleFrame.maxY)
    }
    let pillX = screenFrame.midX - panelFrame.minX - pillWidth / 2
    let pillY =
      (screenFrame.maxY - topInset - Self.searchHUDTopGap - pillHeight) - panelFrame.minY
    let pillFrame = Self.snap(
      CGRect(x: pillX, y: pillY, width: pillWidth, height: pillHeight), scale: scale)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    searchHUDLayer.frame = pillFrame
    searchHUDLayer.contentsScale = scale
    searchHUDLayer.shadowPath = CGPath(
      roundedRect: searchHUDLayer.bounds,
      cornerWidth: searchHUDLayer.cornerRadius,
      cornerHeight: searchHUDLayer.cornerRadius,
      transform: nil)
    let labelHeight: CGFloat = 15
    searchHUDLabelLayer.frame = CGRect(
      x: horizontalPad / 2,
      y: (pillHeight - labelHeight) / 2,
      width: max(1, pillWidth - horizontalPad),
      height: labelHeight)
    searchHUDLabelLayer.contentsScale = scale
    searchHUDLabelLayer.string = text
    searchHUDLayer.isHidden = false
    if searchHUDLayer.superlayer !== contentLayer || contentLayer.sublayers?.last !== searchHUDLayer
    {
      searchHUDLayer.removeFromSuperlayer()
      contentLayer.addSublayer(searchHUDLayer)
    }
    CATransaction.commit()
  }

  func hideSearchHUD() {
    guard !searchHUDLayer.isHidden || searchHUDLayer.superlayer != nil else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    searchHUDLayer.isHidden = true
    searchHUDLabelLayer.string = ""
    searchHUDLayer.removeFromSuperlayer()
    CATransaction.commit()
  }

  /// Every transient render rebuilds `contentLayer.sublayers` without the
  /// marker, so each draw re-attaches it, above whatever it marks.
  private func attachSelectionMarker() {
    guard contentLayer.sublayers?.last !== adjustmentMarkerLayer else { return }
    adjustmentMarkerLayer.removeFromSuperlayer()
    contentLayer.addSublayer(adjustmentMarkerLayer)
  }

  /// Present pointer mode: frame + order the panel (so tap capture stays
  /// active — `keyboardCaptureIsActive` requires visibility), then draw the
  /// cursor ring. Subsequent moves go through `movePointerMarker`.
  func presentPointerMode(at point: CGPoint) {
    applyPanelFrame(OverlayPanel.unionScreenFrame())
    transientContentVisible = true
    movePointerMarker(to: point)
    captureKeyboardInput()
  }

  /// Pointer-mode feedback: a ring around the cursor, on the adjustment
  /// marker layer (the two states are mutually exclusive). The ring takes the
  /// colour of the button Flash holds, and grows while one is held, so a
  /// drag in progress is visible at the pointer.
  func movePointerMarker(to point: CGPoint) {
    let origin = frame.origin
    let local = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
    let held = ActionDispatcher.heldButton
    let radius: CGFloat = held == nil ? 11 : 14
    let path = CGMutablePath()
    path.addEllipse(
      in: CGRect(x: local.x - radius, y: local.y - radius, width: radius * 2, height: radius * 2))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    adjustmentMarkerLayer.path = path
    adjustmentMarkerLayer.strokeColor = Self.pointerMarkerColor(held: held)
    adjustmentMarkerLayer.lineWidth = held == nil ? 1.5 : 2.5
    adjustmentMarkerLayer.isHidden = false
    attachSelectionMarker()
    CATransaction.commit()
  }

  /// The pointer ring's colour: Flash's frost blue at rest, green while the
  /// primary button is held, orange for the secondary one, purple for the
  /// middle one.
  static func pointerMarkerColor(held: MouseButtonKind?) -> CGColor {
    switch held {
    case nil: return nordFrost2CG
    case .primary: return NSColor(red: 0.64, green: 0.75, blue: 0.55, alpha: 1).cgColor
    case .secondary: return NSColor(red: 0.82, green: 0.53, blue: 0.44, alpha: 1).cgColor
    case .middle: return NSColor(red: 0.71, green: 0.56, blue: 0.68, alpha: 1).cgColor
    }
  }

  func hide(renderPersistent: Bool = true) {
    // True fast no-op when nothing transient is visible so activation from idle
    // NORMAL does not tear down and re-render persistent content right before
    // `display(hints:)`.
    if !hasTransientOverlay, !commandPromptVisible, !candidateFinderResultsVisible,
      hintLayers.isEmpty, adjustmentMarkerLayer.isHidden, searchHUDLayer.isHidden,
      commandLineText.isEmpty, commandTextField.isHidden
    {
      return
    }
    FlashLog.trace(
      "[overlay] hide transient=\(transientContentVisible) bar=\(modeSurface.barVisible) "
        + "capture=\(modeSurface.capturesInput) input=\(inputMode)")
    hideSelectionMarker()
    hideSearchHUD()
    transientContentVisible = false
    commandPromptVisible = false
    commandPromptPrefix = ":"
    hideCommandTextField()
    clearCandidateFinderResults()
    commandLineText = ""
    commandLineCursorIndex = 0
    recycleAll()
    if let current = toast, !current.outlivesTeardown {
      toast = nil
      current.layer.removeFromSuperlayer()
    }
    if renderPersistent {
      renderPersistentContent()
    } else {
      hasRenderedModeSurface = false
    }
  }

  /// Escalating delays for the command-line key-recovery ladder. Activation is
  /// granted asynchronously, so the first pass routinely runs before the panel
  /// holds key; these retries cover that without becoming a resident poll.
  static let commandLineKeyRecoveryDelaysMs = [30, 80, 160, 320, 640]

  /// The ladder's next step, or nil once it is exhausted. `attempt` is the
  /// number of retries already spent, so a fresh capture starts at 0 and each
  /// retry advances exactly one rung. Restarting from 0 on every retry is what
  /// turned this into an unbounded 30 ms loop that spun for seconds.
  static func commandLineKeyRecoveryDelayMs(afterAttempt attempt: Int) -> Int? {
    guard attempt >= 0, attempt < commandLineKeyRecoveryDelaysMs.count else { return nil }
    return commandLineKeyRecoveryDelaysMs[attempt]
  }

  /// Which app to name as the source of an activation request.
  ///
  /// `NSWorkspace.frontmostApplication` settles asynchronously and can report
  /// Flash itself. `activate(from:)` is the request that actually hands this
  /// non-activating panel the key window, and gating it on that pointer meant
  /// it was skipped in precisely the case with no other working remedy — the
  /// app nominally active, no key window, and a retry ladder with nothing left
  /// to try. Fall back to the app Flash last saw focused.
  static func activationSourcePID(
    workspaceFrontPID: pid_t?, lastNonFlashPID: pid_t?, currentPID: pid_t
  ) -> pid_t? {
    if let workspaceFrontPID, workspaceFrontPID != currentPID { return workspaceFrontPID }
    if let lastNonFlashPID, lastNonFlashPID != currentPID { return lastNonFlashPID }
    return nil
  }

  /// Whether the command line actually has a live caret: AppKit blinks the
  /// field editor's insertion point only in a window it reports as key.
  /// `shouldDrawInsertionPoint` is not that signal — it stays true for an
  /// editing field in a panel that is not key yet, including right after a
  /// reopen that is still waiting on activation — so recovery that trusted it
  /// stopped before the caret ever appeared.
  var commandLineHoldsKeyboardFocus: Bool {
    guard isKeyWindow, let editor = commandTextField.currentEditor() else { return false }
    return firstResponder === editor
  }

  /// AppKit still names the panel its key window although the panel is not
  /// key. NORMAL capture's `NSApp.deactivate()` leaves exactly this when
  /// macOS ignores it: AppKit resigns the panel but keeps it as the window to
  /// restore on reactivation, and the app, never deactivated, never
  /// reactivates. `makeKey` then returns early, the panel never receives
  /// `becomeKey`, and the command line shows no caret however often the
  /// recovery ladder retries. Only while active: an inactive app reports no
  /// key window, and activation still landing is the ladder's case.
  static func keyWindowIsStale(appActive: Bool, appKeyWindowIsSelf: Bool, isKeyWindow: Bool)
    -> Bool
  {
    appActive && appKeyWindowIsSelf && !isKeyWindow
  }

  /// Clear a stale key window before asking for key: ordering the panel out
  /// makes AppKit drop it as the key window, so the `makeKey` that follows,
  /// in the same turn, runs in full.
  private func repairStaleKeyWindowIfNeeded() {
    guard
      Self.keyWindowIsStale(
        appActive: NSApp.isActive, appKeyWindowIsSelf: NSApp.keyWindow === self,
        isKeyWindow: isKeyWindow)
    else { return }
    FlashLog.debug("[overlay] stale_key_window repair=order_out input=\(inputMode)")
    orderOut(nil)
  }

  /// Restart the field editor's insertion-point blink. The caret is AppKit's
  /// own; Flash draws none. Idempotent, and it does not move the caret — the
  /// selection is owned by `syncCommandTextFieldSelection` — so it is safe to
  /// repeat.
  func rearmCommandLineCaret() {
    guard inputMode == .commandLine,
      let editor = commandTextField.currentEditor() as? NSTextView
    else { return }
    editor.updateInsertionPointStateAndRestartTimer(true)
  }

  /// Delays for the post-open caret re-arm. Two turns: the next one, and one
  /// far enough out to be past an activation handoff. Deliberately a fixed,
  /// tiny list rather than a retry loop — arming is idempotent and there is no
  /// state to poll for.
  static let commandLineCaretRearmDelaysMs = [0, 80]

  private func scheduleCommandLineCaretRearm() {
    commandLineCaretRearmGeneration &+= 1
    let generation = commandLineCaretRearmGeneration
    for delayMs in Self.commandLineCaretRearmDelaysMs {
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
        guard let self, self.commandLineCaretRearmGeneration == generation else { return }
        self.rearmCommandLineCaret()
      }
    }
  }

  static func shouldRecoverCommandLineFocus(
    scheduledGeneration: UInt64,
    currentGeneration: UInt64,
    inputMode: OverlayInputMode,
    fieldIsLaidOut: Bool,
    panelIsVisible: Bool,
    holdsKeyboardFocus: Bool,
    otherFlashWindowIsKey: Bool
  ) -> Bool {
    scheduledGeneration == currentGeneration
      && inputMode == .commandLine
      && fieldIsLaidOut
      && panelIsVisible
      && !holdsKeyboardFocus
      && !otherFlashWindowIsKey
  }

  func recoverCommandLineFocusAfterKeyLoss() {
    let generation = commandLineKeyRecoveryGeneration
    // A prior INSERT/NORMAL activation handoff can finish after the command
    // panel has already acquired key focus. The open-time retry then stops,
    // and the field editor loses its caret until another key event. Reclaim
    // focus when AppKit reports that loss, after any intentional close has
    // finished its mode transition.
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let otherFlashWindowIsKey = NSApp.keyWindow.map { $0 !== self } ?? false
      guard
        Self.shouldRecoverCommandLineFocus(
          scheduledGeneration: generation,
          currentGeneration: self.commandLineKeyRecoveryGeneration,
          inputMode: self.inputMode,
          fieldIsLaidOut: self.commandTextFieldIsLaidOut,
          panelIsVisible: self.isVisible,
          holdsKeyboardFocus: self.commandLineHoldsKeyboardFocus,
          otherFlashWindowIsKey: otherFlashWindowIsKey)
      else { return }
      self.captureKeyboardInput()
    }
  }

  func captureKeyboardInput(recoveryAttempt: Int = 0) {
    let keyBefore = isKeyWindow
    let previousLevel = level
    refreshWindowLevelForCurrentContent()
    let levelChanged = level != previousLevel
    // NORMAL / hints input is captured by the global keyboard tap, so we don't
    // take key/active status here — the focused app keeps its colored window
    // controls and there's no activation race to leak a key. Just float the
    // overlay above the content. (Command-line / modal still take the key
    // window below for their text fields, as does the no-tap fallback.)
    // Passive input never takes the keyboard from the focused app.
    if inputMode == .passive {
      lastTapCaptureState = nil
      if !isVisible || levelChanged {
        orderFrontRegardless()
      }
      return
    }
    if tapCapturesInput {
      let needsDeactivate = inputMode == .normal && NSApp.isActive
      // The global keyboard tap captures keys regardless of overlay visibility.
      // Keep an empty full-screen panel off screen so it never sits over apps.
      guard hasDrawnOverlayContent else {
        if isVisible {
          orderOut(nil)
        }
        if needsDeactivate {
          NSApp.deactivate()
        }
        lastTapCaptureState = nil
        FlashLog.trace(
          "[overlay] capture_keyboard via=tap input=\(inputMode) active=\(NSApp.isActive) drawn=false"
        )
        return
      }
      let state = TapCaptureState(inputMode: inputMode, level: level)
      if isVisible && !levelChanged && lastTapCaptureState == state && !needsDeactivate {
        return
      }
      if !isVisible || levelChanged {
        orderFrontRegardless()
        tapCaptureOrderFrontCount &+= 1
      }
      // If we still hold activation from a prior command-line / modal (which do
      // take the key window for their text fields), hand it back so the focused
      // app reactivates and shows colored window controls. The tap keeps
      // capturing regardless of who is active.
      if needsDeactivate {
        NSApp.deactivate()
      }
      lastTapCaptureState = state
      FlashLog.trace(
        "[overlay] capture_keyboard via=tap input=\(inputMode) active=\(NSApp.isActive)")
      return
    }
    lastTapCaptureState = nil
    // macOS Tahoe (26) refuses to grant key-window status to a non-
    // activating panel while another app holds activation, even with
    // `becomesKeyOnlyIfNeeded = false`. Force activation so the panel
    // can become key. The action dispatch path (`currentNonFlashContext()`)
    // still targets whatever app was frontmost before Flash activated,
    // so verbs like `r` (`app_reload`) continue to land on the user's
    // actual workflow app.
    //
    // Activation requests are advisory on modern macOS. Try both the
    // modern AppKit activation entry point and the RunningApplication
    // request; the normal-mode coordinator verifies the result and runs
    // bounded recovery if WindowServer does not hand us key ownership
    // immediately.
    // Being the active app is NOT enough — the command-line panel itself must be
    // the KEY window for the field editor's caret to blink. After a *cancel*
    // close the app stays active, so gating only on `!isActive` skipped
    // re-activation and the non-activating panel never regained key (`makeKey()`
    // alone doesn't grant it on this macOS), leaving no caret. Re-activate
    // whenever we aren't the key window so the panel reliably regains it.
    // Deliberately still gated on `isKeyWindow`, not on caret liveness: the
    // field editor is reused across opens, so a stale one can report a live
    // caret before this open has activated Flash at all, and skipping
    // activation there would send the user's keystrokes to the app behind.
    // The request is idempotent, so asking once more costs nothing.
    if !NSApp.isActive || !isKeyWindow {
      requestApplicationActivationForKeyboardCapture()
    }
    repairStaleKeyWindowIfNeeded()
    orderFrontRegardless()
    makeKeyAndOrderFront(nil)
    makeKey()
    let responderDescription: String
    if commandTextFieldIsLaidOut {
      commandTextField.isHidden = false
      // The field editor is reused across open/close cycles, and a reused one
      // arrives carrying the previous session's insertion-point state. When
      // that state already looked correct, nothing re-armed the blink and the
      // command line opened with no visible cursor until the first keystroke
      // redrew it — which is exactly the reported symptom: always able to
      // type, cursor appears on the first character.
      //
      // The old code skipped the rebuild whenever the field was already
      // "editing", to avoid stomping a live caret on an async candidate merge.
      // That guard protects nothing here: this runs once per open, and the
      // re-renders that merge late candidates never reach it (measured at one
      // capture pass against five renders for a single open). So rebuild
      // unconditionally and re-arm every time.
      let hadEditor = commandTextField.currentEditor() != nil
      makeFirstResponder(nil)
      makeFirstResponder(commandTextField)
      syncCommandTextFieldSelection()
      rearmCommandLineCaret()
      // Arming once is not enough. The blink only starts if AppKit considers
      // the panel key at that instant, and this pass usually runs before the
      // activation it just requested has settled. Re-arm once the turn has
      // settled.
      scheduleCommandLineCaretRearm()
      responderDescription = hadEditor ? "command(rebuilt)" : "command(new)"
      FlashLog.trace(
        "[overlay] capture_keyboard key_before=\(keyBefore) key_after=\(isKeyWindow) "
          + "responder=\(responderDescription) active=\(NSApp.isActive) input=\(inputMode) "
          + "editor=\(commandTextField.currentEditor() != nil)")
      let editorView = commandTextField.currentEditor() as? NSTextView
      let drawsCaretDescription = editorView?.shouldDrawInsertionPoint.description ?? "no_editor"
      FlashLog.trace(
        "[overlay] capture_keyboard_key attempt=\(recoveryAttempt) "
          + "visible=\(isVisible) on_active_space=\(isOnActiveSpace) "
          + "is_key=\(isKeyWindow) app_key_is_self=\(NSApp.keyWindow === self) "
          + "app_active=\(NSApp.isActive) draws_caret=\(drawsCaretDescription)")
      // Activation is granted asynchronously on modern macOS, so a single
      // makeKey() pass can land before we're active and leave the field
      // caret dead — and the normal-mode recapture ladder deliberately
      // skips while a modal is up, so nothing would ever retry. Run a
      // short bounded ladder of our own until the panel actually holds
      // key. Any newer capture pass supersedes it (generation).
      commandLineKeyRecoveryGeneration &+= 1
      guard !commandLineHoldsKeyboardFocus else { return }
      guard let delayMs = Self.commandLineKeyRecoveryDelayMs(afterAttempt: recoveryAttempt)
      else {
        FlashLog.warn(
          "[overlay] capture_keyboard key_recovery_exhausted attempts=\(recoveryAttempt) "
            + "active=\(NSApp.isActive) app_key_is_self=\(NSApp.keyWindow === self); "
            + "command line has no caret")
        return
      }
      let generation = commandLineKeyRecoveryGeneration
      let nextAttempt = recoveryAttempt + 1
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
        guard let self,
          self.commandLineKeyRecoveryGeneration == generation,
          self.inputMode == .commandLine,
          !self.commandLineHoldsKeyboardFocus
        else { return }
        FlashLog.trace(
          "[overlay] capture_keyboard key_retry delay=\(delayMs) attempt=\(nextAttempt)")
        self.captureKeyboardInput(recoveryAttempt: nextAttempt)
      }
      return
    }
    makeFirstResponder(self)
    responderDescription = "panel"
    FlashLog.trace(
      "[overlay] capture_keyboard key_before=\(keyBefore) key_after=\(isKeyWindow) "
        + "responder=\(responderDescription) active=\(NSApp.isActive) input=\(inputMode)")
  }

  @discardableResult
  private func requestApplicationActivationForKeyboardCapture() -> Bool {
    let current = NSRunningApplication.current
    let front = NSWorkspace.shared.frontmostApplication
    let frontDescription: String
    if let front {
      frontDescription = "\(front.bundleIdentifier ?? "nil"):\(front.processIdentifier)"
    } else {
      frontDescription = "nil"
    }

    let sourcePID = Self.activationSourcePID(
      workspaceFrontPID: front?.processIdentifier,
      lastNonFlashPID: coordinator?.lastFocusedApplicationPID,
      currentPID: current.processIdentifier)
    var acceptedFrom = false
    AppActivation.activate()
    if let sourcePID, let source = NSRunningApplication(processIdentifier: sourcePID),
      !source.isTerminated
    {
      acceptedFrom = AppActivation.activate(from: source, options: [.activateAllWindows])
    }
    let acceptedDirect = AppActivation.activateDirectly(options: [.activateAllWindows])
    let activeAfterRequest = NSApp.isActive
    FlashLog.trace(
      "[overlay] capture_activation front=\(frontDescription) "
        + "source=\(sourcePID.map(String.init) ?? "nil") "
        + "accepted_from=\(acceptedFrom) accepted_direct=\(acceptedDirect) "
        + "active=\(activeAfterRequest)")
    return activeAfterRequest || acceptedFrom || acceptedDirect
  }

  func ensurePanelFrame() -> CGRect {
    let frame = OverlayPanel.unionScreenFrame()
    applyPanelFrame(frame)
    return frame
  }

  /// Idempotent panel + contentView + contentLayer frame sync. Called
  /// by `display`, `displayBanner`, and `ensurePanelFrame` so the
  /// "are we already at this frame?" branch is in one place.
  func applyPanelFrame(_ frame: CGRect) {
    guard self.frame != frame else { return }
    self.setFrame(frame, display: false)
    self.contentView?.frame = NSRect(origin: .zero, size: frame.size)
    contentLayer.frame = contentView?.bounds ?? .zero
  }

  /// Per keystroke: toggles each chip by prefix and swaps cached Retina
  /// `CGImage` sprites onto the visible chips. The visible-index set is
  /// tracked only when debug target bounds are enabled.
  func filter(prefix: String, hints: [AssignedHint]) {
    hintFilterRenderCount &+= 1
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let upper = prefix.uppercased()
    let prefixLen = upper.count
    let palette = currentResolvedPalette()
    let tracksBounds = debugConfig.showHintsBounds
    var visible = Set<Int>()
    for (layerIdx, meta) in displayedHintMeta.enumerated() {
      guard layerIdx < hintLayers.count, meta.hintIndex < hints.count else { continue }
      let hint = hints[meta.hintIndex]
      let matches = hint.display.hasPrefix(upper)
      let layer = hintLayers[layerIdx]
      if layer.isHidden == matches {
        layer.isHidden = !matches
      }
      // Hidden chips keep their previous sprite; nobody sees it.
      guard matches else { continue }
      if tracksBounds { visible.insert(layerIdx) }
      let sprite = hintChipSprite(
        display: hint.display, typedPrefixLen: prefixLen, style: meta.style, scale: meta.scale,
        palette: palette)
      if meta.sprite.contents as AnyObject? !== sprite {
        meta.sprite.contents = sprite
      }
    }
    if tracksBounds {
      rebuildDebugPath(visibleIndices: visible)
    }
    CATransaction.commit()
  }

  /// Centered paragraph style — immutable, allocated once. Shared by the
  /// window-switcher chip labels.
  static let centeredParagraphStyle: NSParagraphStyle = {
    let p = NSMutableParagraphStyle()
    p.alignment = .center
    return p.copy() as! NSParagraphStyle
  }()

  /// Pre-rasterize all 1-character and top-128 2-character hint chip sprites
  /// (`typedPrefixLen: 0`, `.normal`) off the main thread at launch and on
  /// palette/config changes so the first `f` never rasterizes CoreText on main.
  func prewarmHintChipSprites(alphabet: String, maxTwoCharCount: Int = 128) {
    lastPrewarmAlphabet = alphabet
    let spec = currentResolvedPalette().spriteSpec
    let scales = Self.prewarmDisplayScales(from: Self.currentScreenSnapshot())
    let labels = Self.prewarmHintLabels(from: alphabet, maxTwoCharCount: maxTwoCharCount)
    guard !labels.isEmpty else { return }
    let generation = hintChipPrewarmGeneration.withLock { gen -> UInt64 in
      gen &+= 1
      return gen
    }
    let cacheLock = hintChipSpriteCacheLock
    let generationLock = hintChipPrewarmGeneration
    DispatchQueue.global(qos: .utility).async {
      Self.rasterizePrewarmSprites(
        labels: labels,
        scales: scales,
        spec: spec,
        generation: generation,
        generationLock: generationLock,
        cacheLock: cacheLock)
    }
  }

  nonisolated static func prewarmHintLabels(from alphabet: String, maxTwoCharCount: Int = 128)
    -> [String]
  {
    var chars: [Character] = []
    var seen = Set<Character>()
    for ch in alphabet.uppercased() where seen.insert(ch).inserted {
      chars.append(ch)
    }
    guard !chars.isEmpty else { return [] }
    var labels: [String] = []
    labels.reserveCapacity(chars.count + maxTwoCharCount)
    for ch in chars {
      labels.append(String(ch))
    }
    var pairs = 0
    outer: for first in chars {
      for second in chars {
        if pairs >= maxTwoCharCount { break outer }
        labels.append(String([first, second]))
        pairs += 1
      }
    }
    return labels
  }

  private static func prewarmDisplayScales(from snapshot: ScreenSnapshot) -> [CGFloat] {
    var scales: [CGFloat] = []
    for screen in snapshot.screens {
      let scale = screen.scale > 0 ? screen.scale : 2
      if !scales.contains(scale) { scales.append(scale) }
    }
    return scales.isEmpty ? [2] : scales
  }

  nonisolated static func rasterizePrewarmSprites(
    labels: [String],
    scales: [CGFloat],
    spec: HintChipSpriteRenderSpec,
    generation: UInt64,
    generationLock: OSAllocatedUnfairLock<UInt64>,
    cacheLock: OSAllocatedUnfairLock<HintChipSpriteCacheState>
  ) {
    for scale in scales {
      let scaleBucket = Int((scale * 100).rounded())
      var batch: [(HintChipSpriteKey, CGImage)] = []
      batch.reserveCapacity(32)
      for display in labels {
        guard generationLock.withLock({ $0 == generation }) else { return }
        let key = HintChipSpriteKey(
          display: display,
          typedPrefixLen: 0,
          style: .normal,
          scaleBucket: scaleBucket)
        let alreadyCached = cacheLock.withLock { state in
          state.signature == spec.signature && state.cache[key] != nil
        }
        if alreadyCached { continue }
        if let image = renderHintChipSprite(
          display: display,
          typedPrefixLen: 0,
          style: .normal,
          scale: scale,
          spec: spec)
        {
          batch.append((key, image))
        }
        if batch.count >= 32 {
          commitPrewarmBatch(
            batch, signature: spec.signature, generation: generation,
            generationLock: generationLock, cacheLock: cacheLock)
          batch.removeAll(keepingCapacity: true)
        }
      }
      if !batch.isEmpty {
        commitPrewarmBatch(
          batch, signature: spec.signature, generation: generation,
          generationLock: generationLock, cacheLock: cacheLock)
      }
    }
  }

  private nonisolated static func commitPrewarmBatch(
    _ batch: [(HintChipSpriteKey, CGImage)],
    signature: ResolvedOverlayPalette.Signature,
    generation: UInt64,
    generationLock: OSAllocatedUnfairLock<UInt64>,
    cacheLock: OSAllocatedUnfairLock<HintChipSpriteCacheState>
  ) {
    guard generationLock.withLock({ $0 == generation }) else { return }
    cacheLock.withLock { state in
      if state.signature != signature {
        if state.signature == nil {
          state.signature = signature
        } else {
          return
        }
      }
      for (key, image) in batch {
        if state.cache.count >= maxHintChipSpriteCacheCount { break }
        if state.cache[key] == nil {
          state.cache[key] = image
        }
      }
    }
  }

  /// Cached Retina `CGImage` sprite for one hint chip `(display, typedPrefixLen,
  /// style, scale)` under the current `ResolvedOverlayPalette`.
  func hintChipSprite(
    display: String,
    typedPrefixLen: Int,
    style: HintChipSpriteStyle,
    scale: CGFloat,
    palette: ResolvedOverlayPalette
  ) -> CGImage? {
    let resolvedScale = scale > 0 ? scale : 2
    let key = HintChipSpriteKey(
      display: display,
      typedPrefixLen: typedPrefixLen,
      style: style,
      scaleBucket: Int((resolvedScale * 100).rounded()))
    let cached: CGImage? = hintChipSpriteCacheLock.withLock { state in
      if state.signature != palette.signature {
        state.signature = palette.signature
        state.cache.removeAll(keepingCapacity: true)
        return nil
      }
      return state.cache[key]
    }
    if let cached { return cached }
    guard
      let rendered = Self.renderHintChipSprite(
        display: display,
        typedPrefixLen: typedPrefixLen,
        style: style,
        scale: resolvedScale,
        spec: palette.spriteSpec)
    else { return nil }
    hintChipSpriteCacheLock.withLock { state in
      if state.signature != palette.signature {
        state.signature = palette.signature
        state.cache.removeAll(keepingCapacity: true)
      }
      if state.cache.count >= Self.maxHintChipSpriteCacheCount {
        state.cache.removeAll(keepingCapacity: true)
      }
      state.cache[key] = rendered
    }
    return rendered
  }

  /// Rasterise a single hint chip (rounded gradient fill + 1pt inner border +
  /// CoreText centred bold monospaced label with 30%-alpha typed prefix) at
  /// `scale` into a premultiplied BGRA8888 `CGImage`.
  static func renderHintChipSprite(
    display: String,
    typedPrefixLen: Int,
    style: HintChipSpriteStyle,
    scale: CGFloat,
    palette: ResolvedOverlayPalette
  ) -> CGImage? {
    renderHintChipSprite(
      display: display,
      typedPrefixLen: typedPrefixLen,
      style: style,
      scale: scale,
      spec: palette.spriteSpec)
  }

  nonisolated static func renderHintChipSprite(
    display: String,
    typedPrefixLen: Int,
    style: HintChipSpriteStyle,
    scale: CGFloat,
    spec: HintChipSpriteRenderSpec
  ) -> CGImage? {
    let rawWidth = spec.chipWidth(forLength: display.count)
    let rawHeight = spec.chipHeight
    let width = (rawWidth * scale).rounded() / scale
    let height = (rawHeight * scale).rounded() / scale
    let pixelWidth = max(1, Int((width * scale).rounded()))
    let pixelHeight = max(1, Int((height * scale).rounded()))
    let bitmapInfo =
      CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard
      let ctx = CGContext(
        data: nil,
        width: pixelWidth,
        height: pixelHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: spriteColorSpace,
        bitmapInfo: bitmapInfo)
    else { return nil }

    ctx.scaleBy(x: scale, y: scale)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.setAllowsFontSmoothing(true)
    ctx.setShouldSmoothFonts(false)
    ctx.setAllowsFontSubpixelPositioning(true)
    ctx.setShouldSubpixelPositionFonts(true)

    let gradient: CGGradient?
    let borderCG: CGColor
    let fgCG: CGColor
    let fadedFGCG: CGColor
    switch style {
    case .normal:
      gradient = spec.gradient
      borderCG = spec.borderCG
      fgCG = spec.fgCG
      fadedFGCG = spec.fgFadedCG
    case .accent:
      gradient = spec.importantGradient
      borderCG = spec.importantBorderCG
      fgCG = spec.importantFGCG
      fadedFGCG = spec.importantFGFadedCG
    case .mouseGridFinal:
      gradient = spec.finalChipGradient
      borderCG = spec.finalChipBorderCG
      fgCG = spec.fgCG
      fadedFGCG = spec.fgFadedCG
    }

    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    let cornerRadius: CGFloat = 3
    let outerPath = CGPath(
      roundedRect: bounds, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.addPath(outerPath)
    ctx.clip()
    if let gradient {
      ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: 0, y: 0),
        end: CGPoint(x: 0, y: height),
        options: [])
    }
    ctx.restoreGState()

    let borderWidth: CGFloat = 1
    let borderInset = borderWidth / 2
    let borderRect = bounds.insetBy(dx: borderInset, dy: borderInset)
    let borderRadius = max(0, cornerRadius - borderInset)
    let borderPath = CGPath(
      roundedRect: borderRect, cornerWidth: borderRadius, cornerHeight: borderRadius,
      transform: nil)
    ctx.saveGState()
    ctx.addPath(outerPath)
    ctx.clip()
    ctx.addPath(borderPath)
    ctx.setStrokeColor(borderCG)
    ctx.setLineWidth(borderWidth)
    ctx.strokePath()
    ctx.restoreGState()

    if !display.isEmpty {
      let attributed = NSMutableAttributedString(
        string: display,
        attributes: [
          NSAttributedString.Key(kCTFontAttributeName as String): spec.labelFont,
          NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgCG,
        ])
      let totalUTF16 = (display as NSString).length
      let typedLen = min(max(typedPrefixLen, 0), totalUTF16)
      if typedLen > 0 {
        attributed.addAttribute(
          NSAttributedString.Key(kCTForegroundColorAttributeName as String),
          value: fadedFGCG,
          range: NSRange(location: 0, length: typedLen))
      }
      let line = CTLineCreateWithAttributedString(attributed)
      let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
      let textX = (width - lineWidth) / 2
      let textY = (height - spec.labelCapHeight) / 2
      ctx.textMatrix = .identity
      ctx.textPosition = CGPoint(x: textX, y: textY)
      CTLineDraw(line, ctx)
    }

    return ctx.makeImage()
  }

  func recycleAll() {
    // Batch detach: one assignment to `sublayers` instead of N
    // removeFromSuperlayer calls. The debugShapeLayer is re-added by
    // display(hints:) if debug is enabled, so detaching it here too is
    // safe — it's not retained anywhere else.
    contentLayer.sublayers = nil
    for (idx, layer) in hintLayers.enumerated() {
      if idx < displayedHintMeta.count, displayedHintMeta[idx].isGridCell,
        let cellLayer = layer as? CAGradientLayer
      {
        let labelSprite = displayedHintMeta[idx].sprite
        cellLayer.sublayers = nil
        mouseGridCellLayerPool.append(cellLayer)
        labelSprite.contents = nil
        hintLayerPool.append(labelSprite)
      } else {
        layer.sublayers = nil
        layer.contents = nil
        hintLayerPool.append(layer)
      }
    }
    hintLayers.removeAll(keepingCapacity: true)
    displayedHintMeta.removeAll(keepingCapacity: true)
    windowSwitcherPool.recycle()
    debugShapeLayer.path = nil
    debugShapeLayer.isHidden = true
    // NOT the active-window border: it's owned by `setActiveWindowBorder`
    // (its visibility is `path != nil`), independent of transient hint/alert
    // content. Clearing it here blanked the colored focus border whenever an
    // alert/banner/hide ran, so it stayed gone until the next geometry event.
    // Transient renderers re-attach it via
    // `appendActiveWindowBorderLayerIfNeeded`.
    clearCandidateFinderResults()
    lastTargetLocalRects.removeAll(keepingCapacity: true)
  }

  func makeSpriteLayer() -> CALayer {
    let l = CALayer()
    l.contentsGravity = .resize
    l.actions = OverlayPanel.noActions
    return l
  }

  func makeMouseGridCellLayer() -> CAGradientLayer {
    let l = CAGradientLayer()
    l.cornerRadius = 0
    l.borderWidth = 1
    l.actions = OverlayPanel.noActions
    return l
  }

  func makeChipLayer() -> CAGradientLayer {
    let l = CAGradientLayer()
    // Static styling that never changes after creation — used by banners,
    // alerts and the window switcher.
    l.cornerRadius = 3
    l.borderWidth = 1
    l.actions = OverlayPanel.noActions
    return l
  }

  func makeLabelLayer() -> CATextLayer {
    let l = CATextLayer()
    l.alignmentMode = .center
    l.actions = OverlayPanel.noActions
    return l
  }

  func dequeueSpriteLayer() -> CALayer {
    let layer = hintLayerPool.popLast() ?? makeSpriteLayer()
    layer.isHidden = false
    layer.opacity = 1
    return layer
  }

  func dequeueMouseGridCellLayer() -> CAGradientLayer {
    let layer = mouseGridCellLayerPool.popLast() ?? makeMouseGridCellLayer()
    layer.isHidden = false
    layer.opacity = 1
    return layer
  }

  /// Chip's bounding rect in global NSScreen coordinates, for a target
  /// rect + uniform chip size: the `corner` placement, which is also where
  /// every hint's click aims (`[overlay] hint_placement` only moves the
  /// drawn chip, `HintPlacement.chipFrame`).
  ///
  /// Centring is gated on height first:
  ///  - If the target's height is under 130 % of the chip height, the
  ///    chip is centred vertically on the target's midpoint.
  ///  - Horizontal centring additionally requires the target's width to
  ///    be under 130 % of the chip width.
  ///  - Otherwise the chip anchors to the target's top-left corner.
  static func chipFrame(target: CGRect, width: CGFloat, height: CGFloat) -> CGRect {
    let centerY = target.height < height * 1.3
    let centerX = centerY && target.width < width * 1.3
    let x = centerX ? target.midX - width / 2 : target.minX
    let y = centerY ? target.midY - height / 2 : target.maxY - height
    return CGRect(x: x, y: y, width: width, height: height)
  }

  /// Convenience overload. Used by `commit` (`hint.target.frame` is the
  /// only thing it knows) to derive the click point — the renderer
  /// inside `display(hints:)` calls the `(target:width:height:)` form
  /// directly so it can reuse the per-render uniform chip size.
  static func chipFrame(for hint: AssignedHint, fontSize: CGFloat) -> CGRect {
    let width = chipWidth(forLabelLength: hint.display.count, fontSize: fontSize)
    let height = chipHeight(forFontSize: fontSize)
    return chipFrame(target: hint.target.frame, width: width, height: height)
  }

  /// Centralised chip-dimension formulas so the renderer in
  /// `display(hints:)` and the click-point computation in `commit`
  /// never drift out of sync.
  nonisolated static func chipWidth(forLabelLength labelLen: Int, fontSize: CGFloat) -> CGFloat {
    max(14, CGFloat(labelLen) * fontSize * 0.6 + 6)
  }

  static func chipHeight(forFontSize fontSize: CGFloat) -> CGFloat {
    fontSize + 4
  }

  private static let mouseGridBaseTints: [(base: NSColor, dark: NSColor, light: NSColor)] = [
    NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.31, alpha: 1),
    NSColor(calibratedRed: 0.96, green: 0.55, blue: 0.19, alpha: 1),
    NSColor(calibratedRed: 0.98, green: 0.80, blue: 0.25, alpha: 1),
    NSColor(calibratedRed: 0.35, green: 0.72, blue: 0.38, alpha: 1),
    NSColor(calibratedRed: 0.23, green: 0.64, blue: 0.82, alpha: 1),
    NSColor(calibratedRed: 0.42, green: 0.47, blue: 0.91, alpha: 1),
    NSColor(calibratedRed: 0.72, green: 0.39, blue: 0.86, alpha: 1),
    NSColor(calibratedRed: 0.94, green: 0.43, blue: 0.71, alpha: 1),
  ].map { tint in
    (
      base: tint,
      dark: tint.blended(withFraction: 0.08, of: .black) ?? tint,
      light: tint.blended(withFraction: 0.40, of: .white) ?? tint
    )
  }

  func currentMouseGridTints() -> ResolvedMouseGridTints {
    if let cached = resolvedMouseGridTints, cached.opacity == mouseGridOpacity {
      return cached
    }
    let normalAppearance = MouseGrid.Appearance.of(role: MouseGrid.cellRole)
    let previewAppearance = MouseGrid.Appearance.of(role: MouseGrid.previewCellRole)
    func build(for appearance: MouseGrid.Appearance) -> [ResolvedMouseGridTints.Entry] {
      let alpha = CGFloat(mouseGridOpacity) * appearance.tint
      let borderAlpha = min(1, alpha + appearance.border)
      return Self.mouseGridBaseTints.map { pair in
        ResolvedMouseGridTints.Entry(
          gradient: [
            pair.dark.withAlphaComponent(alpha).cgColor,
            pair.light.withAlphaComponent(alpha).cgColor,
          ],
          border: pair.base.withAlphaComponent(borderAlpha).cgColor)
      }
    }
    let built = ResolvedMouseGridTints(
      opacity: mouseGridOpacity,
      normal: build(for: normalAppearance),
      preview: build(for: previewAppearance))
    resolvedMouseGridTints = built
    return built
  }

}

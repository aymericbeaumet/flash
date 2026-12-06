import AppKit
import FlashCore

/// `OverlayCoordinator` protocol conformance: the callback surface the
/// `OverlayPanel` uses to report user input + state transitions back to
/// AppDelegate.
extension AppDelegate {
  // MARK: OverlayCoordinator

  func overlayDidCancel() {
    cancelOverlay()
  }

  func overlayDidCancelByPointer(_ intent: OverlayPointerIntent) {
    Trace.ensure(.pointer) { handlePointerIntent(intent) }
  }

  func overlayDidStartPointerScroll() {
    guard let pid = observedFocusedAppPID ?? currentNonFlashRunningApplication()?.processIdentifier
    else { return }
    monitor.invalidateWithoutRefresh(pid: pid, reason: "pointer_scroll_start")
  }

  func overlayDidFinishPointerScroll() {
    guard let pid = observedFocusedAppPID ?? currentNonFlashRunningApplication()?.processIdentifier
    else { return }
    monitor.invalidateAfterUserAction(
      pid: pid, reason: "pointer_scroll", delayMs: AppMonitor.modelDebounceMs)
  }

  private func handlePointerIntent(_ intent: OverlayPointerIntent) {
    // Any physical pointer click or scroll means the user moved the pointer
    // deliberately; clear chrome-parking from a prior hint click and any
    // post-hover observation window.
    chromeParkedPointer = nil
    cancelHoverRehint()
    let wasPlainNormal = modeStore.mode == .normal
    // A click or a scroll is not the key a half-typed sequence waits for:
    // drop it, and the palette listing what could follow it.
    if !overlay.normalModePending.isEmpty || whichKeyShown {
      resetPendingNormalSequence(reason: "pointer")
    }
    // A click replaces the app's selection: VISUAL no longer knows its ends.
    if case .click = intent, modeStore.mode.isVisual {
      FlashLog.debug("[visual] leave", fields: ["reason": "click"])
      leaveVisual(collapse: false)
    }
    // A primary click in an app engages the field its focus settles on.
    if case .click(let click) = intent, click.action.isPrimaryClick,
      modeStore.mode == .normal, !Self.pointIsInMenuBar(click.location)
    {
      awaitTextFocus(in: nil, reason: .click)
    }
    let pointIsInMenuBar: Bool
    let pointerClick: OverlayPointerClick?
    if case .click(let click) = intent {
      pointIsInMenuBar = Self.pointIsInMenuBar(click.location)
      pointerClick = click
    } else {
      pointIsInMenuBar = false
      pointerClick = nil
    }
    let decision = NormalModePointerPolicy.pointerDecision(
      mode: flashMode,
      overlayInputMode: overlay.inputMode,
      hasHints: hintSession.isActive,
      activationInFlight: activationInFlight,
      intent: intent,
      pointIsInMenuBar: pointIsInMenuBar)

    switch decision {
    case .passThrough:
      FlashLog.trace("[mode] pointer_pass_through reason=idle_scroll")
      return
    case .menuBar(let dismissHints):
      cancelPostClickInsertProbe(reason: "menu_bar_click")
      noteMenuBarInteraction(reason: "pointer_click")
      FlashLog.trace("[mode] pointer_in_menu_bar mode=\(flashMode)")
      if dismissHints {
        dismissTransientPointerStateWithoutRekey(reason: "menu_bar_click")
      }
      suspendNormalCaptureForNativeSurface(reason: "menu_bar_pointer")
      return
    case .app(let appDecision):
      handleAppPointerDecision(
        appDecision, click: pointerClick, allowDirectInsert: wasPlainNormal)
      return
    case .cancelOverlay:
      cancelPostClickInsertProbe(reason: "cancel_overlay")
      cancelOverlay()
      return
    }
  }

  func handleAppPointerDecision(
    _ decision: NormalModePointerPolicy.AppClickDecision,
    click: OverlayPointerClick?,
    allowDirectInsert: Bool = true
  ) {
    // `finishCommandLineInteraction` (called via `cancelOverlay`) restores
    // the prior mode (the one that was active when the command line was
    // entered). Unmodified physical primary clicks on external app windows
    // enter INSERT directly (preserving NORMAL on Flash chrome, menu bar /
    // status items, Dock / Notification Center / Control Center, desktop
    // wallpaper, and non-NORMAL modes like `.layer` / `.hold` / `.visual`).
    let resolved = click.map { resolvePointerTarget(at: $0.location) }
    let surface = resolved?.surface
    let clickedContext = resolved?.context
    let targetPID =
      clickedContext?.processID ?? currentDirectNonFlashContext()?.processID
      ?? normalModeTargetPID
    if let clickedContext, flashMode == .normal {
      normalModeTargetPID = clickedContext.processID
    }
    switch decision {
    case .ignore:
      cancelPostClickInsertProbe(reason: "pointer_ignore")
      cancelOverlay()
    case .suspendForNativeSurface(let dismissHints):
      cancelPostClickInsertProbe(reason: "physical_native_surface")
      if dismissHints {
        dismissTransientPointerStateWithoutRekey(reason: "physical_native_surface")
      }
      suspendNormalCaptureForNativeSurface(reason: "physical_native_surface")
    case .keepNormal:
      guard let click else { return }
      // The click ends any hints or grid showing behind it; unmodified primary
      // clicks on an external app window still enter INSERT immediately.
      let hadTransientState = !hintSession.hints.isEmpty || activationInFlight
      dismissTransientPointerStateWithoutRekey(reason: "physical_pointer_click")
      let shouldForward = Self.physicalPointerClickShouldBeForwarded(
        decision: decision, click: click, targetPID: targetPID)
      let shouldEnterInsert =
        allowDirectInsert
        && modeStore.mode == .normal
        && !nativeSurfaceSuspended
        && !hintSession.isActive
        && !activationInFlight
        && SmartInsertPolicy.isEligiblePhysicalClick(
          action: click.action,
          modifiers: click.modifiers,
          topmostLayer: surface?.layer,
          bundleIdentifier: surface?.bundleIdentifier,
          flashBundleIdentifier: Bundle.main.bundleIdentifier,
          hitsFlashWindow: pointHitsFlashInteractiveWindow(click.location),
          pointIsInMenuBar: Self.pointIsInMenuBar(click.location),
          statusBarYieldsToNativeMenuBar: overlay.statusBarYieldsToNativeMenuBar)
      if hadTransientState, !shouldEnterInsert || shouldForward { applyModeOverlay() }
      // When Flash was the active app, or the clicked window's app was not
      // frontmost, macOS spent the physical click on activation and the
      // control under the cursor (a field, a tmux status-bar tab) never saw
      // it: Flash delivers it again, then enters INSERT (or recaptures) once
      // the forwarded click completes, avoiding the idle-activation handback
      // race. When the target was already frontmost the click landed on its
      // own, so enter INSERT immediately on `leftMouseDown`.
      guard shouldForward else {
        if shouldEnterInsert {
          enterInsertMode(.physicalClick)
          return
        }
        scheduleNormalModeRecaptureAfterClick()
        return
      }
      let insertToken: UInt64?
      if shouldEnterInsert {
        postClickInsertProbeToken &+= 1
        insertToken = postClickInsertProbeToken
        postClickInsertProbePID = targetPID ?? surface?.pid
      } else {
        insertToken = nil
      }
      forwardPhysicalPointerClick(click, targetPID: targetPID) { [weak self] in
        guard let self else { return }
        if let insertToken,
          self.postClickInsertProbeToken == insertToken,
          self.modeStore.mode == .normal,
          !self.nativeSurfaceSuspended,
          !self.hintSession.isActive,
          !self.activationInFlight
        {
          self.postClickInsertProbePID = nil
          self.enterInsertMode(.physicalClick)
          return
        }
        self.scheduleNormalModeRecaptureAfterClick()
      }
    }
  }

  /// NORMAL takes the keyboard back after a physical click, unless the mode
  /// changed in between.
  private func scheduleNormalModeRecaptureAfterClick() {
    guard flashMode == .normal else { return }
    scheduleNormalModeRecapture()
  }

  func overlayDidHandleNormalMode(_ action: MappingCommand?, repeatCount: Int) {
    cancelPostClickInsertProbe(reason: "key")
    cancelHoverRehint()
    guard flashMode == .normal else { return }
    // A click's or `gi`'s wait for its focus ends at the next key.
    textScope.keyTyped(readPending: focusRegionTracker.isReading)
    normalModePendingCommandToken &+= 1
    guard let action else {
      hideWhichKey()
      schedulePendingNormalModeCommandIfNeeded()
      scheduleWhichKeyIfNeeded()
      return
    }
    dispatchNormalModeAction(action, repeatCount: repeatCount, reason: "key_match")
  }

  /// After `which_key_ms` on an unchanged prefix, list what can follow it.
  var whichKeyPending: String {
    modeStore.mode.isHyper
      ? (overlay.leaderFallbackPending ?? overlay.hyperPending) : overlay.normalModePending
  }

  func scheduleWhichKeyIfNeeded(allowRoot: Bool = false) {
    let mode = modeStore.mode
    let pending = whichKeyPending
    let rootAllowed = allowRoot && (mode.isHyper || mode.isLayer)
    guard config.mode.whichKeyMs > 0, !hintSession.isActive,
      mode == .normal || mode.isHold || mode.isHyper || mode.isLayer,
      !pending.isEmpty || rootAllowed
    else {
      if !hintSession.isActive {
        hideWhichKey()
      } else {
        whichKeyDeadline.cancel()
      }
      return
    }
    whichKeyDeadline.arm(afterMs: config.mode.whichKeyMs) { [weak self] in
      self?.showWhichKey(for: pending, mode: mode)
    }
  }

  func showWhichKey(for pending: String, mode: Mode) {
    guard modeStore.mode == mode, overlay.inputMode == .normal, !hintSession.isActive,
      whichKeyPending == pending
    else { return }
    let hyper = mode.isHyper && overlay.leaderFallbackPending == nil
    let palette = WhichKey.rows(
      after: pending, in: hyper ? overlay.hyperModeMappings : overlay.normalModeMappings,
      literal: hyper, includeRoot: mode.isHyper || mode.isLayer)
    guard !palette.entries.isEmpty else { return }
    // The palette waits for the key it lists: the prefix no longer expires.
    overlay.normalModePendingUpdatedAt = nil
    overlay.hyperPendingUpdatedAt = nil
    overlay.leaderFallbackUpdatedAt = nil
    whichKeyShown = true
    let focusedFrame =
      overlay.activeWindowBorderFrame
      ?? lastFocusedApplicationPID.flatMap { activeWindowBorder.frames[$0] }
    overlay.displayWindowSwitcher(
      WindowSwitcherDisplay(
        rows: palette.entries.map {
          WindowSwitcherDisplay.Row(
            label: $0.label, app: "", title: $0.title, badge: nil, icon: nil)
        },
        selection: 0, typed: palette.typed,
        anchor: focusedFrame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation,
        highlightsSelection: false))
    FlashLog.debug("[input] which_key_shown", fields: ["keys": String(palette.entries.count)])
  }

  /// Take the palette down, and any pause still counting toward it.
  func hideWhichKey() {
    whichKeyDeadline.cancel()
    guard whichKeyShown else { return }
    whichKeyShown = false
    // Out of NORMAL, the new mode's surface already replaced the palette.
    guard flashMode == .normal else { return }
    overlay.hide()
    applyModeOverlay()
  }

  private func schedulePendingNormalModeCommandIfNeeded() {
    guard !modeStore.mode.isHyper else { return }
    guard
      let pending = NormalModeInterpreter.pendingCommand(
        pending: overlay.normalModePending,
        mappings: overlay.normalModeMappings)
    else { return }

    let token = normalModePendingCommandToken
    let pendingText = overlay.normalModePending
    DispatchQueue.main.asyncAfter(
      deadline: .now() + .milliseconds(config.mode.sequenceTimeoutMs)
    ) { [weak self] in
      guard let self, self.normalModePendingCommandToken == token else { return }
      guard self.flashMode == .normal, self.overlay.normalModePending == pendingText else { return }
      // The palette lists what can follow: the sequence waits for the key.
      guard !self.whichKeyShown else { return }
      self.overlay.normalModePending = ""
      self.overlay.normalModeRepeatAnchor = pending.repeatAnchor
      if pending.repeatAnchor != nil {
        self.overlay.normalModeRepeatAnchorUpdatedAt = Date()
      }
      self.normalModePendingCommandToken &+= 1
      self.dispatchNormalModeAction(
        pending.action,
        repeatCount: pending.repeatCount,
        reason: "pending_timeout")
    }
  }

  func dispatchNormalModeAction(
    _ action: MappingCommand,
    repeatCount: Int,
    reason: String
  ) {
    // The accepted mapping owns the whole pending sequence. Clear it before
    // any side effect can activate another app, so a fast follow-up chord
    // starts from a fresh stack instead of leaking into the newly focused
    // window while Flash is recapturing normal mode.
    overlay.normalModePending = ""
    hideWhichKey()
    leaveOneShotLayer(before: action)
    FlashLog.trace(
      "[input] normal dispatch reason=\(reason) action=\(action.diagnosticDescription)")
    let dispatchStartedAt = DispatchTime.now()
    noteNormalModeStep(action, repeatCount: repeatCount)
    performMappingCommand(action, repeatCount: repeatCount)
    FlashLog.trace(
      "[latency] normal_dispatch action=\(action.diagnosticDescription) sync_ms="
        + String(
          format: "%.2f",
          Double(DispatchTime.now().uptimeNanoseconds - dispatchStartedAt.uptimeNanoseconds)
            / 1_000_000))
    recaptureAfterNormalAction(action)
  }

  func overlayDidCommit(prefix: String, clickModifiers: ClickModifiers) {
    cancelPostClickInsertProbe(reason: "key")
    cancelHoverRehint()
    if prefix == "__BACKSPACE__" {
      if !hintSession.prefix.isEmpty {
        hintSession.prefix.removeLast()
        overlay.filter(prefix: hintSession.prefix, hints: hintSession.hints)
        clickChainPrefixDidChange()
      }
      return
    }
    // Live `/` pivot inside `f`: while normal target hints are active with an
    // empty prefix, typing `/` pivots instantaneously into `.search` mode over
    // the already-discovered hints with zero AX re-walk.
    if prefix == "/", clickModifiers.isEmpty,
      hintSession.surface == .targets,
      hintSession.prefix.isEmpty,
      case .labels(anchor: nil) = hintSession.phase,
      !hintSession.hints.isEmpty,
      !hintSession.hints.contains(where: { $0.display.hasPrefix("/") })
    {
      hintSession.phase = .search(
        HintSession.Search(allHints: hintSession.hints, pivotedFromLabels: true))
      overlay.hintKeyRoute = hintSession.keyRoute
      updateSearchSelectionMarker()
      FlashLog.trace("[search] live_pivot hints=\(hintSession.hints.count)")
      return
    }
    for ch in prefix.lowercased() {
      hintSession.prefix.append(ch)
    }

    // Single pass: count matches and remember the first one BEFORE mutating
    // overlay layers, so a final exact match or 0-match cancel skips an
    // immediate wasted `filter` render right before teardown. The hints carry
    // a pre-uppercased `display` field, so we don't pay an `uppercased()` per
    // chip per keystroke either.
    let upper = hintSession.prefix.uppercased()
    var matchCount = 0
    var firstMatch: AssignedHint?
    for h in hintSession.hints where h.display.hasPrefix(upper) {
      matchCount += 1
      if matchCount == 1 {
        firstMatch = h
      } else {
        break
      }
    }
    if matchCount == 0 {
      cancelOverlay()
    } else if matchCount == 1, let m = firstMatch, m.display == upper {
      commit(hint: m, clickModifiers: clickModifiers)
    } else {
      overlay.filter(prefix: hintSession.prefix, hints: hintSession.hints)
    }
  }

  func overlayDidUpdatePrefix(_ prefix: String) {
    if prefix == "__BACKSPACE__" {
      if hintSession.prefix.isEmpty, hintSession.retreatBigram() {
        retreatFromBigramLabels()
        return
      }
      if hintSession.prefix.isEmpty, hintSession.anchor == nil, overlayDidReturnToOrigin() {
        return
      }
      if !hintSession.prefix.isEmpty {
        hintSession.prefix.removeLast()
        overlay.filter(prefix: hintSession.prefix, hints: hintSession.hints)
      }
    } else {
      hintSession.prefix = prefix
      overlay.filter(prefix: hintSession.prefix, hints: hintSession.hints)
    }
    clickChainPrefixDidChange()
  }

  func commit(hint: AssignedHint, clickModifiers held: ClickModifiers) {
    guard !activationLifecycle.inFlight else { return }
    // A pick: the chain's labels stay as they are until its click went out.
    supersedeClickChainRefresh()
    if hint.target.providerID == AppDelegate.statusBarProviderID {
      noteHintCommitted()
      commitStatusBarHint(hint)
      return
    }
    if Self.pickCommits(hintSession.command, anchored: hintSession.anchor?.hint != nil, grid: false)
    {
      noteHintCommitted()
    }
    if hint.target.providerID == AppDelegate.screensProviderID {
      commitScreenHint(hint)
      return
    }
    let preferredPoint = preferredHintCommitPoint(for: hint)
    switch hintSession.command {
    case .drag, .select:
      if let anchor = hintSession.anchor, let sourceHint = anchor.hint {
        resolveHintPoints([(sourceHint.target, anchor.point), (hint.target, preferredPoint)]) {
          owner, points in
          owner.performTwoPhaseGesture(from: points[0], to: points[1], clickModifiers: held)
        }
      } else {
        anchorTwoPhaseGesture(at: preferredPoint, hint: hint)
      }
    case .move:
      let rehintPID = hint.target.pid ?? hintSession.sourceAppPID
      let shouldObserveHoverRehint =
        hintSession.surface == .targets && hint.target.providerID != "scroll_target"
      let baselineTargets = shouldObserveHoverRehint ? hintSession.hints.map(\.target) : []
      let hoveredFrame = hint.target.effectiveVisibleFrame
      resolveHintPoints([(hint.target, preferredPoint)]) { owner, points in
        owner.movePointerAndFinish(to: points[0])
        if shouldObserveHoverRehint, let pid = rehintPID {
          owner.armHoverRehint(
            pid: pid,
            hoveredPoint: points[0],
            hoveredFrame: hoveredFrame,
            baselineTargets: baselineTargets)
        }
      }
    case .copyURL:
      copyHintURLAndFinish(hint)
    case .copyText:
      copyHintTextAndFinish(hint)
    case .gesture(let gesture):
      resolveHintPoints([(hint.target, preferredPoint)]) { owner, points in
        owner.performTargetGestureAndFinish(gesture, at: points[0])
      }
    case .click, .multi, .search:
      resolveHintPoints([(hint.target, preferredPoint)]) { owner, points in
        owner.performTargetClick(hint: hint, at: points[0], clickModifiers: held)
      }
    }
  }

  private func preferredHintCommitPoint(for hint: AssignedHint) -> CGPoint {
    let chipFrame = overlay.displayedChipFrame(for: hint, in: hintSession.hints)
    return Self.hintCommitPoint(
      for: hint,
      fontSize: CGFloat(config.overlay.fontSize),
      placement: config.overlay.hintPlacement,
      chipFrame: chipFrame,
      selectingThrough: modeStore.mode.isHold)
  }

  /// Phase 1 of a drag or selection: keep the first point, clear the
  /// typed prefix so the second label starts fresh, and mark the anchor so
  /// the second pick is made against something visible.
  private func anchorTwoPhaseGesture(at point: CGPoint, hint: AssignedHint) {
    hintSession.phase = .labels(anchor: .init(point: point, hint: hint))
    hintSession.prefix = ""
    overlay.filter(prefix: "", hints: hintSession.hints)
    overlay.showSelectionMarker(at: point, targetFrame: hint.target.frame)
  }

  /// A status-bar hint acts on its span. `f` uses the centre of the visible
  /// text; `s` lands one point left of the glyph centre. Only the action
  /// differs (`statusBarHintCommit`). A followed link opens from the URL the
  /// hint carried, without moving the pointer into the menu-bar band.
  private func commitStatusBarHint(_ hint: AssignedHint) {
    let chipFrame = overlay.displayedChipFrame(for: hint, in: hintSession.hints)
    let point = Self.statusBarHintPoint(
      hint.target.frame, bigram: hintSession.isBigramCapture,
      chipFrame: chipFrame,
      selectingThrough: modeStore.mode.isHold)
    let popup = hintSession.statusBarPopupSnapshots[hint.target.id]
    let commit = Self.statusBarHintCommit(
      command: hintSession.command, url: hint.target.url.flatMap { URLParsing.url($0) })
    overlay.hide(renderPersistent: false)
    clearHintSessionState(preservingStatusBarSnapshot: true)
    activationLifecycle.invalidate()
    applyModeOverlay()
    switch commit {
    case .follow(let url):
      overlay.activateStatusBarLink(url)
    case .hover:
      _ = ActionDispatcher.moveCursor(to: ScreenPoint<NSSpace>(point))
      if let popup { overlay.showStatusBarPopup(popup, at: point, preservingContent: true) }
    case .pin:
      if let popup { overlay.activateStatusBarPopup(popup, at: point) }
    }
    overlay.releaseStatusBarHintSnapshot()
  }

  /// Returns an openable web/mail `URL` when committing `target` with `command`
  /// should open its resolved destination directly via `NSWorkspace.shared.open`
  /// instead of synthesizing a pointer click:
  /// - `FlashOCRLink` on a plain primary click (opaque canvases / bare terminals
  ///   rarely respond to an unmodified click on recognized URL text);
  /// - AX-extracted `FlashTerminalLink` (`providerID == "accessibility"`) on a
  ///   plain primary click (non-tmux macOS terminals do not open URLs on a bare
  ///   Shift-click, whereas `plugin:terminals` tmux links keep Shift-click so
  ///   terminal link handlers such as Alacritty's continue to fire).
  static func directOpenURL(
    for target: JumpTarget,
    command: MouseCommand,
    heldModifiers: ClickModifiers
  ) -> URL? {
    guard heldModifiers.isEmpty, command.modifiers.isEmpty, command.action == .leftClick,
      !command.isMulti
    else {
      return nil
    }
    let eligibleRole =
      target.role == JumpTarget.ocrLinkRole
      || (target.role == JumpTarget.terminalLinkRole
        && target.providerID == AppMonitor.accessibilityProviderID)
    guard eligibleRole,
      let raw = target.url?.trimmed, !raw.isEmpty,
      let url = URLParsing.url(raw),
      StatusLinkPolicy.permits(url, schemes: [])
    else {
      return nil
    }
    return url
  }

  /// A resolved click on a discovered target. A chain (`--multi`,
  /// `--sticky`) keeps the session up for its next pick (`ClickChain`);
  /// every other session ends with this click.
  private func performTargetClick(
    hint: AssignedHint, at point: CGPoint, clickModifiers held: ClickModifiers
  ) {
    let target = hint.target
    if let url = Self.directOpenURL(for: target, command: hintSession.command, heldModifiers: held)
    {
      let wasNormalMode = flashMode == .normal
      if let pid = target.pid ?? hintSession.sourceAppPID {
        recordMovement(windowLocationEntry(for: pid) ?? .app(pid: pid), source: "hint_commit")
      }
      overlay.hide(renderPersistent: false)
      clearHintSessionState(preservingStatusBarSnapshot: true)
      activationLifecycle.invalidate()
      applyModeOverlay()
      NSWorkspace.shared.open(
        url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
      if wasNormalMode, flashMode == .normal {
        scheduleNormalModeRecapture()
      }
      return
    }
    let pid = target.pid ?? hintSession.sourceAppPID
    let targetBundleID = pid.flatMap {
      NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
    }
    let origin: SmartInsertPolicy.ClickOrigin =
      hintSession.isBigramCapture ? .bigram(target) : .hint(target)
    let gesture = PointerGesture(
      kind: .click(hintSession.command.action),
      point: point,
      modifiers: ActionDispatcher.hintClickModifiers(
        for: target, requested: hintSession.command.modifiers.union(held)),
      origin: origin,
      // The target carries its owning pid (the focused app at walk time); fall
      // back to the activation-time pid when the provider didn't set one.
      pid: pid,
      targetBundleID: targetBundleID)
    let followUp: PointerCommitFollowUp
    if hintSession.command.isMulti {
      followUp = .rearmHints
    } else if Self.hintOpensMenuBarMenu(target) {
      followUp = .menuBarMenu
    } else if MissionControlSurface.kind(of: target) != nil {
      // The Dock's view has no input and no menu: NORMAL simply recaptures,
      // and keeps letting the Dock read its keys while the view stays open.
      followUp = .recapture
    } else {
      followUp = .finish
    }
    performPointerGesture(gesture, followUp: followUp)
  }

  /// Phase 2 of `--drag` / `--select`: both points are known, so the session
  /// ends and the gesture goes out as one continuous drag, or a click plus
  /// shift-click selection. NORMAL recaptures once the gesture has been
  /// posted, as after every click.
  private func performTwoPhaseGesture(
    from source: CGPoint, to destination: CGPoint, clickModifiers held: ClickModifiers
  ) {
    let kind: PointerGesture.Kind =
      hintSession.command.isSelect ? .select(from: source) : .drag(from: source)
    performPointerGesture(
      PointerGesture(
        kind: kind, point: destination,
        modifiers: hintSession.command.modifiers.union(held),
        origin: .grid, pid: hintSession.sourceAppPID),
      followUp: .recapture)
  }

  /// `--move`: the pointer lands on the point and the session is over. There is
  /// no event to wait for, so NORMAL recaptures at once.
  /// `--copy-url` (Vimium's `yf`): the chosen target's URL goes on the
  /// clipboard. Nothing is clicked, the pointer stays and so does the mode.
  private func copyHintURLAndFinish(_ hint: AssignedHint) {
    overlay.hide(renderPersistent: false)
    clearHintSessionState()
    activationLifecycle.invalidate()
    if let url = hint.target.url, !url.isEmpty { NormalModeDispatcher.copy(url) }
    applyModeOverlay()
  }

  /// `--copy-text`: the chosen target's text, as hint search matches it,
  /// goes on the clipboard; nothing is clicked.
  private func copyHintTextAndFinish(_ hint: AssignedHint) {
    overlay.hide(renderPersistent: false)
    clearHintSessionState()
    activationLifecycle.invalidate()
    if let text = hint.target.accessibilityLabel?.trimmed, !text.isEmpty {
      NormalModeDispatcher.copy(text)
    }
    applyModeOverlay()
  }

  private func movePointerAndFinish(to point: CGPoint) {
    chromeParkedPointer = nil
    overlay.hide(renderPersistent: false)
    clearHintSessionState()
    activationLifecycle.invalidate()
    _ = ActionDispatcher.moveCursor(to: ScreenPoint<NSSpace>(point))
    applyModeOverlay()
  }

  /// `--gesture`: the pointer lands on the point as with `--move`, then the
  /// trackpad gesture runs there. Look Up is the focused app's own action on
  /// the word under the pointer; smart zoom posts the two-finger double tap.
  /// Neither types into the app, so NORMAL recaptures as for a move.
  private func performTargetGestureAndFinish(_ gesture: TargetGesture, at point: CGPoint) {
    movePointerAndFinish(to: point)
    switch gesture {
    case .lookUp: performMappedCommand(.lookUp)
    case .smartZoom: TrackpadGesture.post(.smartMagnify, at: ScreenPoint<NSSpace>(point))
    }
  }

  /// One pointer gesture, resolved from the session and the modifiers held on
  /// the final hint key.
  struct PointerGesture {
    enum Kind {
      case click(JumpAction)
      case drag(from: CGPoint)
      case select(from: CGPoint)
    }
    var kind: Kind
    var point: CGPoint
    var modifiers: ClickModifiers
    /// Explicit provenance of this gesture (`.hint`, `.bigram`, `.grid`,
    /// `.pointer`, `.repeatClick`).
    var origin: SmartInsertPolicy.ClickOrigin
    var pid: pid_t?
    /// Bundle ID of the target window (captured before teardown for terminal /
    /// system-chrome classification in `SmartInsertPolicy`).
    var targetBundleID: String? = nil
    /// Whether `point` lands on a safe external app window (false for Flash
    /// interactive windows, native menu bar / status items, system chrome
    /// layers, and desktop wallpaper).
    var isExternalAppSurface: Bool = true

    /// The discovered target, or nil for grid cells and two-phase gestures.
    var target: JumpTarget? {
      switch origin {
      case .hint(let target), .bigram(let target): return target
      case .grid, .pointer, .repeatClick: return nil
      }
    }

    var action: JumpAction? {
      if case .click(let action) = kind { return action }
      return nil
    }
  }

  /// What the mode does once the gesture has been posted.
  enum PointerCommitFollowUp {
    /// The session is over: enter INSERT on typing targets/terminals, suspend
    /// for native menus, or recapture NORMAL.
    case finish
    /// A menu-bar title's or status item's menu now owns the keyboard.
    case menuBarMenu
    /// `--multi` on targets: discover again for the next selection.
    case rearmHints
    /// `--multi` on the grid: restart it at its full extent.
    case rearmGrid(MouseGrid.Navigation?)
    /// Drags and selections: recapture NORMAL.
    case recapture
  }

  /// The single delivery path for every committed gesture — hint, grid cell,
  /// adjusted point, drag, selection: raise the owning app, tear the session
  /// down (or keep it for `--multi`), post the events off-main, then hand the
  /// mode back.
  private func performPointerGesture(_ gesture: PointerGesture, followUp: PointerCommitFollowUp) {
    let wasNormalMode = flashMode == .normal
    let wasPlainNormal = modeStore.mode == .normal
    // Read before the session is torn down below: cursor-follow's origin lives
    // on the grid navigation.
    let restore = ActionDispatcher.PointerRestore.afterCommit(
      restorePointer: config.hints.restorePointer,
      gridOrigin: hintSession.grid?.pointerOrigin.map { ScreenPoint<NSSpace>($0) })
    let beforeBox: PreClickProbeBox?
    if wasPlainNormal, case .finish = followUp, case .click(let clickAction) = gesture.kind,
      case .probeFocusChange = SmartInsertPolicy.hintCommitAction(
        origin: gesture.origin,
        targetBundleID: gesture.targetBundleID,
        action: clickAction,
        modifiers: gesture.modifiers,
        isChain: false,
        isExternalAppSurface: gesture.isExternalAppSurface,
        flashBundleIdentifier: Bundle.main.bundleIdentifier)
    {
      beforeBox = captureBeforeFocusForProbe(pid: gesture.pid)
    } else {
      beforeBox = nil
    }
    FlashLog.trace(
      "[commit] kind=\(gesture.kind) role=\(gesture.target?.role ?? "-") "
        + "provider=\(gesture.target?.providerID ?? "-") "
        + "point=(\(Int(gesture.point.x)),\(Int(gesture.point.y))) "
        + "modifiers=cmd:\(gesture.modifiers.contains(.command)) "
        + "shift:\(gesture.modifiers.contains(.shift)) "
        + "ctrl:\(gesture.modifiers.contains(.control)) "
        + "alt:\(gesture.modifiers.contains(.option))")
    if let pid = gesture.pid, gesture.target != nil {
      recordMovement(windowLocationEntry(for: pid) ?? .app(pid: pid), source: "hint_commit")
    }
    if restore == .stay, let target = gesture.target {
      let windowFrame =
        overlay.activeWindowBorderFrame ?? gesture.pid.flatMap { activeWindowBorder.frames[$0] }
      if NormalModeDispatcher.isNonScrollableChrome(target: target, windowFrame: windowFrame) {
        chromeParkedPointer = NormalModeDispatcher.ChromeParkedPointer(
          point: gesture.point, pid: gesture.pid)
      } else {
        chromeParkedPointer = nil
      }
    } else {
      chromeParkedPointer = nil
    }
    switch followUp {
    case .finish, .menuBarMenu, .recapture:
      overlay.hide(renderPersistent: false)
      clearHintSessionState(preservingStatusBarSnapshot: true)
    case .rearmHints:
      hintSession.prefix = ""
      overlay.filter(prefix: "", hints: hintSession.hints)
    case .rearmGrid:
      break
    }
    // Raise the owning app before posting so the surface interprets the event.
    // The hinted window is on screen by construction, so no minimized-window
    // AX probe; and when the app already is frontmost there is nothing to
    // settle, so the events go out on this turn.
    let targetApp = gesture.pid.flatMap { NSRunningApplication(processIdentifier: $0) }
    let needsHandoff = Self.hintCommitNeedsFrontmostHandoff(
      targetPID: gesture.pid,
      frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    if let targetApp, needsHandoff {
      RunningApplicationActivation.activate(
        targetApp, options: [], restoringMinimizedWindows: false)
    }
    let recorded = gesture.action.map {
      LastCommittedClick(
        point: gesture.point, action: $0, modifiers: gesture.modifiers, pid: gesture.pid)
    }
    performHintCommit(
      awaitingFrontmost: needsHandoff ? gesture.pid : nil, recording: recorded
    ) { finished in
      let point = ScreenPoint<NSSpace>(gesture.point)
      switch gesture.kind {
      case .click(let action):
        ActionDispatcher.synthesizeClick(
          at: point, action: action, modifiers: gesture.modifiers, restoring: restore,
          completion: finished)
      case .drag(let source):
        ActionDispatcher.synthesizeDrag(
          from: ScreenPoint<NSSpace>(source), to: point, modifiers: gesture.modifiers,
          restoring: restore, completion: finished)
      case .select(let source):
        ActionDispatcher.synthesizeSelection(
          from: ScreenPoint<NSSpace>(source), to: point, modifiers: gesture.modifiers,
          restoring: restore, completion: finished)
      }
    } completion: { owner in
      owner.finishPointerGesture(
        gesture, followUp: followUp, wasNormalMode: wasNormalMode, beforeBox: beforeBox)
    }
  }

  func finishPointerGesture(
    _ gesture: PointerGesture,
    followUp: PointerCommitFollowUp,
    wasNormalMode: Bool,
    beforeBox: PreClickProbeBox? = nil
  ) {
    let action = gesture.action ?? .leftClick
    switch followUp {
    case .finish:
      guard wasNormalMode, flashMode == .normal else { return }
      if action == .rightClick || pointOpensNativeMenuBar(gesture.point) {
        suspendNormalCaptureForNativeSurface(reason: "command_native_menu")
        return
      }
      let commitAction: SmartInsertPolicy.HintCommitAction
      if modeStore.mode == .normal, case .click(let clickAction) = gesture.kind {
        commitAction = SmartInsertPolicy.hintCommitAction(
          origin: gesture.origin,
          targetBundleID: gesture.targetBundleID,
          action: clickAction,
          modifiers: gesture.modifiers,
          isChain: false,
          isExternalAppSurface: gesture.isExternalAppSurface,
          flashBundleIdentifier: Bundle.main.bundleIdentifier)
      } else {
        commitAction = .stayNormal
      }
      switch commitAction {
      case .enterImmediately(let entry):
        enterInsertMode(entry)
      case .probeFocusChange(let entry, let hitTestPoint):
        scheduleNormalModeRecapture()
        if modeStore.mode == .normal {
          awaitTextFocus(in: gesture.pid, reason: gesture.target == nil ? .click : .hint)
          let delays =
            hitTestPoint
            ? ([0] + Self.postClickInsertProbeDelaysMs)
            : Self.postClickInsertProbeDelaysMs
          schedulePostFocusChangeInsertProbe(
            pid: gesture.pid,
            entry: entry,
            beforeBox: beforeBox,
            hitPoint: hitTestPoint ? gesture.point : nil,
            delaysMs: delays)
        }
      case .stayNormal:
        scheduleNormalModeRecapture()
      }
    case .menuBarMenu:
      guard wasNormalMode, flashMode == .normal else { return }
      suspendNormalCaptureForNativeSurface(reason: "menu_bar_menu")
    case .recapture:
      guard wasNormalMode, flashMode == .normal else { return }
      scheduleNormalModeRecapture()
    case .rearmHints:
      switch ClickChain.step(after: chainClick(gesture)) {
      case .rediscover:
        guard !hintSession.hints.isEmpty else { return }
        rediscoverMultiTargets()
      case let step:
        endChain(step)
      }
    case .rearmGrid(let fresh):
      switch ClickChain.step(after: chainClick(gesture)) {
      case .rediscover:
        if let fresh {
          displayMouseGrid(fresh)
        } else {
          cancelOverlay()
        }
      case let step:
        endChain(step)
      }
    }
  }

  /// One click of a chain, as `ClickChain.step` reads it.
  private func chainClick(_ gesture: PointerGesture) -> ClickChain.Click {
    let action = gesture.action ?? .leftClick
    // Mission Control hides the menu bar: its Spaces bar is no menu.
    let inMenuBar =
      gesture.target.flatMap(MissionControlSurface.kind(of:)) == nil
      && pointOpensNativeMenuBar(gesture.point)
    return ClickChain.Click(
      action: action, modifiers: gesture.modifiers, inMenuBar: inMenuBar,
      leavesSurface: MissionControlSurface.clickLeavesView(gesture.target))
  }

  /// A chain's click ended it: the labels go, and the keyboard goes where a
  /// single click would send it — the menu a secondary click opened, else
  /// back to NORMAL.
  private func endChain(_ step: ClickChain.Step) {
    FlashLog.debug("[multi] chain_ended step=\(step)")
    overlay.hide()
    clearHintSessionState()
    guard flashMode == .normal else {
      applyModeOverlay()
      return
    }
    switch step {
    case .nativeMenu:
      suspendNormalCaptureForNativeSurface(reason: "chain_menu")
    case .end, .rediscover:
      applyModeOverlay()
      scheduleNormalModeRecapture()
    }
  }

  /// `--multi`: the click may have changed the app, so its targets are
  /// discovered again rather than the old set shown once more. The walk is
  /// fresh — the click is a user action that invalidates the prepared model —
  /// and targets that persist keep their labels. The old set stays drawn until
  /// the new one replaces it; a commit waits for the walk like any other
  /// activation, and Escape cancels it. An app left with no targets ends the
  /// session silently.
  func rediscoverMultiTargets() {
    // A fresh walk supersedes a refresh still waiting or walking.
    supersedeClickChainRefresh()
    if hintSession.missionControl != nil {
      rediscoverMissionControlTargets()
      return
    }
    guard let pid = hintSession.sourceAppPID, let context = monitor.context(for: pid) else {
      cancelOverlay()
      return
    }
    let previous = hintSession.hints
    // Re-present the current set so the panel re-keys: in non-advanced mode
    // capture rides on panel key status, and the app activation above may
    // have taken it.
    overlay.display(hints: previous)
    monitor.invalidateAfterUserAction(pid: pid, reason: "multi_click")
    let token = activationLifecycle.begin()
    applyModeOverlay()
    // A repair still waiting on the app stops once this activation is gone.
    let isCurrent: () -> Bool = { [weak self] in
      self?.activationLifecycle.isCurrent(token) ?? false
    }
    let forceOCR: Bool
    if case .targetOCR? = hintSession.request {
      forceOCR = true
    } else {
      forceOCR = false
    }
    monitor.discoverAsync(
      context: context, forceOCR: forceOCR, isCurrent: isCurrent
    ) { [weak self] hints, _ in
      guard let self, self.activationLifecycle.complete(token: token) else { return }
      guard !hints.isEmpty else {
        FlashLog.debug("[multi] no_targets pid=\(pid)")
        self.cancelOverlay()
        return
      }
      let relabelled = self.assignHints(
        hints.map(\.target), preserving: previous, region: context.frontWindowFrame)
      self.hintSession.hints = relabelled
      self.hintSession.prefix = ""
      self.overlay.display(hints: relabelled)
      FlashLog.debug("[multi] rediscovered pid=\(pid) hints=\(relabelled.count)")
    }
  }

  /// After a hint-commit click lands, hand control back to normal
  /// mode without stealing key from anything the click just opened.
  /// Left-click commits run the standard recapture — the panel
  /// reclaims the key window so the next keystroke is captured
  /// without leaning on the session event tap. Right-click commits
  /// skip the `makeKey()` step because the menu the click just
  /// opened owns its own modal keyboard session; the tap continues
  /// to route normal-mode keys after the menu dismisses, so we just
  /// refresh the badge + inputMode without poking the panel.
  func restoreNormalModeAfterCommit(action: JumpAction, at point: CGPoint) {
    if action == .rightClick || pointOpensNativeMenuBar(point) {
      suspendNormalCaptureForNativeSurface(reason: "command_native_menu")
      return
    }
    scheduleNormalModeRecapture()
  }

  /// A click at `point` lands in the native menu bar's band, not on Flash's
  /// own bar drawn over it: the menu it opens takes the keyboard.
  func pointOpensNativeMenuBar(_ point: CGPoint) -> Bool {
    let hitsFlashStatusBar = overlay.statusBarClickWindows.contains {
      $0.isVisible && !$0.ignoresMouseEvents && $0.frame.contains(point)
    }
    return Self.pointIsInMenuBar(point) && !hitsFlashStatusBar
  }

  func suspendNormalCaptureForNativeSurface(reason: String) {
    guard modeStore.mode == .normal else { return }
    cancelPostClickInsertProbe(reason: "native_surface")
    noteContextMenuInteraction(reason: reason)
    // Record the native surface as mode context and let the single
    // projection-driven writer set inputMode + capture — no direct `overlay.*`
    // pokes, so the badge and routing can't drift from the mode. Ended by the
    // surface closing, a mode transition, or another app coming forward.
    nativeSurfaceOwnership.begin()
    applyModeOverlay()
  }

  private func dismissTransientPointerStateWithoutRekey(reason: String) {
    let hadActivation = activationInFlight
    guard !hintSession.hints.isEmpty || hadActivation else { return }
    overlay.hide()
    clearHintSessionState()
    if hadActivation {
      invalidateActivation(reason: reason)
    }
  }

  /// Deliver a physical click again; `posted` runs on main once it is.
  private func forwardPhysicalPointerClick(
    _ click: OverlayPointerClick, targetPID: pid_t?, posted: @escaping () -> Void
  ) {
    if let override = forwardPhysicalPointerClickOverride {
      override(click, targetPID, posted)
      return
    }
    let needsHandoff = Self.hintCommitNeedsFrontmostHandoff(
      targetPID: targetPID,
      frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    if let targetPID, needsHandoff,
      let app = NSRunningApplication(processIdentifier: targetPID)
    {
      // The clicked window is on screen by construction.
      RunningApplicationActivation.activate(app, options: [], restoringMinimizedWindows: false)
    }
    FlashLog.trace(
      "[mode] pointer_forward_host_click action=\(click.action) "
        + "point=(\(Int(click.location.x)),\(Int(click.location.y))) "
        + "modifiers=cmd:\(click.modifiers.contains(.command)) "
        + "shift:\(click.modifiers.contains(.shift)) "
        + "ctrl:\(click.modifiers.contains(.control)) "
        + "alt:\(click.modifiers.contains(.option))")
    let post = {
      _ = ActionDispatcher.synthesizeClick(
        at: ScreenPoint<NSSpace>(click.location),
        action: click.action,
        modifiers: click.modifiers,
        completion: posted)
    }
    // Same race as a hint commit: the click this replaces was spent on
    // activation, so re-posting before the app is forward spends it again.
    if let targetPID, needsHandoff {
      whenFrontmost(pid: targetPID, then: post)
    } else {
      post()
    }
  }

  static func physicalPointerClickShouldBeForwarded(
    decision: NormalModePointerPolicy.AppClickDecision,
    click: OverlayPointerClick?,
    targetPID: pid_t?
  ) -> Bool {
    guard decision == .keepNormal, let click else { return false }
    switch click.action {
    case .rightClick:
      return false
    case .leftClick, .middleClick, .doubleClick, .tripleClick:
      break
    }
    // Forward (re-synthesise) the click whenever the original physical click
    // could not have reached the target on its own:
    //   - Flash was the active app → the OS consumed the click as a focus
    //     transfer away from Flash, or
    //   - the clicked window belongs to an app that was NOT frontmost → the
    //     click was consumed activating that app, so the control under the
    //     cursor (e.g. a tmux status-bar tab) never received it.
    // When the target was already the frontmost app the physical click landed
    // directly, so forwarding would double-deliver — skip it.
    if click.flashWasActive { return true }
    if let targetPID, click.frontmostPIDAtClick > 0, targetPID != click.frontmostPIDAtClick {
      return true
    }
    return false
  }

  // MARK: Mouse grid

  /// One keystroke of the mouse grid, forwarded by the panel while the
  /// session routes keys to the grid. Every step is a pure `Navigation`
  /// transition, redrawn by `displayMouseGrid`.
  func overlayDidGrid(_ command: MouseGridKeyCommand) {
    cancelPostClickInsertProbe(reason: "key")
    guard hintSession.surface == .grid, var navigation = hintSession.grid else {
      cancelOverlay()
      return
    }
    if case .cancel = command {
      let origin = navigation.pointerOrigin
      cancelOverlay()
      // Cursor-follow moved the pointer; a cancelled grid puts it back.
      if let origin { _ = ActionDispatcher.moveCursor(to: ScreenPoint<NSSpace>(origin)) }
      return
    }
    // A click is being resolved or posted: later keys wait for its outcome.
    guard !activationLifecycle.inFlight else { return }
    let shape = hintSession.gridShape
    let steps = config.hints.mouseGridSteps
    let current = navigation.current
    let commits = MouseGrid.selectionCommits(
      region: current.region, depth: current.depth, steps: steps, shape: shape)
    switch command {
    case .cancel:
      break  // handled above
    case .cell(let key, let held):
      guard let index = hintSession.gridCellIndex[key], hintSession.hints.indices.contains(index)
      else {
        cancelOverlay()
        return
      }
      let cell = hintSession.hints[index].target.frame
      if commits {
        commitMouseGrid(at: CGPoint(x: cell.midX, y: cell.midY), clickModifiers: held)
      } else {
        navigation.drill(into: cell)
        displayMouseGrid(navigation)
      }
    case .half(let direction, let held):
      let kept = MouseGrid.half(of: current.region, direction)
      if MouseGrid.keepCommits(kept) {
        commitMouseGrid(at: CGPoint(x: kept.midX, y: kept.midY), clickModifiers: held)
      } else {
        navigation.drill(into: kept)
        displayMouseGrid(navigation)
      }
    case .centre(let held):
      if commits {
        commitMouseGrid(
          at: CGPoint(x: current.region.midX, y: current.region.midY), clickModifiers: held)
      } else {
        navigation.centre(shape: shape)
        displayMouseGrid(navigation)
      }
    case .commitHere(let held):
      commitMouseGrid(
        at: CGPoint(x: current.region.midX, y: current.region.midY), clickModifiers: held)
    case .back:
      if hintSession.gridBack(), let restored = hintSession.grid {
        displayMouseGrid(restored)
      } else {
        overlayDidReturnToOrigin()
      }
    case .snap(let direction):
      // The pointer lands on that edge of the region, a hair inside it, so a
      // drag or a hold can start from a grid line. A cancel puts it back.
      if navigation.pointerOrigin == nil {
        navigation.pointerOrigin = NSEvent.mouseLocation
        hintSession.grid = navigation
      }
      _ = ActionDispatcher.moveCursor(
        to: ScreenPoint<NSSpace>(MouseGrid.edgePoint(of: current.region, direction)))
    case .reset:
      navigation.reset()
      displayMouseGrid(navigation)
    case .move(let direction):
      if navigation.move(direction) { displayMouseGrid(navigation) }
    case .screen(let delta):
      let roots = WindowMover.screenLayouts(
        statusBarReservesSpace: statusBarVisible,
        statusBarMonitor: config.statusBar.monitor
      ).map { MouseGrid.gridRoot(of: $0, includeStatusBar: statusBarVisible) }
      if navigation.switchScreen(delta, roots: roots) { displayMouseGrid(navigation) }
    case .toggleFollow:
      hintSession.gridCursorFollows.toggle()
      followMouseGridIfNeeded()
    }
  }

  /// Draw the grid step `navigation` is on and make it the session's.
  func displayMouseGrid(_ navigation: MouseGrid.Navigation) {
    let fontSize = CGFloat(config.overlay.fontSize)
    // The cluster step lays chips out itself, so it needs the exact rendered
    // chip size; the geometry then cannot disagree with what the user sees.
    let chipSize = CGSize(
      width: OverlayPanel.chipWidth(forLabelLength: 1, fontSize: fontSize),
      height: OverlayPanel.chipHeight(forFontSize: fontSize))
    let hints = MouseGrid.hints(
      region: navigation.current.region,
      depth: navigation.current.depth,
      shape: hintSession.gridShape,
      steps: config.hints.mouseGridSteps,
      chipSize: chipSize,
      previewChipSize: config.hints.mouseGridPreview
        ? CGSize(
          width: OverlayPanel.chipWidth(forLabelLength: 2, fontSize: fontSize),
          height: chipSize.height)
        : nil)
    guard !hints.isEmpty else {
      applyModeOverlay()
      return
    }
    activationLifecycle.invalidate()
    var session = hintSession
    session.grid = navigation
    session.hints = hints
    session.gridCellIndex.removeAll(keepingCapacity: true)
    // Only the step's own cells answer a key; the preview is drawn, not typed.
    for (index, hint) in hints.enumerated()
    where hint.target.role != MouseGrid.previewCellRole {
      if let key = hint.label.first { session.gridCellIndex[key] = index }
    }
    session.prefix = ""
    hintSession = session
    // Single projection-driven writer (yields `.hints` with the grid hints up),
    // not a direct `overlay.inputMode` poke.
    applyModeOverlay()
    presentHints(
      hints, prepared: .none, outcome: .none,
      bundleIdentifier: hintSession.sourceAppPID.flatMap {
        NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
      },
      surface: "grid")
    followMouseGridIfNeeded()
  }

  /// Cursor-follow: put the pointer on the region's centre, remembering where
  /// it was the first time so a cancel can restore it.
  private func followMouseGridIfNeeded() {
    guard hintSession.gridCursorFollows, var navigation = hintSession.grid else { return }
    if navigation.pointerOrigin == nil {
      navigation.pointerOrigin = NSEvent.mouseLocation
      hintSession.grid = navigation
    }
    let region = navigation.current.region
    _ = ActionDispatcher.moveCursor(to: ScreenPoint<NSSpace>(x: region.midX, y: region.midY))
  }

  /// Whether picking a target commits the session (`core:hints.committed`)
  /// rather than starting it: not the first point of a drag or selection,
  /// nor of a path on labels, nor the pick an `--adjust` session refines
  /// before its commit key; nor a copy on the grid, which has nothing to
  /// copy. On the grid `--path` and `--adjust` click.
  static func pickCommits(_ command: MouseCommand, anchored: Bool, grid: Bool) -> Bool {
    switch command {
    case .drag, .select: return anchored
    case .copyURL, .copyText: return !grid
    case .click, .move, .gesture, .multi, .search: return true
    }
  }

  /// The grid chose `point`: act on it with the session's command.
  private func commitMouseGrid(at point: CGPoint, clickModifiers held: ClickModifiers) {
    if Self.pickCommits(hintSession.command, anchored: hintSession.anchor != nil, grid: true) {
      noteHintCommitted()
    }
    switch hintSession.command {
    case .drag, .select:
      if let anchor = hintSession.anchor {
        performTwoPhaseGesture(from: anchor.point, to: point, clickModifiers: held)
      } else if hintSession.grid != nil {
        // Phase 1: keep the anchor and restart the grid from its full extent
        // so the second point can land anywhere, not only inside the
        // drilled-down source cell. Backspace can still return to it.
        hintSession.anchorGrid(at: point)
        if let restarted = hintSession.grid { displayMouseGrid(restarted) }
        FlashLog.trace(
          "[commit] grid_two_phase_anchor=(\(Int(point.x)),\(Int(point.y))) "
            + "command=\(hintSession.command) awaiting_second_point")
      } else {
        cancelOverlay()
      }
    case .move:
      movePointerAndFinish(to: point)
    case .copyURL, .copyText:
      // The grid has no targets, so nothing to copy; its parser never makes one.
      cancelOverlay()
    case .gesture(let gesture):
      performTargetGestureAndFinish(gesture, at: point)
    case .click, .multi, .search:
      let command = hintSession.command
      let (surface, clickedContext) = resolvePointerTarget(at: point)
      let targetPID = clickedContext?.processID ?? hintSession.sourceAppPID
      let targetBundleID = surface?.bundleIdentifier ?? clickedContext?.bundleIdentifier
      let isExternalAppSurface = isDirectInsertSurface(
        at: point, surface: surface, includeYieldingStatusBar: false)
      // `--multi` restarts on the same display; its clicks moved the pointer,
      // so there is no origin left to restore.
      let fresh = hintSession.grid.map {
        MouseGrid.Navigation(root: $0.root, screenIndex: $0.screenIndex)
      }
      performPointerGesture(
        PointerGesture(
          kind: .click(command.action), point: point,
          modifiers: command.modifiers.union(held), origin: .grid, pid: targetPID,
          targetBundleID: targetBundleID,
          isExternalAppSurface: isExternalAppSurface),
        followUp: command.isMulti ? .rearmGrid(fresh) : .finish)
    }
  }

  /// One keystroke of the `--search` sub-state (seek & click) or live `/` pivot:
  /// printable characters filter & fuzzy-rank the target set, Tab/Shift-Tab/
  /// Up/Down move the selection, Return commits it, and `Cmd+<label>` performs
  /// a hybrid instant label pick.
  func overlayDidSearch(_ command: HintSearchCommand, clickModifiers: ClickModifiers) {
    cancelPostClickInsertProbe(reason: "key")
    guard var search = hintSession.search else {
      cancelOverlay()
      return
    }
    switch command {
    case .cancel:
      cancelOverlay()
    case .append(let char):
      search.labelPrefix = ""
      search.query.append(char)
      refreshSearchMatches(search)
    case .backspace:
      if !search.labelPrefix.isEmpty {
        search.labelPrefix.removeLast()
        hintSession.phase = .search(search)
        overlay.filter(prefix: search.labelPrefix, hints: hintSession.hints)
        return
      }
      if search.query.isEmpty {
        if search.pivotedFromLabels {
          let allHints = search.allHints
          hintSession.phase = .labels(anchor: nil)
          hintSession.hints = allHints
          hintSession.prefix = ""
          overlay.hintKeyRoute = hintSession.keyRoute
          overlay.hideSelectionMarker()
          overlay.hideSearchHUD()
          overlay.display(hints: allHints)
        }
        return
      }
      search.query.removeLast()
      refreshSearchMatches(search)
    case .step(let delta):
      guard !hintSession.hints.isEmpty else { return }
      search.labelPrefix = ""
      let count = hintSession.hints.count
      search.selectionIndex = ((search.selectionIndex + delta) % count + count) % count
      hintSession.phase = .search(search)
      updateSearchSelectionMarker()
    case .pickLabel(let char):
      guard !hintSession.hints.isEmpty else { return }
      let nextPrefix = (search.labelPrefix + String(char)).uppercased()
      let resolved = Self.resolveSearchLabelPick(
        prefix: nextPrefix, fallbackChar: String(char).uppercased(), in: hintSession.hints)
      switch resolved {
      case .commit(let chosen):
        hintSession.phase = .labels(anchor: nil)
        overlay.hideSelectionMarker()
        overlay.hideSearchHUD()
        // `.command` triggered hybrid label pick, not a Cmd-click.
        let pickModifiers = clickModifiers.subtracting(.command)
        commit(hint: chosen, clickModifiers: pickModifiers)
      case .narrow(let activePrefix):
        search.labelPrefix = activePrefix
        hintSession.phase = .search(search)
        overlay.filter(prefix: activePrefix, hints: hintSession.hints)
      case .none:
        if !search.labelPrefix.isEmpty {
          search.labelPrefix = ""
          hintSession.phase = .search(search)
          overlay.filter(prefix: "", hints: hintSession.hints)
        }
      }
    case .commit:
      guard !hintSession.hints.isEmpty else { return }
      let index = min(search.selectionIndex, hintSession.hints.count - 1)
      let selected = hintSession.hints[index]
      hintSession.phase = .labels(anchor: nil)
      overlay.hideSelectionMarker()
      overlay.hideSearchHUD()
      commit(hint: selected, clickModifiers: clickModifiers)
    }
  }

  enum SearchLabelPickOutcome {
    case commit(AssignedHint)
    case narrow(String)
    case none

    var isNone: Bool {
      if case .none = self { return true }
      return false
    }
  }

  /// Pure resolver for `Cmd+<label>` hybrid instant pick inside `.search`.
  static func resolveSearchLabelPick(
    prefix: String,
    fallbackChar: String,
    in hints: [AssignedHint]
  ) -> SearchLabelPickOutcome {
    func match(_ candidate: String) -> SearchLabelPickOutcome {
      let needle = candidate.lowercased()
      guard !needle.isEmpty else { return .none }
      var matches: [AssignedHint] = []
      for hint in hints where hint.label.lowercased().hasPrefix(needle) {
        matches.append(hint)
        if matches.count > 1 { break }
      }
      if matches.count == 1, matches[0].label.lowercased() == needle {
        return .commit(matches[0])
      }
      if !matches.isEmpty {
        return .narrow(needle)
      }
      return .none
    }
    let first = match(prefix)
    if !first.isNone || prefix == fallbackChar {
      return first
    }
    return match(fallbackChar)
  }

  private func refreshSearchMatches(_ search: HintSession.Search) {
    var search = search
    let matches = HintSearchInterpreter.filter(search.allHints, query: search.query)
    search.selectionIndex = 0
    search.labelPrefix = ""
    hintSession.phase = .search(search)
    hintSession.hints = matches
    overlay.display(hints: matches)
    updateSearchSelectionMarker()
    FlashLog.trace("[search] query_len=\(search.query.count) matches=\(matches.count)")
  }

  func updateSearchSelectionMarker() {
    guard let search = hintSession.search else {
      overlay.hideSelectionMarker()
      overlay.hideSearchHUD()
      return
    }
    let anchorFrame =
      overlay.activeWindowBorderFrame
      ?? hintSession.sourceAppPID.flatMap { activeWindowBorder.frames[$0] }
    let anchor = anchorFrame.map { CGPoint(x: $0.midX, y: $0.midY) }
    if !hintSession.hints.isEmpty {
      let index = min(search.selectionIndex, hintSession.hints.count - 1)
      let hint = hintSession.hints[index]
      overlay.showSelectionMarker(
        at: preferredHintCommitPoint(for: hint), targetFrame: hint.target.frame)
    } else {
      overlay.hideSelectionMarker()
    }
    overlay.showSearchHUD(
      query: search.query,
      selectedIndex: search.selectionIndex,
      matchCount: hintSession.hints.count,
      totalCount: search.allHints.count,
      anchor: anchor)
  }

  /// Replay the last Flash-committed click (`mouse repeat`). Re-raises the
  /// owning app first so the click is interpreted, then posts `repeatCount`
  /// identical clicks, entering INSERT when an unmodified primary repeat lands
  /// on a text input or terminal.
  func performMouseRepeat(repeatCount: Int = 1) {
    guard let last = lastCommittedClick else {
      FlashLog.debug("[repeat] no_previous_click")
      applyModeOverlay()
      return
    }
    guard prepareHintActivation(.repeatLast(repeatCount)) else { return }
    let wasNormalMode = flashMode == .normal
    let wasPlainNormal = modeStore.mode == .normal
    let (surface, clickedContext) = resolvePointerTarget(at: last.point)
    let targetPID = clickedContext?.processID ?? last.pid
    let targetBundleID = clickedContext?.bundleIdentifier
    let isExternalAppSurface = isDirectInsertSurface(
      at: last.point, surface: surface, includeYieldingStatusBar: false)
    let commitAction: SmartInsertPolicy.HintCommitAction =
      wasPlainNormal
      ? SmartInsertPolicy.hintCommitAction(
        origin: .repeatClick,
        targetBundleID: targetBundleID,
        action: last.action,
        modifiers: last.modifiers,
        isExternalAppSurface: isExternalAppSurface,
        flashBundleIdentifier: Bundle.main.bundleIdentifier)
      : .stayNormal
    let beforeBox: PreClickProbeBox?
    if case .probeFocusChange = commitAction {
      beforeBox = captureBeforeFocusForProbe(pid: targetPID)
    } else {
      beforeBox = nil
    }
    let needsHandoff = Self.hintCommitNeedsFrontmostHandoff(
      targetPID: targetPID,
      frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    if let pid = targetPID, needsHandoff,
      let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated
    {
      // Re-clicking a point Flash already clicked: that window is on screen.
      RunningApplicationActivation.activate(app, options: [], restoringMinimizedWindows: false)
    }
    FlashLog.trace(
      "[repeat] point=(\(Int(last.point.x)),\(Int(last.point.y))) "
        + "action=\(last.action) count=\(max(1, repeatCount))")
    // The click queue is serial, so posting the repeats back-to-back keeps
    // them ordered; only the final one carries the recapture completion and
    // restores the pointer, to where it was before the first repeat.
    let count = max(1, repeatCount)
    let restore = ActionDispatcher.PointerRestore.afterCommit(
      restorePointer: config.hints.restorePointer, gridOrigin: nil)
    let origin = NSEvent.mouseLocation
    performHintCommit(awaitingFrontmost: needsHandoff ? targetPID : nil, feedbackAt: last.point) {
      finished in
      for index in 1...count {
        let isLast = index == count
        _ = ActionDispatcher.synthesizeClick(
          at: ScreenPoint<NSSpace>(last.point),
          action: last.action,
          modifiers: last.modifiers,
          restoring: isLast && restore != .stay ? .point(ScreenPoint<NSSpace>(origin)) : .stay,
          completion: isLast ? finished : nil)
      }
    } completion: { owner in
      guard wasNormalMode, owner.flashMode == .normal else { return }
      if last.action == .rightClick || owner.pointOpensNativeMenuBar(last.point) {
        owner.suspendNormalCaptureForNativeSurface(reason: "command_native_menu")
        return
      }
      guard owner.modeStore.mode == .normal else {
        owner.scheduleNormalModeRecapture()
        return
      }
      switch commitAction {
      case .enterImmediately(let entry):
        owner.enterInsertMode(entry)
      case .probeFocusChange(let entry, let hitTestPoint):
        owner.scheduleNormalModeRecapture()
        owner.awaitTextFocus(in: targetPID, reason: .click)
        owner.schedulePostFocusChangeInsertProbe(
          pid: targetPID,
          entry: entry,
          beforeBox: beforeBox,
          hitPoint: hitTestPoint ? last.point : nil,
          delaysMs: [0] + Self.postClickInsertProbeDelaysMs)
      case .stayNormal:
        owner.scheduleNormalModeRecapture()
      }
    }
  }

  func overlayDidHandleMapping(_ event: NSEvent) -> Bool {
    mappings.handle(event: event)
  }

  /// Forward the `[flashlight.aliases]` lookup to the pure helper on
  /// `CandidateFinder` so the panel can rewrite `!g ` → `!google ` in
  /// place. Empty alias map (the default) short-circuits inside the
  /// helper.
  func overlayExpandFlashlightAlias(
    _ text: String, cursorIndex: Int
  ) -> (text: String, cursorIndex: Int)? {
    CandidateFinder.expandFlashlightAlias(
      text: text,
      cursorIndex: cursorIndex,
      aliases: config.flashlight.aliases)
  }

  func overlayDidCancelCommandLine() {
    releaseHeldMouseButton(reason: "command_cancel")
    returnActivationToCoveredApp(reason: "command_cancel")
    finishCommandLineInteraction(reason: "command_cancel")
  }

  /// Hand activation back to the app the command bar covered when the bar
  /// closes without running anything; a submit that opens an app hands it
  /// over through that app's own activation instead.
  ///
  /// `NSApp.deactivate()` and a bare `activate(options:)` are both ignored on
  /// this macOS: Flash stays active with no key window, macOS never makes the
  /// panel key again on the next open, and the command line shows no caret.
  /// The cooperative handoff — yield, then activate from Flash — is the
  /// request that actually moves activation, so the next open starts from a
  /// clean activation and keys the panel.
  func returnActivationToCoveredApp(reason: String) {
    guard NSApp.isActive,
      let context = currentNonFlashContext() ?? normalModeContext(),
      let app = NSRunningApplication(processIdentifier: context.processID),
      !app.isTerminated
    else { return }
    yieldActivation(to: app, reason: reason)
  }

  /// The one request that moves activation from Flash to `app` on this
  /// macOS: yield, then activate it from Flash
  /// (`RunningApplicationActivation.handOff`).
  func yieldActivation(to app: NSRunningApplication, reason: String) {
    let accepted = RunningApplicationActivation.handOff(to: app, yielding: true)
    FlashLog.trace(
      "[mode] return_activation reason=\(reason) "
        + "to=\(app.bundleIdentifier ?? "nil"):\(app.processIdentifier) accepted=\(accepted)")
  }

  func overlayDidUpdateCommandLine(
    _ command: String,
    cursorIndex: Int,
    resetSelection: Bool
  ) {
    guard command.hasPrefix(":") else {
      FlashLog.trace("[input] command_line cancel reason=prompt_erased")
      overlayDidCancelCommandLine()
      return
    }
    if resetSelection {
      finder.selectedIndex = 0
    }
    // A real edit ends history recall: the next up/down stashes this buffer and
    // starts from the newest entry again.
    commandLineHistory.endRecall()
    refreshCommandLine(text: command, cursorIndex: cursorIndex)
  }

  func overlayDidMoveCommandLineSelection(_ delta: Int) -> Bool {
    // History recall claims up/down (and ctrl+p/n) on an empty prompt or once a
    // recall is under way; otherwise the flashlight candidate list or the
    // command-completion list keeps the arrows. See `commandLineMoveTarget`.
    let target = NormalModeDispatcher.commandLineMoveTarget(
      bodyIsEmpty: NormalModeDispatcher.commandLineBodyIsEmpty(overlay.commandLineText),
      isRecalling: commandLineHistory.isRecalling,
      hasCandidateQuery:
        NormalModeDispatcher.commandLineCandidateQuery(overlay.commandLineText) != nil,
      hasCompletions: !finder.completions.isEmpty)
    // A list re-render must keep the caret where the user actually has it (they
    // may have moved it with an arrow/click without notifying us) rather than
    // forcing the stale stored index and jumping it to the line end.
    if target == .candidates || target == .completions {
      overlay.syncCommandLineCursorFromField()
    }
    switch target {
    case .candidates:
      guard !finder.matches.isEmpty else {
        refreshCommandLine(
          text: overlay.commandLineText,
          cursorIndex: overlay.commandLineCursorIndex)
        return true
      }
      // At the top candidate, one more "up" crosses into history (the stash
      // holds the current query, so stepping back down returns to this list).
      if NormalModeDispatcher.commandLineListTopEntersHistory(
        delta: delta, selectedIndex: finder.selectedIndex)
      {
        return recallCommandLineHistory(delta: delta)
      }
      finder.selectedIndex = min(
        max(finder.selectedIndex + delta, 0),
        finder.matches.count - 1)
      // Re-render the suggestion list with the new highlighted row only;
      // skip `refreshCommandLine` so we don't re-run the candidate search
      // for an unchanged query.
      overlay.displayCommandLine(
        overlay.commandLineText,
        suggestions: candidateFinderDisplayItems(),
        cursorIndex: overlay.commandLineCursorIndex)
      return true
    case .completions:
      // Same crossover as the candidate list: "up" from the top completion
      // steps into history rather than clamping.
      if finder.completions.selection.entersHistory(movingBy: delta) {
        return recallCommandLineHistory(delta: delta)
      }
      // From no highlighted row, the first move lands on the first row.
      finder.completions.selection = finder.completions.selection.moved(
        by: delta, count: finder.completions.matches.count)
      overlay.displayCommandLine(
        overlay.commandLineText,
        suggestions: commandLineCompletionDisplayItems(),
        emptyText: "no matching command",
        cursorIndex: overlay.commandLineCursorIndex)
      return true
    case .history:
      return recallCommandLineHistory(delta: delta)
    }
  }

  /// up/down (and ctrl+n/p, which route here) recall past commands when no
  /// candidate or completion list is active — `delta < 0` steps to older
  /// entries; `delta > 0` steps toward newer and finally back to the
  /// in-progress buffer the user had typed before recalling.
  private func recallCommandLineHistory(delta: Int) -> Bool {
    guard let text = commandLineHistory.step(delta, buffer: overlay.commandLineText) else {
      return false
    }
    refreshCommandLine(text: text, cursorIndex: text.count)
    return true
  }

  /// `<tab>` in command-line mode. Two paths:
  ///
  ///   * Command-line *completions* (`:help <topic>`, `:plugins <sub>`,
  ///     `:<plugin> <action>`): insert the selected completion's
  ///     `value` into the buffer without sending — the user can keep
  ///     typing args, or hit `<cr>` to send.
  ///   * Candidate *finder* (`:flashlight` / `:emojis`):
  ///     `<tab>` submits final location rows, otherwise inserts the selected
  ///     candidate's canonical command text.
  ///     Cycling moves to arrow keys and `<shift-tab>`.
  func overlayDidInsertCommandLineSelection() -> Bool {
    if NormalModeDispatcher.commandLineCandidateQuery(overlay.commandLineText) != nil {
      actOnSelectedCandidateFinderCandidate(
        submit: false, allowFinisher: false, submitFinalDestinations: true)
      return true
    }
    if applySelectedCommandLineCompletionInPlace() {
      return true
    }
    return overlayDidMoveCommandLineSelection(1)
  }

  /// `<cmd+cr>` in command-line mode: force-submit the selected
  /// flashlight candidate (dispatch for bangs, open for real
  /// candidates). Synthetic source-filter completion rows still only
  /// insert `@type `. The `<cr>` path is insert-first unless a
  /// source marks the row as a finisher or the typed primary title is
  /// exact; `<tab>` submits final location rows and otherwise inserts.
  func overlayDidForceSubmitCommandLineSelection() {
    if NormalModeDispatcher.commandLineCandidateQuery(overlay.commandLineText) == nil {
      // No flashlight active; mirror plain `<cr>` for a regular command
      // line so the chord stays predictable.
      submitCommandLine(overlay.commandLineText)
      return
    }
    actOnSelectedCandidateFinderCandidate(submit: true)
  }

  func overlayDidSubmitCommandLine(_ command: String) {
    Trace.ensure(.commandLine) { submitCommandLine(command) }
  }

  func overlayDidSubmitCommandLine(_ command: String, variant: CommandLineSubmitVariant) {
    Trace.ensure(.commandLine) { submitCommandLine(command, variant: variant) }
  }

  func overlayDidTogglePinOfCommandLineSelection() -> Bool {
    performSelectedCandidateRowAction(.togglePin)
  }

  /// Generic in-place row action (`⌘P` pin toggle, etc.) dispatched uniformly
  /// to whichever core or plugin source owns the selected candidate.
  func performSelectedCandidateRowAction(_ action: CandidateRowAction) -> Bool {
    guard NormalModeDispatcher.commandLineCandidateQuery(overlay.commandLineText) != nil,
      finder.matches.indices.contains(finder.selectedIndex)
    else { return false }
    let row = finder.matches[finder.selectedIndex].candidate
    switch registry.performRowAction(action, on: row) {
    case .unhandled:
      return false
    case .handled(let followPayload, let followSource):
      if let followPayload, let followSource {
        finder.followedRow = (followPayload, followSource)
      }
      return true
    case .alert(let message):
      MainActor.assumeIsolated {
        overlay.displayAlert(.message(message, style: .error))
      }
      return true
    }
  }

  /// `Cmd+1`..`Cmd+9` in Flashlight: jump directly to visible row `index` and
  /// execute it immediately.
  func overlayDidSelectCommandLineIndex(_ index: Int) -> Bool {
    guard index >= 0,
      NormalModeDispatcher.commandLineCandidateQuery(overlay.commandLineText) != nil,
      !finder.matches.isEmpty
    else { return false }
    let window = CandidateFinder.displayWindow(
      count: finder.matches.count,
      selectedIndex: finder.selectedIndex,
      windowSize: commandBarSuggestionCount)
    let targetIndex = window.lowerBound + index
    guard finder.matches.indices.contains(targetIndex) else { return false }
    finder.selectedIndex = targetIndex
    actOnSelectedCandidateFinderCandidate(submit: true)
    return true
  }

  /// `ctrl+r {x}` on the command line: Vim's `":` is the last command line,
  /// every other name a register (`RegisterStore`), the clipboard included.
  func overlayRegisterText(_ name: Character) -> String? {
    Self.commandLineRegisterText(
      name, registers: registers, lastCommandLine: macros.lastCommandLine)
  }

  static func commandLineRegisterText(
    _ name: Character, registers: RegisterStore, lastCommandLine: String?
  ) -> String? {
    if name == ":" {
      return lastCommandLine.map { $0.hasPrefix(":") ? String($0.dropFirst()) : $0 }
    }
    guard NormalModeInterpreter.isRegisterNameChar(name), name != "_" else { return nil }
    return registers.read(register: String(name))
  }

  func openSourceItem(matching target: String) {
    sourceItemResolutionGeneration &+= 1
    let generation = sourceItemResolutionGeneration
    registry.resolveCandidate(
      matching: target, precedence: buildCandidateFinderPrecedenceTable()
    ) { [weak self] item in
      guard let self, generation == self.sourceItemResolutionGeneration else { return }
      guard let item else {
        FlashLog.warn("[app] open_no_source_item")
        return
      }
      self.openSourceItem(item)
    }
  }

  /// The flashlight settles before a chosen row acts: the bar hides, the
  /// command line resets and the mode's capture returns.
  private func settleFlashlightForRow() {
    MainActor.assumeIsolated {
      overlay.hide()
    }
    resetCommandLineState()
    applyModeOverlay()
  }

  /// `variant` is the modified Return that chose the row (`Shift-Return` or
  /// `Option-Return`), handled identically across core sources, native plugins,
  /// and wire plugins via declarative `Candidate.variants` overrides and
  /// `CandidateResolutionRequest.variant`. A row that carries `confirm` asks
  /// first: nothing of it runs, its effect included, until the user answers `y`,
  /// which comes back here with `confirmed`.
  func openSourceItem(
    _ candidate: Candidate, recordMovement shouldRecordMovement: Bool = true,
    insertionTargetPID: pid_t? = nil, movementGeneration: UInt64? = nil,
    variant: CommandLineSubmitVariant? = nil, confirmed: Bool = false
  ) {
    let candidate = !confirmed ? candidate.applying(variant: variant) : candidate
    if !confirmed, let prompt = candidate.confirm.flatMap(PluginProtocol.confirmPrompt) {
      // The flashlight settles first; the question then owns the keyboard.
      settleFlashlightForRow()
      presentConfirmation(
        HintSession.Confirmation(
          prompt: prompt,
          action: .row(
            .init(
              candidate: candidate, recordMovement: shouldRecordMovement,
              insertionTargetPID: insertionTargetPID, variant: variant))))
      return
    }
    let descriptor = registry.descriptor(forSource: candidate.source)
    let recordsFrecency = descriptor?.frecency ?? true
    switch candidate.effect {
    case .copyText(let text):
      settleFlashlightForRow()
      NormalModeDispatcher.copy(text)
      return
    case .insertText(let text):
      if shouldRecordMovement, recordsFrecency, let key = FrecencyMapper.itemKey(for: candidate) {
        frecencyStore?.recordOpen(itemKey: key)
      }
      insertText(
        text, viaClipboard: !CandidateFinder.insertionTypesDirectly(text),
        targetPID: insertionTargetPID)
      return
    case .openURL(let raw):
      settleFlashlightForRow()
      if let url = URLParsing.url(raw), url.scheme != nil {
        // Async: the synchronous variant is a LaunchServices round trip on main.
        NSWorkspace.shared.open(
          url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
      }
      return
    case .openApplication(let bundleID):
      settleFlashlightForRow()
      if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
        NSWorkspace.shared.openApplication(
          at: appURL, configuration: NSWorkspace.OpenConfiguration())
      } else {
        FlashLog.warn("[flashlight] open effect: no app for bundle id \(bundleID)")
      }
      return
    case nil:
      break
    }
    if shouldRecordMovement {
      if candidate.isLocation || descriptor?.kind == .locations {
        recordMovement(.candidate(candidate), source: "source_open")
      }
      // Frecency persists across restarts via the flat-JSON store,
      // not the movement stack — record it here so a chosen
      // candidate sorts higher next time.
      if recordsFrecency, let key = FrecencyMapper.itemKey(for: candidate) {
        frecencyStore?.recordOpen(itemKey: key)
      }
    }
    let effectiveTargetPID = insertionTargetPID ?? finder.invocationTargetPID
    settleFlashlightForRow()

    registry.resolveCandidate(
      candidate,
      request: CandidateResolutionRequest(
        confirmed: confirmed, variant: variant, targetPID: effectiveTargetPID)
    ) { [weak self] result in
      guard let self else { return }
      if let movementGeneration {
        guard movementGeneration == self.movementLocationResolutionGeneration else { return }
        if !result.didResolve { self.movementHistory.stopSettling() }
      }
      if let pid = result.targetPID {
        // Plugin candidates (e.g. a tmux window) run their side effect
        // inside the plugin process and hand back a `target_pid` for the
        // app that hosts the result — the plugin can't raise a macOS app
        // itself, so the core must. App/browser candidates already
        // activate inside their own source; re-raising the same pid here
        // is idempotent and keeps the one code path correct for both.
        if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
          RunningApplicationActivation.activate(app, options: [.activateAllWindows])
        }
        self.normalModeTargetPID = pid
      } else if result.didResolve {
        if movementGeneration == nil, let message = result.message, !message.isEmpty,
          message.utf8.count <= PluginProtocol.maxAlertTitleBytes
        {
          MainActor.assumeIsolated {
            self.overlay.displayAlert(.message(message))
          }
        }
      } else if !result.didResolve {
        // Bumped to `warn` because a silent failure here is exactly the
        // "I picked the tmux window and nothing happened" case — the
        // log line is the only breadcrumb the user can correlate with
        // the plugin's own log inside `~/Library/Logs/Flash/flash.log`.
        FlashLog.warn(
          "[flashlight] unresolved candidate source=\(candidate.sourceID) kind=\(candidate.kind)"
        )
        // A row the user picked says why it failed, in its source's words,
        // while they fit an alert; a history step back to a row that is
        // gone stays silent.
        if movementGeneration == nil, let reason = result.failureReason,
          reason.utf8.count <= PluginProtocol.maxAlertTitleBytes
        {
          MainActor.assumeIsolated {
            self.overlay.displayAlert(.message(reason, style: .error))
          }
        }
      }
      if shouldRecordMovement, let navigationURL = result.navigationURL {
        self.movementHistory.refine(
          current: .route(navigationURL, pid: result.targetPID ?? candidate.pid),
          identify: self.movementIdentity)
      }
      self.refreshCurrentModeSideEffects(reason: "source_resolved")
      self.scheduleNormalModeRecapture()
    }
  }
}

extension AppDelegate: OverlaySurfaceSwitching {
  func overlayDidSwitchSurface(_ kind: HintSurfaceSwitch) {
    guard !activationLifecycle.inFlight, let current = hintSession.request,
      let next = HintSurfaceSwitching.request(from: current, kind: kind)
    else { return }
    FlashLog.trace("[overlay] switch_surface kind=\(kind)")
    activateSwitchedSurface(next, origin: hintSession.origin ?? current)
  }

  @discardableResult
  func overlayDidReturnToOrigin() -> Bool {
    guard !activationLifecycle.inFlight, let origin = hintSession.origin else { return false }
    FlashLog.trace("[overlay] return_to_origin")
    performHintActivation(origin)
    return true
  }
}

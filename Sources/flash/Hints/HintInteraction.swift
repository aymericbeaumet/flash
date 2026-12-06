import AppKit
import Carbon.HIToolbox
import FlashCore
import QuartzCore

enum HintActivationRequest {
  case target(MouseCommand, AppContext?)
  case targetOCR(MouseCommand, AppContext?)
  case screen(MouseCommand)
  /// `mouse target --scope=system`: Dock + Menu Bar + Notification Center.
  case system(MouseCommand)
  /// `mouse screens`: one numbered hint per display.
  case screens(ScreenSelectRequest)
  case grid(MouseGridRequest, AppContext?)
  case pointer
  case scroll
  case repeatLast(Int)
  /// `mouse text`: bigram jump or Space → word-start labels.
  case text(MouseCommand, AppContext?)
  /// A question gating a command; see `Confirmation.swift`.
  case confirm(HintSession.Confirmation)
  /// `window switch`; see `WindowSwitcherCommands.swift`.
  case windowSwitcher
}

extension AppDelegate {
  /// AX/plugin verification may block, so it runs on its own `.userInteractive`
  /// `commitQueue` rather than `axQueue`, ensuring pressing the final hint key
  /// never stalls behind a background walk. Cancellation or replacement
  /// invalidates its `.pendingCommit` token.
  func resolveHintPoints(
    _ selections: [(target: JumpTarget, point: CGPoint)],
    completion: @escaping (AppDelegate, [CGPoint]) -> Void
  ) {
    guard !activationLifecycle.inFlight else { return }
    guard selections.contains(where: { $0.target.resolveClickPoint != nil }) else {
      completion(self, selections.map(\.point))
      return
    }
    guard let token = activationLifecycle.prepareCommit() else { return }
    monitor.commitQueue.async { [weak self] in
      var points: [CGPoint] = []
      for selection in selections {
        guard let point = selection.target.resolvedClickPoint(preferred: selection.point) else {
          // The gesture is dropped here: the user pressed a hint label and
          // gets no click at all, so this is warn-level, not a trace crumb.
          FlashLog.warn(
            "[commit] captured_target_unavailable provider=\(selection.target.providerID) "
              + "role=\(selection.target.role ?? "?") "
              + "point=(\(Int(selection.point.x)),\(Int(selection.point.y))); click dropped")
          DispatchQueue.main.async {
            guard let self, self.activationLifecycle.completePendingCommit(token: token) else {
              return
            }
            // A chain discovers again and waits for the next pick instead.
            if ClickChain.survivesUnavailableTarget(self.hintSession),
              !self.hintSession.hints.isEmpty
            {
              self.hintSession.prefix = ""
              self.rediscoverMultiTargets()
            } else {
              self.cancelOverlay()
            }
          }
          return
        }
        points.append(point)
      }
      DispatchQueue.main.async {
        guard let self, self.activationLifecycle.completePendingCommit(token: token) else {
          return
        }
        completion(self, points)
      }
    }
  }

  func prepareHintActivation(_ request: HintActivationRequest) -> Bool {
    cancelHoverRehint()
    guard activationLifecycle.requestReplacement(request) else { return false }
    switch modeStore.mode {
    case .command: dispatchMode(.closeCommand(reason: "hint_activation"))
    case .terminal: dismissPopup(restoreApplication: false)
    default: break
    }
    overlay.hide()
    clearHintSessionState()
    beginHintSession()
    hintSession.request = request
    return true
  }

  /// Tab or Shift-Tab while labels are up: the same click on another surface.
  /// `origin` is where Backspace returns to, carried across chained switches.
  func activateSwitchedSurface(_ request: HintActivationRequest, origin: HintActivationRequest) {
    performHintActivation(request)
    hintSession.origin = origin
  }

  /// Fix how the new session reads keys, and arm its latency probe while
  /// still inside the interaction that asked for it.
  private func beginHintSession() {
    // When this activation was triggered directly by our live session keyboard
    // tap and secure input was not observed, the tap just delivered the key —
    // proving secure input is off without paying an HIToolbox IPC.
    let tapDeliveredKey =
      Trace.currentTrigger?.origin == .key
      && keyboardCaptureTap != nil
      && !secureInputObserved
      && !frontmostAppIsFullScreen
    let secure = tapDeliveredKey ? false : IsSecureEventInputEnabled()
    noteSecureInput(secure)
    // A suspended tap hears no key, as under secure input.
    hintSession.capture = KeyboardCaptureTap.sessionCapture(
      tapInstalled: keyboardCaptureTap != nil && !frontmostAppIsFullScreen,
      secureInputEnabled: secure)
    if keyboardCaptureTap != nil, secure || frontmostAppIsFullScreen {
      FlashLog.info(
        "[activation] capture=key_window reason="
          + (secure ? "secure_input" : "keyboard_suspended"))
    }
    hintSession.latencyProbe = HintLatencyProbe.arm(Trace.currentTrigger)
  }

  /// Draw an activation's hints. The first display of an activation also
  /// logs `[latency] hints_visible`, from the completion of the Core
  /// Animation transaction that commits them, and records a target
  /// activation in `hintActivationStats`.
  func presentHints(
    _ hints: [AssignedHint], prepared: HintLatencyProbe.Prepared,
    outcome: HintLatencyProbe.Outcome, bundleIdentifier: String?, surface: String,
    missReason: PreparedModelMiss? = nil, missContext: PreparedModelMissContext? = nil
  ) {
    announceHintSession(surface: surface, targets: hints.count)
    guard let probe = hintSession.latencyProbe else {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      overlay.display(hints: hints)
      CATransaction.commit()
      CATransaction.flush()
      return
    }
    hintSession.latencyProbe = nil
    let appClass = HintLatencyProbe.appClass(AppTraits.cached(bundleIdentifier: bundleIdentifier))
    let targets = hints.count
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    CATransaction.setCompletionBlock { [weak self] in
      let visibleAt = ProcessInfo.processInfo.systemUptime
      let line = probe.line(
        visibleAt: visibleAt, prepared: prepared, outcome: outcome, targets: targets,
        appClass: appClass, bundleIdentifier: bundleIdentifier, surface: surface,
        missReason: missReason, missContext: missContext)
      Trace.run(in: probe.trace) { FlashLog.info(line) }
      probe.recordTelemetry(
        endedAt: visibleAt, surface: surface, outcome: outcome.rawValue,
        appClass: appClass.rawValue, targets: targets)
      self?.recordHintActivation(
        bundleIdentifier: bundleIdentifier, surface: surface, ms: probe.elapsedMs(at: visibleAt),
        empty: outcome == .empty)
    }
    overlay.display(hints: hints)
    CATransaction.commit()
    CATransaction.flush()
  }

  /// An activation that ends without drawing anything spends its probe here:
  /// `[latency] hints_empty` at `info`, so a silent "pressed f, nothing
  /// happened" is visible in the log. No UI (rule 6). `path` says where
  /// discovery gave up. `countsForApp` is false when the app is not why
  /// (a missing grant), so the per-app record only judges discovery.
  func endHintActivationEmpty(
    bundleIdentifier: String?, path: String, surface: String, countsForApp: Bool = true
  ) {
    guard let probe = hintSession.latencyProbe else { return }
    hintSession.latencyProbe = nil
    let endedAt = ProcessInfo.processInfo.systemUptime
    let line = probe.emptyLine(
      endedAt: endedAt, bundleIdentifier: bundleIdentifier, path: path, surface: surface)
    Trace.run(in: probe.trace) { FlashLog.info(line) }
    probe.recordTelemetry(
      endedAt: endedAt, surface: surface, outcome: "empty", appClass: nil, targets: 0)
    guard countsForApp else { return }
    recordHintActivation(
      bundleIdentifier: bundleIdentifier, surface: surface, ms: probe.elapsedMs(at: endedAt),
      empty: true)
  }

  /// Only the focused app's target hints (`f` and its variants) are kept
  /// per app; the grid and the system surfaces are not an app's discovery.
  private func recordHintActivation(
    bundleIdentifier: String?, surface: String, ms: Double, empty: Bool
  ) {
    guard surface == "targets", let bundleIdentifier else { return }
    hintActivationStats.record(bundleIdentifier: bundleIdentifier, ms: ms, empty: empty)
  }

  /// Whether secure input was on the last time Flash looked. The tap and a
  /// hint activation publish a change; `SecureInputFixer` publishes the
  /// samples the tap cannot see. Shown as `#{flash.secure_input}`.
  func noteSecureInput(_ enabled: Bool) {
    guard enabled != secureInputObserved else { return }
    secureInputObserved = enabled
    FlashLog.debug("[input] secure_input=\(enabled ? "on" : "off")")
    statusBarController?.updateSecureInput(enabled)
    debugStateDidChange()
  }

  func performHintActivation(_ request: HintActivationRequest) {
    switch request {
    case .target(let command, let context):
      activateMouseTarget(
        command, contextOverride: context.flatMap { monitor.context(for: $0.processID) })
    case .targetOCR(let command, let context):
      activateMouseTarget(
        command, contextOverride: context.flatMap { monitor.context(for: $0.processID) },
        forceOCR: true)
    case .screen(let command): activateScreenScopeHints(command)
    case .system(let command): activateSystemScopeHints(command)
    case .screens(let request): activateScreens(request)
    case .grid(let request, let context):
      activateMouseGrid(
        request, contextOverride: context.flatMap { monitor.context(for: $0.processID) })
    case .pointer: enterPointerMode()
    case .scroll: activateScrollTargetHints()
    case .repeatLast(let count): performMouseRepeat(repeatCount: count)
    case .text(let command, let context):
      activateMouseText(
        command, contextOverride: context.flatMap { monitor.context(for: $0.processID) })
    case .confirm(let confirmation):
      presentConfirmation(confirmation)
    case .windowSwitcher:
      presentWindowSwitcher()
    }
  }

  /// The token covers the delay, dispatch, and completion. Input which has
  /// started always finishes; cancellation only suppresses its UI/mode outcome.
  /// How long a commit will wait for the target app to actually come
  /// forward. Long enough for a real handoff, short enough that an app which
  /// refuses activation still gets its click instead of the gesture vanishing.
  static let frontmostHandoffTimeoutMs = 400

  /// Whether the click has to wait for a focus handoff at all.
  static func hintCommitNeedsFrontmostHandoff(
    targetPID: pid_t?, frontmostPID: pid_t?
  ) -> Bool {
    let activates: Bool
    if let targetPID, let app = NSRunningApplication(processIdentifier: targetPID) {
      // An agent that shows a dialog (Gatekeeper) never becomes the frontmost
      // app. Waiting for it to do so only delays the click.
      activates = app.activationPolicy == .regular
    } else {
      activates = true
    }
    return hintCommitNeedsFrontmostHandoff(
      targetPID: targetPID, frontmostPID: frontmostPID, targetActivates: activates)
  }

  static func hintCommitNeedsFrontmostHandoff(
    targetPID: pid_t?, frontmostPID: pid_t?, targetActivates: Bool
  ) -> Bool {
    guard let targetPID, targetActivates else { return false }
    return targetPID != frontmostPID
  }

  /// `NSRunningApplication.activate` is advisory and asynchronous: it returns
  /// long before the app is frontmost. A click posted in that window lands on
  /// whoever still is — macOS spends it raising a window, or another app eats
  /// it outright — which is the hint click that "doesn't go through". Wait for
  /// the workspace to confirm the switch instead of guessing at a delay, and
  /// fall back after `frontmostHandoffTimeoutMs` so a refusing app cannot
  /// strand the gesture. Returns a cancellation closure that immediately
  /// removes both observers and cancels the timeout timer; a Space switch
  /// cancels the handoff so the click cannot land on a different Space.
  @discardableResult
  func whenFrontmost(
    pid: pid_t,
    onSpaceChange: (() -> Void)? = nil,
    then body: @escaping () -> Void
  ) -> () -> Void {
    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
      body()
      return {}
    }
    var activateObserver: NSObjectProtocol?
    var spaceObserver: NSObjectProtocol?
    var timeoutWork: DispatchWorkItem?
    var settled = false
    let teardown: () -> Void = {
      let nc = NSWorkspace.shared.notificationCenter
      if let activateObserver { nc.removeObserver(activateObserver) }
      if let spaceObserver { nc.removeObserver(spaceObserver) }
      activateObserver = nil
      spaceObserver = nil
      timeoutWork?.cancel()
      timeoutWork = nil
    }
    let finish: (Bool) -> Void = { confirmed in
      guard !settled else { return }
      settled = true
      teardown()
      if !confirmed {
        FlashLog.warn(
          "[click] focus handoff timed out pid=\(pid) "
            + "after=\(Self.frontmostHandoffTimeoutMs)ms; clicking anyway")
      }
      body()
    }
    let cancel: () -> Void = {
      guard !settled else { return }
      settled = true
      teardown()
    }
    let nc = NSWorkspace.shared.notificationCenter
    activateObserver = nc.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { note in
      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      guard app?.processIdentifier == pid else { return }
      finish(true)
    }
    spaceObserver = nc.addObserver(
      forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
    ) { _ in
      guard !settled else { return }
      cancel()
      onSpaceChange?()
    }
    let work = DispatchWorkItem { finish(false) }
    timeoutWork = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + .milliseconds(Self.frontmostHandoffTimeoutMs), execute: work)
    return cancel
  }

  /// `feedbackAt` is where `[overlay] click_feedback` draws its ring; a
  /// recorded click draws it at its own point.
  func performHintCommit(
    awaitingFrontmost awaitedPID: pid_t? = nil,
    recording click: LastCommittedClick? = nil,
    feedbackAt feedbackPoint: CGPoint? = nil,
    action: @escaping (@escaping () -> Void) -> Void,
    completion: @escaping (AppDelegate) -> Void
  ) {
    MainThreadActivity.note("hint_commit")
    guard let token = activationLifecycle.prepareCommit(handoffTo: awaitedPID) else { return }
    applyModeOverlay()
    let feedbackPoint = feedbackPoint ?? click?.point
    let start = { [weak self] in
      guard let self, self.activationLifecycle.startCommit(token: token) else { return }
      if let click { self.lastCommittedClick = click }
      // The ring follows the click onto the queue, never ahead of it.
      defer {
        if let feedbackPoint, self.config.overlay.clickFeedback {
          self.overlay.showClickFeedback(at: feedbackPoint)
        }
      }
      action { [weak self] in
        guard let self,
          let result = self.activationLifecycle.completeCommit(token: token)
        else { return }
        if self.hintSession.hints.isEmpty { self.overlay.releaseStatusBarHintSnapshot() }
        if result.applyOutcome { completion(self) }
        if !result.applyOutcome, result.replacement == nil {
          self.applyModeOverlay()
          self.scheduleNormalModeRecapture()
        }
        if let replacement = result.replacement { self.performHintActivation(replacement) }
      }
    }
    if let awaitedPID {
      let cancel = whenFrontmost(
        pid: awaitedPID,
        onSpaceChange: { [weak self] in
          self?.cancelOverlay(departure: .spaceChanged)
        },
        then: start)
      activationLifecycle.setPendingCancel(token: token, cancel)
    } else {
      start()
    }
  }

  /// Forget the session. A button `mouse button` or pointer mode's `v`
  /// holds survives it — a `--move` commit or a replacing activation carries
  /// the drag on — until Escape, `mode leave` or quit releases it.
  func clearHintSessionState(preservingStatusBarSnapshot: Bool = false) {
    keyboardCaptureTap?.setSwitcherHoldModifiers(nil)
    bigramSearch?.invalidate()
    supersedeClickChainRefresh()
    noteHintSessionEnding(hintSession)
    hintSession = HintSession()
    if !preservingStatusBarSnapshot, !activationLifecycle.isCommitting {
      overlay.releaseStatusBarHintSnapshot()
    }
    presentPendingMonitorAlert()
  }
}

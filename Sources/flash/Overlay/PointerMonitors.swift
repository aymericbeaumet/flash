import AppKit
import Darwin
import FlashCore

extension OverlayPanel {
  /// Install the dismissal event monitors once at `init`. The closures
  /// gate on overlay state so transient (hint) and capture (normal-mode)
  /// surfaces share one monitor pair instead of churning install/remove
  /// per activation.
  ///
  /// Dismissal triggers: scroll wheel, any mouse-button press. Mouse
  /// move is intentionally NOT a dismissal trigger because the
  /// pointer can drift past the overlay while the user is reaching
  /// for a key. Non-matching keystrokes are dismissed by
  /// `AppDelegate.overlayDidCommit` when no hint label matches the
  /// running prefix.
  func installPointerMonitors() {
    let mask: NSEvent.EventTypeMask = [
      .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
    ]
    pointerGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) {
      [weak self] event in
      // A press in another app, the desktop or the menu bar ends a hover
      // preview. Presses on Flash's own bar and popup are local events their
      // views handle (a link click, pinning a popup).
      if event.type != .scrollWheel {
        self?.relinquishShownStatusPopup(reason: "pointer_click")
      }
      self?.deliverPointerIntent(for: event)
    }
    pointerLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) {
      [weak self] event in
      self?.deliverPointerIntent(for: event)
      return event
    }
  }

  /// Outcome of classifying a physical `.scrollWheel` event for prepared-model
  /// freshness without dispatching work on 125 Hz mid-gesture ticks.
  enum ScrollGestureRefreshSignal: Equatable {
    /// Scroll or inertial momentum started: suppress any pending settle wake.
    case active
    /// Inertial momentum ended: invalidate and refresh once per gesture.
    case ended
    /// Touch lift (may be followed by momentum) or discrete mouse wheel:
    /// debounce settle on `PollScheduler`.
    case settleDebounced
  }

  /// Debounce window for touch-lift (longer than the ~8 ms gap before inertial
  /// momentum `.began`) and discrete mouse wheel scroll ticks.
  static let pointerScrollSettleMs: Int = 180

  /// Pure classifier over `NSEvent.Phase` and wheel delta. Mid-gesture
  /// `.changed` events return `nil` so 125 Hz inertial scrolling costs zero
  /// dispatches, timers, or logs.
  static func scrollGestureRefreshSignal(
    phase: NSEvent.Phase,
    momentumPhase: NSEvent.Phase,
    hasDelta: Bool
  ) -> ScrollGestureRefreshSignal? {
    if momentumPhase == .ended || momentumPhase == .cancelled {
      return .ended
    }
    if phase == .ended || phase == .cancelled {
      return .settleDebounced
    }
    if phase == .began || momentumPhase == .began {
      return .active
    }
    if phase.contains(.changed) || momentumPhase.contains(.changed) {
      return nil
    }
    if phase.isEmpty, momentumPhase.isEmpty, hasDelta {
      return .settleDebounced
    }
    return nil
  }

  /// Pure per-gesture invalidation step: fires `invalidateStart` at most once
  /// per scroll gesture (on the first `.began` or discrete wheel tick), costs
  /// zero work on subsequent 125 Hz `.changed` ticks, and resets on settle/end.
  struct ScrollGestureStep: Equatable {
    let invalidateStart: Bool
    let finishNow: Bool
    let armSettle: Bool
    let cancelSettle: Bool
  }

  static func advanceScrollGesture(
    signal: ScrollGestureRefreshSignal?,
    alreadyInvalidated: inout Bool
  ) -> ScrollGestureStep? {
    guard let signal else { return nil }
    switch signal {
    case .active:
      let shouldInvalidate = !alreadyInvalidated
      alreadyInvalidated = true
      return ScrollGestureStep(
        invalidateStart: shouldInvalidate, finishNow: false, armSettle: false, cancelSettle: true)
    case .ended:
      alreadyInvalidated = false
      return ScrollGestureStep(
        invalidateStart: false, finishNow: true, armSettle: false, cancelSettle: true)
    case .settleDebounced:
      let shouldInvalidate = !alreadyInvalidated
      alreadyInvalidated = true
      return ScrollGestureStep(
        invalidateStart: shouldInvalidate, finishNow: false, armSettle: true, cancelSettle: false)
    }
  }

  private func observePhysicalScrollForRefresh(_ event: NSEvent) {
    let hasDelta = event.scrollingDeltaY != 0 || event.scrollingDeltaX != 0
    let signal = Self.scrollGestureRefreshSignal(
      phase: event.phase, momentumPhase: event.momentumPhase, hasDelta: hasDelta)
    guard
      let step = Self.advanceScrollGesture(
        signal: signal, alreadyInvalidated: &pointerScrollGestureInvalidated)
    else { return }
    if step.cancelSettle, pointerScrollSettleDeadline.isArmed {
      pointerScrollSettleDeadline.cancel()
    }
    if step.invalidateStart {
      coordinator?.overlayDidStartPointerScroll()
    }
    if step.finishNow {
      coordinator?.overlayDidFinishPointerScroll()
      return
    }
    if step.armSettle {
      // Coalesce rapid discrete mouse-wheel spins to avoid re-arming the
      // scheduler more than once per ~50 ms while still firing cleanly after
      // the final tick.
      let now = event.timestamp
      if pointerScrollSettleDeadline.isArmed, now > 0, now - lastDiscreteScrollArmUptime < 0.05 {
        return
      }
      lastDiscreteScrollArmUptime = now
      pointerScrollSettleDeadline.arm(afterMs: Self.pointerScrollSettleMs) { [weak self] in
        guard let self else { return }
        self.pointerScrollGestureInvalidated = false
        self.coordinator?.overlayDidFinishPointerScroll()
      }
    }
  }

  private func deliverPointerIntent(for event: NSEvent) {
    // Drop our own synthesized scroll/click events (keyboard-driven
    // normal-mode scrolling, hint clicks) so they don't bounce back
    // through this monitor as clicks of the user's.
    if event.cgEvent?.getIntegerValueField(.eventSourceUserData)
      == ActionDispatcher.syntheticMouseEventTag
    {
      return
    }
    // A click on any of Flash's OWN windows (the status-bar click band, the
    // About window, …) is Flash UI, not an app interaction — the local
    // monitor sees it because the window is in this process. Never treat it
    // as a "clicked the app" intent: that re-synthesized the click as a
    // host-app click, which activated other windows over the About window
    // (it looked "closed") and ate the button's click. Only the overlay
    // panel itself stays in the dispatch
    // path — its pointer decisions (scroll-dismiss of hints, …) are the
    // reason this monitor exists.
    if let window = event.window, !(window is OverlayPanel) {
      return
    }
    // Track physical scroll-gesture completion across every mode (including
    // INSERT/passive) so the focused app's prepared hints never go stale after
    // trackpad or mouse-wheel scrolling. Mid-gesture `.changed` ticks short-
    // circuit immediately without dispatching or logging.
    if event.type == .scrollWheel {
      observePhysicalScrollForRefresh(event)
      guard transientContentVisible || toast != nil else { return }
    }
    guard pointerMonitorShouldDispatch() else { return }
    let intent: OverlayPointerIntent =
      event.type == .scrollWheel ? .scroll : .click(Self.pointerClick(event))
    DispatchQueue.main.async { [weak self] in
      self?.coordinator?.overlayDidCancelByPointer(intent)
    }
  }

  private func pointerMonitorShouldDispatch() -> Bool {
    // Transient surfaces (hint chips, banner, modal-without-text) all
    // dismiss on pointer input. Normal-mode capture also dismisses,
    // matching the previous "pointerIntent" gate.
    if transientContentVisible || toast != nil { return true }
    return Self.pointerIntentMonitorShouldRun(inputMode: inputMode)
  }

  static func pointerIntentMonitorShouldRun(inputMode: OverlayInputMode) -> Bool {
    switch inputMode {
    case .commandLine:
      // The command line dismisses on any click outside its (mouse-event-
      // ignoring) panel: the click reaches the underlying app via
      // `ignoresMouseEvents = true`, and the global monitor recognises it as
      // an "interact with something else" signal worth closing the prompt for.
      return true
    case .normal:
      // Idle NORMAL runs the monitor so a click into an app is delivered
      // (again, when macOS spent it on activation) and NORMAL recaptures
      // after it, the mode unchanged — whether or not the status bar is
      // enabled, and while capture is briefly suppressed.
      return true
    case .passive, .hints:
      return false
    }
  }

  private static func pointerClick(_ event: NSEvent? = nil) -> OverlayPointerClick {
    let action: JumpAction
    if event?.type == .rightMouseDown {
      action = .rightClick
    } else if event?.type == .otherMouseDown, event?.buttonNumber == 2 {
      // A middle click is forwarded as one, never as a primary click.
      action = .middleClick
    } else if (event?.clickCount ?? 1) >= 3 {
      action = .tripleClick
    } else if (event?.clickCount ?? 1) >= 2 {
      action = .doubleClick
    } else {
      action = .leftClick
    }
    let modifiers = ClickModifiers(
      eventFlags: event?.modifierFlags.intersection(.modifierKeys) ?? [],
      allowed: .all)
    let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
    let flashWasActive =
      NSApp.isActive
      || frontmostPID == getpid()
    return OverlayPointerClick(
      action: action,
      location: NSEvent.mouseLocation,
      modifiers: modifiers,
      flashWasActive: flashWasActive,
      frontmostPIDAtClick: frontmostPID)
  }

  func removePointerMonitors() {
    pointerScrollSettleDeadline.cancel()
    pointerScrollGestureInvalidated = false
    for m in [pointerGlobalMonitor, pointerLocalMonitor] {
      if let m { NSEvent.removeMonitor(m) }
    }
    pointerGlobalMonitor = nil
    pointerLocalMonitor = nil
  }
}

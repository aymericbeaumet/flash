import AppKit
import FlashCore

/// Pointer mode (`mouse pointer`): freestyle keyboard cursor control.
/// The layout's hjkl cluster or the arrow keys move with autorepeat
/// acceleration (shift = 2px fine),
/// `m` / `,` / `.` click left/middle/right in place, `v` toggles a drag,
/// Return or space clicks and returns to NORMAL; Escape (or `q`) exits.
/// `mouse button` presses and releases outside it; both share
/// `ActionDispatcher`'s held button, so a move with a button down drags.
/// Runs as a hint-session variant:
/// `inputMode` stays `.hints` so the capture policy is untouched, and the
/// session's pointer phase routes keys to `PointerModeInterpreter`.
extension AppDelegate {
  /// `input focus` walks run here one after another; see
  /// `focusTextInputInNormalMode`.
  static let focusTextInputQueue = DispatchQueue(
    label: "flash.focus_input", qos: .userInitiated)
}

extension AppDelegate {
  func enterPointerMode() {
    guard prepareHintActivation(.pointer) else { return }
    hintSession.phase = .pointer(.init())
    applyModeOverlay()
    overlay.presentPointerMode(at: NSEvent.mouseLocation)
    FlashLog.trace("[pointer] enter")
  }

  func overlayDidPointer(_ command: PointerModeCommand) {
    cancelPostClickInsertProbe(reason: "key")
    guard var pointer = hintSession.pointer else {
      cancelOverlay()
      return
    }
    if activationLifecycle.isCommitting {
      if case .exit = command { cancelOverlay() }
      return
    }
    let location = NSEvent.mouseLocation
    switch command {
    case .exit:
      FlashLog.trace("[pointer] exit")
      cancelOverlay()
    case .move(let dx, let dy, let fine):
      let now = Date()
      let sinceMs = pointer.lastMoveAt.map { Int(now.timeIntervalSince($0) * 1000) }
      let streak = PointerModeInterpreter.nextStreak(
        previous: pointer.moveStreak, sinceLastMoveMs: sinceMs)
      pointer.moveStreak = streak
      pointer.lastMoveAt = now
      hintSession.phase = .pointer(pointer)
      let step = PointerModeInterpreter.step(
        streak: streak, fine: fine, base: config.hints.pointerStep,
        acceleration: config.hints.pointerAcceleration, maximum: config.hints.pointerMaxStep)
      let target = Self.clampToScreens(
        CGPoint(x: location.x + CGFloat(dx) * step, y: location.y + CGFloat(dy) * step))
      _ = ActionDispatcher.moveCursor(to: ScreenPoint<NSSpace>(target))
      overlay.movePointerMarker(to: target)
    case .clickLeft:
      pointerModeClickInPlace(.leftClick, at: location)
    case .clickMiddle:
      pointerModeClickInPlace(.middleClick, at: location)
    case .clickRight:
      // A context menu takes its own modal session; leave pointer mode and
      // suspend like every other right-click commit.
      guard ActionDispatcher.heldButton == nil else { return }
      clearHintSessionState()
      overlay.hide()
      let committedClick = LastCommittedClick(
        point: location, action: .rightClick, modifiers: [], pid: nil)
      performHintCommit(recording: committedClick) { finished in
        ActionDispatcher.synthesizeClick(
          at: ScreenPoint<NSSpace>(location), action: .rightClick, modifiers: [],
          completion: finished)
      } completion: { owner in
        owner.suspendNormalCaptureForNativeSurface(reason: "pointer_mode_right_click")
      }
    case .toggleDrag:
      // The same hold as `mouse button --state=toggle`: a button another
      // press left down is released first.
      ActionDispatcher.setMouseButton(
        .toggle, .primary, for: .hold, at: ScreenPoint<NSSpace>(location))
      overlay.movePointerMarker(to: location)
      FlashLog.trace("[pointer] drag held=\(ActionDispatcher.heldButton != nil)")
    case .commitClick:
      commitPointerModeClick(at: location)
    }
  }

  /// `m` / `,`: click without leaving pointer mode, so several targets can be
  /// hit in one session (mirrors `--multi`). Ignored while a button is held
  /// — a click mid-drag would corrupt the gesture.
  private func pointerModeClickInPlace(_ action: JumpAction, at location: CGPoint) {
    guard ActionDispatcher.heldButton == nil else { return }
    let committedClick = LastCommittedClick(
      point: location, action: action, modifiers: [], pid: nil)
    performHintCommit(recording: committedClick) { finished in
      ActionDispatcher.synthesizeClick(
        at: ScreenPoint<NSSpace>(location), action: action, modifiers: [],
        completion: finished)
    } completion: { owner in
      owner.applyModeOverlay()
    }
  }

  /// Return / space: finish the session. With a button held this releases
  /// it (completing the drag); otherwise it left-clicks and enters INSERT when
  /// landing on a text input or terminal, or restores NORMAL capture otherwise.
  private func commitPointerModeClick(at location: CGPoint) {
    if ActionDispatcher.releaseHeldButton(at: ScreenPoint<NSSpace>(location)) {
      cancelOverlay()
      return
    }
    let (surface, clickedContext) = resolvePointerTarget(at: location)
    let pid =
      clickedContext?.processID
      ?? currentNonFlashRunningApplication()?.processIdentifier
      ?? normalModeTargetPID
    let targetBundleID = clickedContext?.bundleIdentifier
    let isExternalAppSurface = isDirectInsertSurface(
      at: location, surface: surface, includeYieldingStatusBar: false)
    let wasNormalMode = flashMode == .normal
    let wasPlainNormal = modeStore.mode == .normal
    let commitAction: SmartInsertPolicy.HintCommitAction =
      wasPlainNormal
      ? SmartInsertPolicy.hintCommitAction(
        origin: .pointer, targetBundleID: targetBundleID, action: .leftClick, modifiers: [],
        isExternalAppSurface: isExternalAppSurface,
        flashBundleIdentifier: Bundle.main.bundleIdentifier)
      : .stayNormal
    let beforeBox: PreClickProbeBox?
    if case .probeFocusChange = commitAction {
      beforeBox = captureBeforeFocusForProbe(pid: pid)
    } else {
      beforeBox = nil
    }
    let committedClick = LastCommittedClick(
      point: location, action: .leftClick, modifiers: [], pid: pid)
    clearHintSessionState()
    overlay.hide()
    performHintCommit(recording: committedClick) { finished in
      ActionDispatcher.synthesizeClick(
        at: ScreenPoint<NSSpace>(location), action: .leftClick, modifiers: [],
        completion: finished)
    } completion: { owner in
      guard wasNormalMode, owner.flashMode == .normal else { return }
      if owner.pointOpensNativeMenuBar(location) {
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
        owner.awaitTextFocus(in: pid, reason: .click)
        owner.schedulePostFocusChangeInsertProbe(
          pid: pid,
          entry: entry,
          beforeBox: beforeBox,
          hitPoint: hitTestPoint ? location : nil,
          delaysMs: [0] + Self.postClickInsertProbeDelaysMs)
      case .stayNormal:
        owner.scheduleNormalModeRecapture()
      }
    }
  }

  static func clampToScreens(_ point: CGPoint) -> CGPoint {
    let frame = OverlayPanel.unionScreenFrame()
    return CGPoint(
      x: min(max(point.x, frame.minX), frame.maxX - 1),
      y: min(max(point.y, frame.minY), frame.maxY - 1))
  }

  /// `input focus` (`gi`): focus the count-th editable text input of the
  /// focused window via the AX focused attribute (falling back to a primary
  /// click on its visible interior point in Chromium/Electron when AX focus
  /// does not move) and enter INSERT on success. The bounded AX walk runs off
  /// the main thread.
  func focusTextInputInNormalMode(index: Int) {
    guard let context = normalModeContext() ?? currentNonFlashContext() else {
      applyModeOverlay()
      return
    }
    let pid = context.processID
    let normalized = max(1, index)
    let generation = activationGen
    // Requests run one at a time, in order, and a request made since wins
    // outright: two quick presses no longer race on the AX focus write, and
    // the superseded one never writes at all.
    focusTextInputRequest &+= 1
    let request = focusTextInputRequest
    Self.focusTextInputQueue.async { [weak self] in
      let current = DispatchQueue.main.sync { self?.focusTextInputRequest == request }
      guard current else { return }
      let result = NormalModeDispatcher.focusTextInputResult(pid: pid, index: normalized)
      DispatchQueue.main.async {
        guard let self, self.activationLifecycle.isCurrent(generation),
          self.focusTextInputRequest == request
        else { return }
        switch result {
        case .focused:
          FlashLog.trace("[input] focused index=\(normalized) pid=\(pid)")
          if self.modeStore.mode == .normal {
            self.enterInsertMode(.typingCommand)
          } else {
            self.applyModeOverlay()
          }
        case .needsClick(let point):
          FlashLog.trace("[input] focus_click_fallback index=\(normalized) pid=\(pid)")
          self.performHintCommit(feedbackAt: point) { finished in
            ActionDispatcher.synthesizeClick(
              at: ScreenPoint<NSSpace>(point), action: .leftClick, modifiers: [],
              completion: finished)
          } completion: { owner in
            if owner.modeStore.mode == .normal {
              owner.enterInsertMode(.typingCommand)
            } else {
              owner.applyModeOverlay()
            }
          }
        case .notFound:
          FlashLog.debug("[input] no_text_input pid=\(pid)")
          self.applyModeOverlay()
        }
      }
    }
  }
}

extension AppDelegate {
  /// HOLD needs NORMAL's keyboard capture to release or cancel it.
  func toggleHoldMode(_ button: MouseButtonKind) {
    guard modeStore.mode.canToggleHoldMode else { return }
    performMouseButton(.init(state: .toggle, button: button, hold: .hold))
  }

  /// `mouse button`: press, release or toggle a button where the pointer is.
  /// `ActionDispatcher` owns the hold; pointer moves drag until the button
  /// is released here, by Escape in a Flash overlay, `mode leave` or quit.
  func performMouseButton(_ request: MouseButtonRequest) {
    let effects = ActionDispatcher.setMouseButton(
      request.state, request.button, for: request.hold,
      at: ScreenPoint<NSSpace>(NSEvent.mouseLocation))
    FlashLog.debug(
      "[button] state=\(request.state.rawValue) button=\(request.button.rawValue) "
        + "mode=\(request.hold.rawValue) "
        + "effects=\(effects.count) held=\(ActionDispatcher.heldButton?.rawValue ?? "none")")
  }

  /// Escape in a Flash overlay, `mode leave` and quit let go of a held
  /// button.
  func releaseHeldMouseButton(reason: String) {
    guard ActionDispatcher.releaseHeldButton(at: ScreenPoint<NSSpace>(NSEvent.mouseLocation))
    else { return }
    FlashLog.debug("[button] released reason=\(reason)")
  }
}

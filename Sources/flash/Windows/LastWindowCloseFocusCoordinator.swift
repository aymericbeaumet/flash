import AppKit
import ApplicationServices
import FlashCore

extension AppDelegate {
  func handleLastWindowCloseNotification(pid: pid_t, notification: String) {
    if notification == kAXWindowCreatedNotification as String {
      lastWindowCloseFocus.windowCreated(pid: pid)
      return
    }
    guard
      notification == kAXUIElementDestroyedNotification as String
        || notification == kAXWindowMiniaturizedNotification as String
    else { return }
    let generation = lastWindowCloseFocus.windowLeftScreen(pid: pid)
    let delays = Self.activeWindowBorderEventSettleDelaysMs
    for (index, delayMs) in delays.enumerated() {
      let isFinal = index == delays.count - 1
      let settle = MainQueueCompletion<Void> { [weak self] _ in
        self?.runLastWindowCloseSettleCheck(
          pid: pid, generation: generation, isFinal: isFinal,
          reason: "\(notification)_settled_\(delayMs)ms")
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
        settle.deliver { () }
      }
    }
  }

  func reconcileLastWindowCloseOnNormalEntry() {
    let frontmostPID = currentNonFlashRunningApplication()?.processIdentifier
    switch lastWindowCloseFocus.enteredNormal(frontmostPID: frontmostPID) {
    case .none:
      return
    case .focusTopmostVisibleWindow(let excludingPID):
      guard activeWindowBorder.suspensions.isEmpty, !hintSession.isActive else { return }
      guard let entries = onScreenWindowEntries() else { return }
      // Confirm the app did not gain a window silently while outside NORMAL.
      guard !LastWindowCloseFocus.hasVisibleWindow(for: excludingPID, in: entries) else { return }
      activateTopmostVisibleWindow(
        excludingPID: excludingPID, entries: entries, reason: "enter_normal")
    }
  }

  private func runLastWindowCloseSettleCheck(
    pid: pid_t, generation: UInt64, isFinal: Bool, reason: String
  ) {
    guard case .settling(pid: pid, generation: generation) = lastWindowCloseFocus.phase else {
      return
    }
    guard activeWindowBorder.suspensions.isEmpty else {
      lastWindowCloseFocus.cancel()
      return
    }
    guard !hintSession.isActive else {
      if isFinal { lastWindowCloseFocus.cancel() }
      return
    }
    guard currentNonFlashRunningApplication()?.processIdentifier == pid else {
      lastWindowCloseFocus.cancel()
      return
    }
    guard let entries = onScreenWindowEntries() else {
      if isFinal { lastWindowCloseFocus.cancel() }
      return
    }
    let hasWindow = LastWindowCloseFocus.hasVisibleWindow(for: pid, in: entries)
    switch lastWindowCloseFocus.settledWindowCheck(
      pid: pid, generation: generation, hasWindow: hasWindow,
      inNormalMode: modeStore.mode == .normal, isFinal: isFinal)
    {
    case .none:
      break
    case .focusTopmostVisibleWindow(let excludingPID):
      activateTopmostVisibleWindow(excludingPID: excludingPID, entries: entries, reason: reason)
    }
  }

  private func onScreenWindowEntries() -> [WindowSnapshot.Entry]? {
    WindowSnapshot.readEntries(
      [.optionOnScreenOnly, .excludeDesktopElements], primaryH: ScreenSpace.primaryHeight)
  }

  private func activateTopmostVisibleWindow(
    excludingPID: pid_t, entries: [WindowSnapshot.Entry], reason: String
  ) {
    let flashBundleID = Bundle.main.bundleIdentifier
    guard
      let targetPID = LastWindowCloseFocus.topmostVisibleTargetPID(
        in: entries,
        excludingPID: excludingPID,
        selfPID: getpid(),
        isRegularApp: { pid in
          guard let app = NSRunningApplication(processIdentifier: pid),
            !app.isTerminated,
            app.activationPolicy == .regular,
            app.bundleIdentifier != flashBundleID,
            !Self.activeWindowBorderSecureUISuspendsSession(bundleIdentifier: app.bundleIdentifier)
          else { return false }
          return true
        }),
      let target = NSRunningApplication(processIdentifier: targetPID)
    else {
      FlashLog.debug("[focus] last_window_closed_no_target from=\(excludingPID) reason=\(reason)")
      return
    }
    let activated = MainActor.assumeIsolated {
      NSApp.isActive
        ? RunningApplicationActivation.handOff(to: target, yielding: true)
        : RunningApplicationActivation.activate(
          target, options: [], restoringMinimizedWindows: false)
    }
    guard activated else {
      FlashLog.warn(
        "[focus] last_window_closed_activation_failed from=\(excludingPID) "
          + "to=\(targetPID) reason=\(reason)")
      return
    }
    preparePendingApplicationActivation(target, reason: "last_window_closed")
    updateActiveWindowBorder(
      reason: "last_window_closed", activated: target, read: .onlyWithoutCache)
    scheduleActiveWindowBorderReconciliation(
      delaysMs: Self.activeWindowBorderRecoveryDelaysMs, reason: "last_window_closed",
      endsWhenSettled: true)
    FlashLog.debug(
      "[focus] last_window_closed from=\(excludingPID) to=\(targetPID) "
        + "bundle=\(target.bundleIdentifier ?? "") reason=\(reason)")
  }
}

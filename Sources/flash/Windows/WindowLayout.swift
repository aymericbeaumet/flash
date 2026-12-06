import AppKit
import FlashCore

extension AppDelegate {
  /// The semantic window restore runs off-main. Repaint only after each
  /// recovery pass has applied its AX frame so the border cannot sample the
  /// pre-handoff geometry and remain on the disconnected display.
  func windowLayoutRecovered() {
    updateActiveWindowBorder(reason: "screen_layout_recovered")
  }

  /// Window restores wait out a locked or sleeping session, and run for the
  /// windows that missed theirs once it is interactive again.
  func windowLayoutSessionChanged(suspended: Bool) {
    windowLayoutManager.setSessionSuspended(
      suspended,
      statusBarReservesSpace: statusBarVisible,
      statusBarMonitor: config.statusBar.monitor,
      beforeRecoveryPass: { [weak self] in
        guard let overlay = self?.overlay else { return }
        MainActor.assumeIsolated { overlay.settleNativeMenuBarHeights() }
      },
      afterRecoveryPass: { [weak self] _ in self?.windowLayoutRecovered() })
  }
}

extension AppDelegate {
  /// `window focus`, `window next` and `window previous`: the nearest window
  /// in a direction from the prepared catalog, the next one in the stacking
  /// order, or the focused app's next window. The z-order comes from
  /// `WindowSnapshot.windowList`, read here on the main thread, never on the
  /// layout manager's queue.
  func focusWindow(_ request: WindowFocusRequest, targetPID: pid_t) {
    switch request {
    case .direction(let direction):
      focusDirectionalUnified(direction, targetPID: targetPID)
    case .cycle(let cycle):
      windowLayoutManager.focusWindow(cycle: cycle, targetPID: targetPID, zOrder: windowZOrder())
    case .app(let cycle):
      windowLayoutManager.focusAppWindow(cycle, targetPID: targetPID, zOrder: windowZOrder())
    }
  }

  /// Unified directional focus (`ctrl+w h/j/k/l`):
  /// 1. Tmux pane in `direction` when focused app is a terminal emulator.
  /// 2. Sibling ARIA landmark / `AXSplitGroup` pane inside focused window.
  /// 3. Adjacent tiled window when `[tiling]` is enabled (inside `WindowLayoutManager`).
  /// 4. Nearest OS window in `direction`, crossing monitor boundaries seamlessly.
  private func focusDirectionalUnified(_ direction: WindowFocusDirection, targetPID: pid_t) {
    let layoutManager = windowLayoutManager
    let fallbackToWindows: @Sendable () -> Void = {
      layoutManager.focusWindow(direction, targetPID: targetPID)
    }

    let app = NSRunningApplication(processIdentifier: targetPID)
    let bundleID = app?.bundleIdentifier ?? ""

    // Tier 1: Tmux pane inside declared terminal emulators.
    if let app, !app.isTerminated, TerminalEmulators.contains(bundleID), let registry,
      let context = monitor.makeContext(for: app)
    {
      let command = URLCommand.paneFocus(direction: direction).requiredSourceCommand
      registry.perform(command, in: context) { result in
        DispatchQueue.main.async {
          if result.disposition == .performed {
            FlashLog.debug("[window] unified_focus tier=tmux direction=\(direction.rawValue)")
            return
          }
          // At tmux edge or no tmux session: fall straight through to Tier 3/4.
          fallbackToWindows()
        }
      }
      return
    }

    // Tier 2: Electron/Web ARIA landmarks and native AXSplitGroup panes.
    let pointer = NSEvent.mouseLocation
    let primaryH = ScreenSpace.primaryHeight
    FocusRegionTracker.axQueue.async { [weak self] in
      let splitPoint = NormalModeDispatcher.directionalSplitPanePoint(
        direction: direction, pid: targetPID, pointer: pointer, primaryHeight: primaryH)
      DispatchQueue.main.async {
        guard let self else { return }
        if let splitPoint {
          self.chromeParkedPointer = nil
          _ = ActionDispatcher.moveCursor(to: ScreenPoint<NSSpace>(splitPoint))
          self.focusRegionTracker.focusMayHaveChanged(pid: targetPID)
          FlashLog.debug("[window] unified_focus tier=split_pane direction=\(direction.rawValue)")
          return
        }
        // Tier 3 (tiling) → Tier 4 (nearest window across monitors).
        fallbackToWindows()
      }
    }
  }

  /// `mouse screens --focus`: the frontmost window on `display` takes
  /// keyboard focus, chosen from the prepared catalog in stacking order like
  /// `window focus --direction=next`. A display without windows keeps focus
  /// where it is.
  func focusFrontmostWindow(on display: WindowScreenLayout, layouts: [WindowScreenLayout]) {
    windowLayoutManager.focusFrontmostWindow(
      onScreen: display.identity, screens: layouts, zOrder: windowZOrder())
  }

  private func windowZOrder() -> [WindowFocusZEntry] {
    let primaryH = ScreenSpace.primaryHeight
    let entries =
      WindowSnapshot.readEntries(
        [.optionOnScreenOnly, .excludeDesktopElements], primaryH: primaryH)
      ?? []
    return
      entries
      .filter { $0.layer == 0 && $0.pid != getpid() }
      .map { WindowFocusZEntry(pid: $0.pid, frame: $0.nsBounds) }
  }
}

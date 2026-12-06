import AppKit
import FlashCore

/// The panel's switcher route reaches the coordinator through this, as the
/// surface switch does (`OverlaySurfaceSwitching`).
protocol OverlayWindowSwitching: AnyObject {
  /// One key while the switcher is up.
  func overlayDidSwitchWindow(_ command: WindowSwitcherKeyCommand)
}

/// `window switch`: every window of every app, most recently focused first,
/// in a list on the hint overlay. Each row has a hint label, so one key
/// picks a window; Tab, Shift-Tab and the arrows move the selection and
/// Return chooses it. The list stays up until a label, Return or Escape:
/// nothing holds a modifier for it, so no chord opens it by default.
///
/// The list is a hint-session phase, like a confirmation: the tap swallows
/// and routes every key to it in every mode, and the focused app stays
/// active until a window is chosen. Opening it reads directly from
/// `WindowLayoutManager`'s prepared in-memory AX window catalog; choosing
/// raises the window on the window layout AX queue and activates its app.
extension AppDelegate: OverlayWindowSwitching {
  func performWindowSwitch(_ request: WindowSwitchRequest = .init()) {
    if hintSession.windowSwitcher != nil {
      // `window switch` again while the list is up, from the CLI or a chord
      // Carbon delivered (no live tap): the next window.
      applyWindowSwitcher(.move(1))
      return
    }
    presentWindowSwitcher(request)
  }

  /// `window last` (tmux's `last-window`, vim's `ctrl-w p`): the window the
  /// switcher would open on, focused at once. Nothing to go back to stays
  /// silent.
  func performWindowLast() {
    let windows = windowLayoutManager.switcherRows
    let current = windowLayoutManager.currentWindowKey
    let selection = WindowSwitcherPlanner.initialSelection(rows: windows, current: current)
    guard windows.indices.contains(selection), windows[selection].id != current else {
      FlashLog.debug("[switcher] last: no previous window")
      return
    }
    focusWindowSwitcherChoice(windows[selection].id)
  }

  func presentWindowSwitcher(_ request: WindowSwitchRequest = .init()) {
    let focusedFrame =
      overlay.activeWindowBorderFrame
      ?? lastFocusedApplicationPID.flatMap { activeWindowBorder.frames[$0] }
    let anchor = focusedFrame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
    let layouts = WindowMover.screenLayouts(
      statusBarReservesSpace: statusBarVisible, statusBarMonitor: config.statusBar.monitor)
    let activeScreenFrame =
      layouts.first(where: { $0.frame.contains(anchor) })?.frame
      ?? focusedFrame.flatMap { frame in
        WindowMover.screenContaining(frame: frame, screens: layouts)?.frame
      }
    let framesByKey: [WindowLayoutManager.WindowKey: CGRect] =
      request.screen == .current
      ? Dictionary(
        uniqueKeysWithValues: windowLayoutManager.preparedWindows.map { ($0.key, $0.frame) })
      : [:]
    let currentPID: pid_t? =
      request.app == .current
      ? ((monitor != nil ? currentNonFlashProcessID() : nil)
        ?? windowLayoutManager.currentWindowKey?.pid)
      : nil
    let windows = WindowSwitcherPlanner.filterAndSort(
      rows: windowLayoutManager.switcherRows,
      request: request,
      currentPID: currentPID,
      screenFrame: activeScreenFrame,
      frameOf: { framesByKey[$0] },
      appNameOf: { windowLayoutManager.appName(for: $0) ?? "" })
    // Nothing to switch to stays silent, as empty hint discovery does.
    guard !windows.isEmpty else {
      FlashLog.debug("[switcher] no_windows")
      return
    }
    guard prepareHintActivation(.windowSwitcher) else { return }
    windowSwitcherFocusGeneration &+= 1
    let selection = WindowSwitcherPlanner.initialSelection(
      rows: windows, current: windowLayoutManager.currentWindowKey)
    var state = WindowSwitcherState(
      rows: windowSwitcherRows(windows, selection: selection), selection: selection)
    state.anchor = anchor
    hintSession.phase = .switching(state)
    let heldFlags = CGEventSource.flagsState(.hidSystemState)
    keyboardCaptureTap?.setSwitcherHoldModifiers(heldFlags)
    applyModeOverlay()
    drawWindowSwitcher(state)
    FlashLog.debug("[switcher] open rows=\(windows.count)")
  }

  /// Fired by `KeyboardCaptureTap` when the modifier held to open `window switch`
  /// is released: commit the highlighted window immediately.
  func handleWindowSwitcherModifierReleased() {
    guard hintSession.windowSwitcher != nil else { return }
    applyWindowSwitcher(.choose)
  }

  /// Labels from the hint alphabet, one key each while the alphabet covers
  /// every window, the easiest on the row the selection starts on.
  private func windowSwitcherRows(
    _ windows: [WindowSwitcherWindow<WindowLayoutManager.WindowKey>], selection: Int
  ) -> [WindowSwitcherRow<WindowLayoutManager.WindowKey>] {
    let labels = HintAssigner.generateLabels(
      count: windows.count, alphabet: HintAlphabet(config.resolvedAlphabet), minLength: 1)
    var labelByRow = [String](repeating: "", count: windows.count)
    for (label, row) in zip(
      labels, WindowSwitcherPlanner.labelOrder(count: windows.count, first: selection))
    {
      labelByRow[row] = label.lowercased()
    }
    let hidden = Set(
      NSWorkspace.shared.runningApplications.lazy.filter(\.isHidden).map(\.processIdentifier))
    return windows.enumerated().map { index, window in
      WindowSwitcherRow(
        window: window, label: labelByRow[index],
        app: windowLayoutManager.appName(for: window.pid) ?? "",
        appHidden: hidden.contains(window.pid))
    }
  }

  func overlayDidSwitchWindow(_ command: WindowSwitcherKeyCommand) {
    guard hintSession.windowSwitcher != nil else {
      cancelOverlay()
      return
    }
    applyWindowSwitcher(command)
  }

  private func applyWindowSwitcher(_ command: WindowSwitcherKeyCommand) {
    guard var state = hintSession.windowSwitcher else { return }
    switch state.apply(command) {
    case .redraw:
      hintSession.phase = .switching(state)
      drawWindowSwitcher(state)
    case .choose(let row):
      FlashLog.debug(
        "[switcher] choose pid=\(row.window.pid) badge=\(row.badge?.rawValue ?? "-")")
      noteHintCommitted()
      cancelOverlay()
      focusWindowSwitcherChoice(row.window.id)
    case .act(let action, let row):
      performWindowSwitcherRowAction(action, row: row, state: state)
    case .cancel:
      cancelOverlay()
    case .ignore:
      break
    }
  }

  private func performWindowSwitcherRowAction(
    _ action: WindowSwitcherRowAction,
    row: WindowSwitcherRow<WindowLayoutManager.WindowKey>,
    state: WindowSwitcherState<WindowLayoutManager.WindowKey>
  ) {
    let key = row.window.id
    var nextWindows = state.rows.map(\.window)
    switch action {
    case .close:
      windowLayoutManager.performSwitcherWindowAction(.close, pid: key.pid, window: key.window)
      nextWindows.removeAll { $0.id == key }
    case .minimize:
      let targetMinimized = !row.window.minimized
      windowLayoutManager.performSwitcherWindowAction(
        .minimize(targetMinimized), pid: key.pid, window: key.window)
      if let idx = nextWindows.firstIndex(where: { $0.id == key }) {
        nextWindows[idx].minimized = targetMinimized
      }
    case .hide:
      if let app = NSRunningApplication(processIdentifier: key.pid), !app.isTerminated {
        if app.isHidden { _ = app.unhide() } else { _ = app.hide() }
      }
    case .quit:
      if let app = NSRunningApplication(processIdentifier: key.pid), !app.isTerminated {
        _ = app.terminate()
      }
      nextWindows.removeAll { $0.pid == key.pid }
    }
    guard !nextWindows.isEmpty else {
      cancelOverlay()
      return
    }
    let nextSelection = min(state.selection, nextWindows.count - 1)
    var updated = WindowSwitcherState(
      rows: windowSwitcherRows(nextWindows, selection: nextSelection), selection: nextSelection)
    updated.anchor = state.anchor
    hintSession.phase = .switching(updated)
    drawWindowSwitcher(updated)
    FlashLog.debug("[switcher] row_action action=\(action) pid=\(key.pid)")
  }

  /// The first draw of a session logs `[latency] hints_visible
  /// surface=window_switcher` once Core Animation committed it.
  private func drawWindowSwitcher(_ state: WindowSwitcherState<WindowLayoutManager.WindowKey>) {
    let display = WindowSwitcherDisplay(
      rows: state.rows.map { row in
        WindowSwitcherDisplay.Row(
          label: row.label.uppercased(), app: row.app, title: row.window.title,
          badge: row.badge?.rawValue, icon: windowLayoutManager.appIcon(for: row.window.pid))
      },
      selection: state.selection, typed: state.typed.uppercased(), anchor: state.anchor)
    announceHintSession(surface: "window_switcher", targets: state.rows.count)
    guard let probe = hintSession.latencyProbe else {
      overlay.displayWindowSwitcher(display)
      return
    }
    hintSession.latencyProbe = nil
    let rows = state.rows.count
    CATransaction.begin()
    CATransaction.setCompletionBlock {
      let visibleAt = ProcessInfo.processInfo.systemUptime
      let line = probe.line(
        visibleAt: visibleAt, prepared: .none, outcome: .none, targets: rows, appClass: .other,
        bundleIdentifier: nil, surface: "window_switcher", missReason: nil)
      Trace.run(in: probe.trace) { FlashLog.info(line) }
      probe.recordTelemetry(
        endedAt: visibleAt, surface: "window_switcher",
        outcome: HintLatencyProbe.Outcome.none.rawValue,
        appClass: HintLatencyProbe.AppClass.other.rawValue, targets: rows)
    }
    overlay.displayWindowSwitcher(display)
    CATransaction.commit()
  }

  /// Bring the chosen window forward: unhide its app, then, on the window
  /// layout AX queue, check the element still is that app's window,
  /// unminimize and raise it, and activate the app. A window that closed
  /// since the list was read focuses nothing (and notifies `completion(false)`).
  /// A switcher opened meanwhile owns what comes forward next, so this one no
  /// longer activates.
  func focusWindowSwitcherChoice(
    _ key: WindowLayoutManager.WindowKey,
    reason: String = "window_switcher",
    completion: ((Bool) -> Void)? = nil
  ) {
    guard let app = NSRunningApplication(processIdentifier: key.pid), !app.isTerminated else {
      FlashLog.warn("[switcher] app_gone pid=\(key.pid); nothing focused")
      completion?(false)
      return
    }
    windowSwitcherFocusGeneration &+= 1
    let generation = windowSwitcherFocusGeneration
    if app.isHidden { app.unhide() }
    windowLayoutManager.focusSwitcherWindow(pid: key.pid, window: key.window) {
      [weak self] raised in
      guard let self else {
        completion?(false)
        return
      }
      guard raised else {
        FlashLog.warn("[switcher] window_gone pid=\(key.pid); nothing focused")
        self.windowLayoutManager.windowsMayHaveChanged(pid: key.pid)
        completion?(false)
        return
      }
      guard generation == self.windowSwitcherFocusGeneration else {
        completion?(false)
        return
      }
      // Only the raised window comes forward, not all of the app's: a
      // window switcher moves one window, where `app next` moves the app.
      RunningApplicationActivation.activate(app, options: [], restoringMinimizedWindows: false)
      self.preparePendingApplicationActivation(app, reason: reason)
      self.scheduleNormalModeRecapture()
      completion?(true)
    }
  }

  /// `@windows`: `WindowLayoutManager`'s prepared window catalog as flashlight
  /// rows, with the same badges, read from memory on main.
  func windowListRows()
    -> (rows: [WindowListSource.Row], current: WindowLayoutManager.WindowKey?)
  {
    let hidden = Set(
      NSWorkspace.shared.runningApplications.lazy.filter(\.isHidden).map(\.processIdentifier))
    let rows = windowLayoutManager.switcherRows.map { window in
      let row = WindowSwitcherRow(
        window: window, label: "", app: windowLayoutManager.appName(for: window.pid) ?? "",
        appHidden: hidden.contains(window.pid))
      return WindowListSource.Row(
        key: window.id, title: window.title, app: row.app, badge: row.badge?.rawValue)
    }
    return (rows, windowLayoutManager.currentWindowKey)
  }

  // MARK: Unified catalog refresh

  /// Refresh `WindowLayoutManager`'s single prepared AX window store across all
  /// regular running apps: at launch, when the active Space changes, and after
  /// display topology settles. The apps stacked on the active Space, front
  /// first, order windows nobody focused yet; the window list is read here on
  /// main, never on the build queue.
  func refreshWindowCatalog() {
    let flash = ProcessInfo.processInfo.processIdentifier
    let stacked =
      (WindowSnapshot.readEntries(
        [.optionOnScreenOnly, .excludeDesktopElements], primaryH: ScreenSpace.primaryHeight) ?? [])
      .compactMap { entry -> pid_t? in
        guard entry.layer == 0, entry.pid != flash else { return nil }
        return entry.pid
      }
    windowLayoutManager.refreshNavigationCatalog(
      statusBarReservesSpace: statusBarVisible,
      statusBarMonitor: config.statusBar.monitor,
      stackedPIDs: stacked)
  }
}

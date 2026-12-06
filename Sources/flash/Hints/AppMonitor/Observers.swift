import AppKit
import ApplicationServices
import FlashCore

/// Workspace + AX observer install/teardown, and the AX event handlers
/// that bump dirty tokens and re-schedule prepared-model refreshes.
extension AppMonitor {
  func installWorkspaceObservers() {
    let nc = NSWorkspace.shared.notificationCenter
    let activate = nc.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil, queue: .main
    ) { [weak self] note in
      guard let self else { return }
      guard
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      else { return }
      // Skip Flash itself — its overlay panel becoming key fires a
      // workspace activation we don't want to chase.
      if app.bundleIdentifier == Bundle.main.bundleIdentifier { return }
      self.onFocusedAppChanged(to: app)
    }
    let terminate = nc.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil, queue: .main
    ) { [weak self] note in
      guard let self else { return }
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
        self.onAppTerminated(pid: app.processIdentifier)
      }
    }
    let launch = nc.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification,
      object: nil, queue: .main
    ) { [weak self] note in
      guard let self else { return }
      self.coveringOwnerCache.removeAll()
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
        self.wakeChromiumAccessibilityInBackground(for: app)
        self.applicationDidLaunch?(app)
      }
    }
    let activeSpace = nc.addObserver(
      forName: NSWorkspace.activeSpaceDidChangeNotification,
      object: nil, queue: .main
    ) { [weak self] _ in
      // Window managers re-tile on a Space switch: switch Gecko's
      // accessibility mode off before they move anything.
      GeckoAccessibility.spaceChanged()
      self?.onFocusedEnvironmentChanged(reason: .space)
    }
    workspaceObservers = [activate, terminate, launch, activeSpace]

    let screen = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil, queue: .main
    ) { [weak self] _ in
      self?.onFocusedEnvironmentChanged(reason: .screen)
    }
    localObservers = [screen]
  }

  func onFocusedAppChanged(to app: NSRunningApplication) {
    dispatchPrecondition(condition: .onQueue(.main))
    let pid = app.processIdentifier
    guard pid > 0 else { return }
    recordActivatedApp(pid: pid)
    // Gecko keeps the tree Flash woke while focused and for a 30 s linger
    // across brief app switches.
    GeckoAccessibility.focusChanged(to: pid)
    // Retain up to 4 recent apps' prepared models across focus switches,
    // marking previously-focused apps as unfocused (capped to 2 s age) while
    // refreshing in the background.
    preparedModels.noteFocusChanged(to: pid)
    if preparedModels.current(pid: pid) != nil {
      preparedModels.touch(pid: pid)
    } else {
      preparedModels.noteAbsenceIfMissing(pid: pid, because: .focus)
    }
    if let pending = maintenanceWakePID, pending != pid {
      cancelMaintenance(pid: pending)
    }
    cancelInFlightBackgroundWalks(exceptPID: pid)
    axEventStormingPIDs.remove(pid)
    axEventStormCounts.removeValue(forKey: pid)
    axEventStormLastEventAt.removeValue(forKey: pid)
    cancelAXEventStormSettle(for: pid)
    if observers[pid] == nil {
      installObserver(for: pid)
    } else {
      refreshFocusedWindowObservation(for: pid)
    }
    // Chromium and Flutter build their tree asynchronously after the wake.
    // Once woken and confirmed healthy, the flag is process-sticky so we skip
    // redundant wake IPCs on focus return.
    if !wokenAsyncTreePIDs.contains(pid) {
      maybeWakeChromiumAccessibility(for: app)
    }
    modelScheduler.cancelReadiness(exceptPID: pid)
    readinessRewalkBudget.removeValue(forKey: pid)
    scheduleFocusModelRefresh(for: pid, bundleIdentifier: app.bundleIdentifier)
    focusedElementMayHaveChanged?(pid)
  }

  func onAppTerminated(pid: pid_t) {
    GeckoAccessibility.appTerminated(pid: pid)
    teardownObserver(for: pid)
    coveringOwnerCache.removeValue(forKey: pid)
    cancelInFlightBackgroundWalk(for: pid)
    preparedModels.remove(pid: pid)
    structuralDirtyTokens.removeValue(forKey: pid)
    churnDirtyTokens.removeValue(forKey: pid)
    wokenAsyncTreePIDs.remove(pid)
    axEventStormingPIDs.remove(pid)
    axEventStormCounts.removeValue(forKey: pid)
    axEventStormLastEventAt.removeValue(forKey: pid)
    cancelAXEventStormSettle(for: pid)
    healthyTargetCounts.removeValue(forKey: pid)
    modelIntervalsMs.removeValue(forKey: pid)
    modelStabilityIntervalsMs.removeValue(forKey: pid)
    modelCostIntervalsMs.removeValue(forKey: pid)
    modelWalkCostsMs.removeValue(forKey: pid)
    backgroundWalkGate.forget(pid: pid)
    cancelRefreshWork(for: pid)
  }

  func onAXEvent(
    pid: pid_t,
    bundleIdentifier: String? = nil,
    notification: String,
    observedElementIsFocusedWindow: Bool,
    observedWindow: AXUIElement?,
    menu: AXUIElement? = nil
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    let eventStorming = noteAXEventForStormDetection(pid: pid, notification: notification)
    if Self.notificationIsChurn(notification) {
      // Value/title churn never bumps structuralDirtyTokens and never evicts a
      // warm prepared model: keep serving stale-while-revalidate and schedule a
      // quiet refresh.
      churnDirtyTokens[pid, default: 0] &+= 1
      preparedModels.noteAbsenceIfMissing(pid: pid, because: .invalidated, cause: notification)
      if !eventStorming {
        scheduleModelRefresh(for: pid, reason: .axChurn(notification))
      }
    } else {
      structuralDirtyTokens[pid, default: 0] &+= 1
      cancelInFlightBackgroundWalk(for: pid)
      // Structural AX mutations (layout, selection, creation/destruction, row
      // expansion, window geometry) immediately discard the cached model —
      // stale-while-revalidate is restricted strictly to churnDirtyTokens.
      invalidatePreparedModel(for: pid, because: .invalidated, cause: notification)
      if !eventStorming {
        scheduleModelRefresh(for: pid, reason: .axEvent(notification))
        uiDidChange?(pid)
      }
    }
    if Self.notificationMayChangeObservedWindow(
      notification,
      observedElementIsFocusedWindow: observedElementIsFocusedWindow)
    {
      refreshFocusedWindowObservation(for: pid)
    }
    if Self.notificationMayChangeActiveWindowBorder(
      notification,
      observedElementIsFocusedWindow: observedElementIsFocusedWindow)
    {
      activeWindowMayHaveChanged?(pid, notification, observedWindow)
    }
    if Self.notificationMovesFocus(notification) {
      focusedElementMayHaveChanged?(pid)
    }
    if let menu {
      menuDidChange?(pid, notification == kAXMenuOpenedNotification as String, menu)
    }
    focusedElementDidChange?(pid, bundleIdentifier, notification)
  }

  func invalidateWithoutRefresh(pid: pid_t, reason: String) {
    MainThreadHopper.runOrAsync { [weak self] in
      guard let self, pid > 0 else { return }
      self.structuralDirtyTokens[pid, default: 0] &+= 1
      self.cancelInFlightBackgroundWalk(for: pid)
      self.invalidatePreparedModel(for: pid, because: .invalidated, cause: reason)
      FlashLog.debug("[ax] model_invalidated pid=\(pid) reason=\(reason)")
    }
  }

  func invalidateAfterUserAction(pid: pid_t, reason: String, delayMs: Int? = nil) {
    MainThreadHopper.runOrAsync { [weak self] in
      guard let self, pid > 0 else { return }
      self.structuralDirtyTokens[pid, default: 0] &+= 1
      self.cancelInFlightBackgroundWalk(for: pid)
      self.invalidatePreparedModel(for: pid, because: .invalidated, cause: reason)
      self.scheduleModelRefresh(for: pid, reason: .userAction(reason), delayMs: delayMs)
      FlashLog.debug("[ax] model_invalidated pid=\(pid) reason=\(reason)")
    }
  }

  // MARK: AX event storm visibility

  static func axEventStormSettleClientID(pid: pid_t) -> String {
    "core:ax_event_storm_settle:\(pid)"
  }

  /// Arm a quiet-settle wake on the shared clock when a pid enters event-storm
  /// suppression so going quiet for `axEventStormQuietSettleMs` (250 ms) exits
  /// suppression immediately and warms a fresh model instead of waiting out the
  /// full 1 s accounting window.
  func armAXEventStormSettle(for pid: pid_t, afterMs: Int = AppMonitor.axEventStormQuietSettleMs) {
    stormSettlePIDs.insert(pid)
    let id = Self.axEventStormSettleClientID(pid: pid)
    pollScheduler.scheduleOnce(id, afterMs: max(50, afterMs), priority: .normal, on: .main) {
      [weak self] in
      self?.settleAXEventStorm(for: pid)
    }
  }

  func cancelAXEventStormSettle(for pid: pid_t) {
    guard stormSettlePIDs.remove(pid) != nil else { return }
    pollScheduler.unregister(Self.axEventStormSettleClientID(pid: pid))
  }

  func cancelAllAXEventStormSettles() {
    let ids = stormSettlePIDs
    stormSettlePIDs.removeAll()
    for pid in ids {
      pollScheduler.unregister(Self.axEventStormSettleClientID(pid: pid))
    }
  }

  /// Called when a storming pid's quiet-settle wake fires. If the pid has been
  /// quiet for `axEventStormQuietSettleMs`, exits suppression immediately and
  /// schedules a fresh model walk; otherwise checks/flushes the accounting
  /// window and re-arms for the remaining quiet span.
  func settleAXEventStorm(for pid: pid_t, now: DispatchTime = .now()) {
    dispatchPrecondition(condition: .onQueue(.main))
    stormSettlePIDs.remove(pid)
    guard axEventStormingPIDs.contains(pid) else { return }
    let quietMs: Int
    if let lastEvent = axEventStormLastEventAt[pid] {
      quietMs =
        now.uptimeNanoseconds >= lastEvent.uptimeNanoseconds
        ? Int((now.uptimeNanoseconds - lastEvent.uptimeNanoseconds) / 1_000_000)
        : 0
    } else {
      quietMs = Self.axEventStormQuietSettleMs
    }
    if quietMs >= Self.axEventStormQuietSettleMs {
      axEventStormingPIDs.remove(pid)
      axEventStormCounts.removeValue(forKey: pid)
      axEventStormLastEventAt.removeValue(forKey: pid)
      FlashLog.debug("[ax] model_refresh_resumed pid=\(pid) reason=storm_settled")
      scheduleModelRefresh(for: pid, reason: .axEvent("storm_settled"))
      return
    }
    let elapsedMs =
      now.uptimeNanoseconds >= axEventStormWindowStart.uptimeNanoseconds
      ? Int((now.uptimeNanoseconds - axEventStormWindowStart.uptimeNanoseconds) / 1_000_000)
      : 0
    if elapsedMs >= Self.axEventStormWindowMs {
      let settled = flushAXEventStormWindow(elapsedMs: elapsedMs)
      axEventStormWindowStart = now
      for resumedPID in settled {
        axEventStormLastEventAt.removeValue(forKey: resumedPID)
        FlashLog.debug("[ax] model_refresh_resumed pid=\(resumedPID) reason=storm_settled")
        scheduleModelRefresh(for: resumedPID, reason: .axEvent("storm_settled"))
      }
      if axEventStormingPIDs.contains(pid) {
        armAXEventStormSettle(for: pid, afterMs: max(50, Self.axEventStormQuietSettleMs - quietMs))
      }
    } else {
      armAXEventStormSettle(for: pid, afterMs: max(50, Self.axEventStormQuietSettleMs - quietMs))
    }
  }

  /// Count observed AX notifications per pid; flush at most one log line
  /// per window, and only for pids whose event rate is storm-like. See the
  /// constants on `AppMonitor` for why this exists at all.
  @discardableResult
  func noteAXEventForStormDetection(
    pid: pid_t, notification: String, now: DispatchTime = .now()
  ) -> Bool {
    let elapsedMs =
      now.uptimeNanoseconds >= axEventStormWindowStart.uptimeNanoseconds
      ? Int((now.uptimeNanoseconds - axEventStormWindowStart.uptimeNanoseconds) / 1_000_000)
      : 0
    if elapsedMs >= Self.axEventStormWindowMs {
      let settled = flushAXEventStormWindow(elapsedMs: elapsedMs)
      axEventStormWindowStart = now
      for resumedPID in settled where resumedPID != pid {
        axEventStormLastEventAt.removeValue(forKey: resumedPID)
        FlashLog.debug("[ax] model_refresh_resumed pid=\(resumedPID) reason=storm_settled")
        scheduleModelRefresh(for: resumedPID, reason: .axEvent("storm_settled"))
      }
    }
    axEventStormLastEventAt[pid] = now
    axEventStormCounts[pid, default: [:]][notification, default: 0] += 1
    let total = axEventStormCounts[pid]?.values.reduce(0, +) ?? 0
    if total >= Self.axEventStormCountThreshold,
      axEventStormingPIDs.insert(pid).inserted
    {
      suppressScheduledBackgroundModelRefresh(for: pid)
      armAXEventStormSettle(for: pid, afterMs: Self.axEventStormQuietSettleMs)
      if FlashLog.wouldEmit(.debug) {
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"
        FlashLog.debug(
          "[ax] model_refresh_suppressed pid=\(pid) bundle=\(bundle) reason=event_storm")
      }
    }
    return axEventStormingPIDs.contains(pid)
  }

  @discardableResult
  private func flushAXEventStormWindow(elapsedMs: Int) -> Set<pid_t> {
    defer { axEventStormCounts.removeAll(keepingCapacity: true) }
    let previouslyStorming = axEventStormingPIDs
    var stormingPIDs: Set<pid_t> = []
    let logDebug = FlashLog.wouldEmit(.debug)
    for (pid, byName) in axEventStormCounts {
      let total = byName.values.reduce(0, +)
      // Rate, not raw count: the flush is triggered by the first event after
      // the window boundary, so a quiet stretch can leave elapsedMs well
      // above the nominal window and a raw-count check would misfire.
      guard Self.axEventRateIsStorm(count: total, elapsedMs: elapsedMs) else { continue }
      stormingPIDs.insert(pid)
      if logDebug {
        let top = byName.sorted { $0.value > $1.value }.prefix(3)
          .map { "\($0.key)=\($0.value)" }
          .joined(separator: ",")
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "?"
        FlashLog.debug(
          "[ax] event_storm pid=\(pid) bundle=\(bundle) count=\(total) "
            + "window_ms=\(elapsedMs) top=\(top)")
      }
    }
    axEventStormingPIDs = stormingPIDs
    let settled = previouslyStorming.subtracting(stormingPIDs)
    for pid in settled {
      cancelAXEventStormSettle(for: pid)
    }
    return settled
  }

  /// Invalidate every cached LRU model across all apps (called on Space or
  /// display topology changes where screen coordinates for backgrounded apps
  /// are no longer valid).
  func invalidateAllPreparedModels(because miss: PreparedModelMiss, cause: String) {
    dispatchPrecondition(condition: .onQueue(.main))
    cancelAllInFlightBackgroundWalks()
    for cachedPID in preparedModels.cachedPIDs {
      structuralDirtyTokens[cachedPID, default: 0] &+= 1
      invalidatePreparedModel(for: cachedPID, because: miss, cause: cause)
    }
  }

  func onFocusedEnvironmentChanged(reason: ModelRefreshReason) {
    invalidateAllPreparedModels(because: .invalidated, cause: reason.logValue)
    guard let app = NSWorkspace.shared.frontmostApplication else { return }
    let pid = app.processIdentifier
    guard pid > 0 else { return }
    structuralDirtyTokens[pid, default: 0] &+= 1
    invalidatePreparedModel(for: pid, because: .invalidated, cause: reason.logValue)
    scheduleModelRefresh(for: pid, reason: reason)
  }

  // MARK: AX observer install / teardown

  func installObserver(for pid: pid_t) {
    // Without Accessibility permission, AXObserverAddNotification
    // silently fails — no callbacks ever fire and the model silently
    // serves stale hints because dirty tokens never bump. Skip install
    // entirely; we'll retry on the next focus change, by which time
    // the user has likely granted permission.
    if !PermissionCheck.isAccessibilityTrusted {
      if !warnedMissingAXPermission {
        warnedMissingAXPermission = true
        FlashLog.warn(
          "[ax] observer skipped pid=\(pid): Accessibility permission not granted — "
            + "prepared models go stale until it is")
      }
      return
    }
    warnedMissingAXPermission = false
    var observer: AXObserver?
    let err = AXObserverCreate(pid, Self.observerCallback, &observer)
    guard err == .success, let observer else {
      FlashLog.warn("[ax] observer create failed pid=\(pid) err=\(err.rawValue)")
      return
    }

    let appEl = AXApp.make(pid: pid)
    let bundleIdentifier = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    let ctx = ObserverContext(monitor: self, pid: pid, bundleIdentifier: bundleIdentifier)

    let notifications = Self.observedNotifications(forBundleIdentifier: bundleIdentifier)

    AXObserverThread.shared.add(AXObserverGetRunLoopSource(observer))

    // Store the entry before the registrations land so a second focus
    // change can't double-install; a notification registered before its
    // first event simply queues on the observer's port.
    observers[pid] = ObserverEntry(
      observer: observer, appElement: appEl, context: ctx, notifications: notifications)

    // Register off-main. Each AXObserverAddNotification is a synchronous
    // IPC into the target app, up to the 1.5 s messaging timeout apiece
    // when the app is slow to answer — and this runs on the FIRST focus
    // after the app launches, exactly when it's busiest (cold start,
    // Notes' initial iCloud sync). N registrations inline here was a
    // multi-second main-thread stall waiting to happen; on `observerQueue`
    // they also never hold up a walk or a commit on `observerQueue`. The entry,
    // and with it the context the refcon
    // points at, is captured strongly so the refcon stays valid even if
    // teardown drops the entry mid-registration — stragglers then die with
    // the observer's port on release.
    observerQueue.async { [weak self, entry = observers[pid]!] in
      self?.registerApplicationNotifications(notifications, in: entry, attempt: 0)
    }
  }

  /// Delays before re-registering what an app refused because it was not
  /// ready — `kAXErrorCannotComplete`, typically on the first focus of an app
  /// that is still launching. Nothing else retries: the entry exists, so later
  /// focus changes only refresh the window, and the app stayed unobserved for
  /// its whole life — no move, close or minimize ever reached the border.
  static let observerRegistrationRetryDelaysMs = [60, 150, 400, 1_000, 3_000]

  /// Register `notifications` on the application element, then (re)resolve the
  /// focused window, retrying the refused ones on a bounded ladder. `entry`
  /// holds the context the refcon points at, so capturing it keeps that alive.
  /// Runs on `observerQueue`.
  private func registerApplicationNotifications(
    _ notifications: [String], in entry: ObserverEntry, attempt: Int
  ) {
    guard entry.context.isActive, !entry.isTornDown else { return }
    let refcon = Unmanaged.passUnretained(entry.context).toOpaque()
    let refused = notifications.filter {
      AXObserverAddNotification(entry.observer, entry.appElement, $0 as CFString, refcon)
        == .cannotComplete
    }
    replaceFocusedWindowObservation(in: entry)
    guard !refused.isEmpty else { return }
    let pid = entry.context.pid
    guard attempt < Self.observerRegistrationRetryDelaysMs.count else {
      FlashLog.warn(
        "[ax] observer_registration_gave_up pid=\(pid) refused=\(refused.count)")
      return
    }
    guard entry.context.isActive, !entry.isTornDown else { return }
    FlashLog.debug(
      "[ax] observer_registration_retry pid=\(pid) refused=\(refused.count) "
        + "attempt=\(attempt + 1)")
    // The ladder rides the shared clock. `.normal`: until a retry lands the
    // app's events go unobserved, so it may not drift by a whole second, but
    // no surface is waiting on the exact instant.
    pollScheduler.scheduleOnce(
      "core:ax_observer_retry:\(pid)", afterMs: Self.observerRegistrationRetryDelaysMs[attempt],
      priority: .normal, on: observerQueue
    ) { [weak self] in
      self?.registerApplicationNotifications(refused, in: entry, attempt: attempt + 1)
    }
  }

  private func refreshFocusedWindowObservation(for pid: pid_t) {
    guard let entry = observers[pid] else { return }
    observerQueue.async { [weak self, entry] in
      self?.replaceFocusedWindowObservation(in: entry)
    }
  }

  private func replaceFocusedWindowObservation(in entry: ObserverEntry) {
    guard entry.context.isActive else { return }
    var raw: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(
      entry.appElement, kAXFocusedWindowAttribute as CFString, &raw)
    guard entry.context.isActive else { return }
    let next: AXUIElement?
    if status == .success, let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() {
      next = (raw as! AXUIElement)
    } else {
      next = nil
    }
    if let current = entry.focusedWindow, let next, CFEqual(current, next) {
      return
    }

    if let current = entry.focusedWindow {
      for notification in Self.focusedWindowObservedNotifications {
        _ = AXObserverRemoveNotification(
          entry.observer, current, notification as CFString)
      }
    }
    entry.focusedWindow = next
    entry.context.setFocusedWindow(next)
    if let next {
      let refcon = Unmanaged.passUnretained(entry.context).toOpaque()
      for notification in Self.focusedWindowObservedNotifications {
        _ = AXObserverAddNotification(
          entry.observer, next, notification as CFString, refcon)
      }
      MainThreadHopper.runOrAsync { [weak self] in
        guard let self, self.observers[entry.context.pid] === entry else { return }
        self.focusedWindowDidResolve?(entry.context.pid, next)
      }
    }
  }

  private func teardownObserver(for pid: pid_t) {
    pollScheduler.unregister("core:ax_observer_retry:\(pid)")
    guard let entry = observers.removeValue(forKey: pid) else { return }
    entry.context.invalidate()
    // Removing the run-loop source stops callback delivery immediately
    // (CFRunLoop is thread-safe); the per-notification deregistrations are
    // IPC — usually against an already-dead process here — so they follow
    // on observerQueue, off the input path. `entry` is captured strongly, which
    // keeps observer/element/refcon alive until the removals finish.
    AXObserverThread.shared.remove(AXObserverGetRunLoopSource(entry.observer))
    observerQueue.async { [pollScheduler] in
      entry.isTornDown = true
      pollScheduler.unregister("core:ax_observer_retry:\(pid)")
      if let window = entry.focusedWindow {
        for n in Self.focusedWindowObservedNotifications {
          _ = AXObserverRemoveNotification(entry.observer, window, n as CFString)
        }
        entry.focusedWindow = nil
        entry.context.setFocusedWindow(nil)
      }
      for n in entry.notifications {
        _ = AXObserverRemoveNotification(entry.observer, entry.appElement, n as CFString)
      }
    }
  }

  func teardownAllObservers() {
    for pid in Array(observers.keys) {
      teardownObserver(for: pid)
    }
  }
}

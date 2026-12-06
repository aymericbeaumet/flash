import AppKit
import FlashCore

/// Every host event goes out once, here, to every subscriber: the plugins
/// whose manifest `listen` admits it, the `[monitors]` whose `event` does,
/// and the socket clients subscribed to it (`IPCEventHub`). One catalog
/// (`PluginProtocol.hostEvents`), one fan-out, so a hook in the
/// configuration and a script hear exactly what a plugin hears. Capability-gated
/// events (`HostEvent.requiredCapability != nil`, such as `core:calendar.changed`)
/// reach only plugins holding that capability and never generic monitors or IPC.
extension AppDelegate {
  func emitHostEvent(_ event: PluginEvent) {
    pluginManager.emit(event)
    guard HostEvent(rawValue: event.name)?.requiredCapability == nil else { return }
    forwardEventToMonitorsPlugin(event)
    ipcEvents.publish(event)
  }

  /// Whether a plugin, an event monitor or a socket client subscribes to
  /// `name`: what keeps the OS source behind a host event running.
  func hostEventHasSubscriber(_ name: String) -> Bool {
    if pluginManager.hasListener(for: name) { return true }
    guard HostEvent(rawValue: name)?.requiredCapability == nil else { return false }
    return ipcEvents.hasSubscriber(for: name)
      || eventMonitorWatches.values.contains { $0.listens(to: name) }
  }

  /// Whether a plugin or a socket client hears every `event`: unlike an
  /// event monitor, which names its times and thresholds, they take the
  /// defaults (every minute, the 300 s idle threshold).
  func hostEventHasClientListener(_ event: HostEvent) -> Bool {
    pluginManager.hasListener(for: event) || ipcEvents.hasSubscriber(for: event.rawValue)
  }

  /// `core:mode.changed`, when the mode's name changed and something listens.
  func emitModeChanged(from previous: Mode, to next: Mode) {
    let mode = FlashStatusReport.modeName(next)
    let before = FlashStatusReport.modeName(previous)
    guard mode != before, hostEventHasSubscriber(HostEvent.modeChanged.rawValue) else { return }
    emitHostEvent(PluginEvent(.modeChanged, payload: ["mode": mode, "previous": before]))
  }

  /// The session's first labels are on screen: `core:hints.shown`, once.
  func announceHintSession(surface: String, targets: Int) {
    guard hintSession.shownSurface == nil else { return }
    hintSession.shownSurface = surface
    guard hostEventHasSubscriber(HostEvent.hintsShown.rawValue) else { return }
    emitHostEvent(PluginEvent(.hintsShown, payload: ["surface": surface, "targets": targets]))
  }

  /// The session committed a target: `core:hints.committed`, never which.
  func noteHintCommitted() {
    guard let surface = hintSession.shownSurface else { return }
    hintSession.committed = true
    guard hostEventHasSubscriber(HostEvent.hintsCommitted.rawValue) else { return }
    emitHostEvent(PluginEvent(.hintsCommitted, payload: ["surface": surface]))
  }

  /// A shown session is ending: `core:hints.cancelled` unless it committed.
  func noteHintSessionEnding(_ session: HintSession) {
    guard let surface = session.shownSurface, !session.committed,
      hostEventHasSubscriber(HostEvent.hintsCancelled.rawValue)
    else { return }
    emitHostEvent(PluginEvent(.hintsCancelled, payload: ["surface": surface]))
  }
}

/// The host events Flash observes for nobody but its subscribers: sleep
/// and wake, the displays sleeping and waking, the lock screen, a display
/// connected or removed, and the active Space. Workspace and distributed
/// notifications, delivered on main; each emits only while something listens.
final class SystemEventObservers {
  private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
  private var displays: [CGDirectDisplayID: String] = SystemEventObservers.currentDisplays()

  func start(emit: @escaping (PluginEvent) -> Void) {
    guard tokens.isEmpty else { return }
    let workspace = NSWorkspace.shared.notificationCenter
    let distributed = DistributedNotificationCenter.default()
    let signals: [(NotificationCenter, Notification.Name, HostEvent)] = [
      (workspace, NSWorkspace.willSleepNotification, .systemSlept),
      (workspace, NSWorkspace.didWakeNotification, .systemWoke),
      (workspace, NSWorkspace.screensDidSleepNotification, .displaysSlept),
      (workspace, NSWorkspace.screensDidWakeNotification, .displaysWoke),
      (workspace, NSWorkspace.activeSpaceDidChangeNotification, .spaceChanged),
      (distributed, Notification.Name("com.apple.screenIsLocked"), .screenLocked),
      (distributed, Notification.Name("com.apple.screenIsUnlocked"), .screenUnlocked),
    ]
    for (center, notification, event) in signals {
      let token = center.addObserver(forName: notification, object: nil, queue: .main) { _ in
        emit(PluginEvent(event))
      }
      tokens.append((center, token))
    }
    let screens = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      guard let self, let change = self.displayChange() else { return }
      emit(PluginEvent(.displaysChanged, payload: change))
    }
    tokens.append((NotificationCenter.default, screens))
    // Foundation caches the system time zone until it is reset: without
    // this, every reader of `TimeZone.current` would keep the old zone
    // whatever the bar shows. The status controller re-renders on the same
    // notification.
    let zone = NotificationCenter.default.addObserver(
      forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
    ) { _ in NSTimeZone.resetSystemTimeZone() }
    tokens.append((NotificationCenter.default, zone))
  }

  func stop() {
    for (center, token) in tokens { center.removeObserver(token) }
    tokens.removeAll()
  }

  /// The displays connected or removed since the last look; nil when the
  /// set is the same (a resolution or arrangement change).
  private func displayChange() -> [String: Any]? {
    let now = Self.currentDisplays()
    guard let change = Self.displayChange(from: displays, to: now) else { return nil }
    displays = now
    return change
  }

  static func displayChange(
    from previous: [CGDirectDisplayID: String], to current: [CGDirectDisplayID: String]
  ) -> [String: Any]? {
    let added = current.keys.filter { previous[$0] == nil }.compactMap { current[$0] }.sorted()
    let removed = previous.keys.filter { current[$0] == nil }.compactMap { previous[$0] }.sorted()
    guard !added.isEmpty || !removed.isEmpty else { return nil }
    return ["added": added, "removed": removed, "displays": current.values.sorted()]
  }

  private static func currentDisplays() -> [CGDirectDisplayID: String] {
    var displays: [CGDirectDisplayID: String] = [:]
    for screen in NSScreen.screens {
      guard
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
          as? NSNumber
      else { continue }
      displays[CGDirectDisplayID(number.uint32Value)] = screen.localizedName
    }
    return displays
  }
}

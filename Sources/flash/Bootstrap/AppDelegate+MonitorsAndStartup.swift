import AppKit
import FlashCore
import Foundation

/// Pre-spawn one-time migration of the legacy core monitor run cooldown ledger
/// (`~/Library/Application Support/Flash/monitor-runs.json`) into the
/// `monitors` plugin's private data directory (`0600`).
enum MonitorRunsMigration {
  static func migrateIfNeeded(into baseDataDir: URL) {
    guard NSClassFromString("XCTestCase") == nil else { return }
    let support =
      FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(
        "Library/Application Support")
    let legacy = support.appendingPathComponent("Flash/monitor-runs.json", isDirectory: false)
    let destDir = baseDataDir.appendingPathComponent("monitors", isDirectory: true)
    let dest = destDir.appendingPathComponent("monitor-runs.json", isDirectory: false)
    migrateFileIfNeeded(from: legacy, to: dest)
  }

  static func migrateFileIfNeeded(from legacy: URL, to dest: URL) {
    let fm = FileManager.default
    guard !fm.fileExists(atPath: dest.path), fm.fileExists(atPath: legacy.path) else { return }
    guard let data = try? Data(contentsOf: legacy) else { return }
    do {
      try fm.createDirectory(
        at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
      try fm.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: dest.deletingLastPathComponent().path)
      try PrivateFile.write(data, to: dest)
      FlashLog.info(
        "[monitors] migrated legacy monitor-runs.json into plugin data directory",
        fields: ["dest": dest.path])
    } catch {
      FlashLog.warn("[monitors] could not migrate legacy monitor-runs.json: \(error)")
    }
  }
}

/// Serializes `[monitors.<name>]` and `[startup]` config sections into the JSON
/// contracts consumed by `monitors.v1` and `startup.v1`.
enum MonitorsAndStartupPayload {
  static func monitorsConfigure(config: Config, loginEnv: [String: String]) -> Data? {
    var rows: [[String: Any]] = []
    for name in config.monitors.keys.sorted() {
      guard let monitor = config.monitors[name] else { continue }
      let isEvent = !monitor.event.isEmpty
      let origin = Config.defaultMonitors[name] == nil ? "config" : "default"
      var row: [String: Any] = [
        "id": name,
        "origin": origin,
        "kind": isEvent ? "event" : "value",
        "enabled": monitor.enabled && monitor.problem == nil,
        "value": monitor.value,
        "message": monitor.message,
        "detail": monitor.detail,
        "warning": monitor.warning as Any? ?? NSNull(),
        "error": monitor.error as Any? ?? NSNull(),
        "direction": monitor.direction.rawValue,
        "interval_s": monitor.intervalSeconds,
        "event": monitor.event,
        "app": monitor.app.isEmpty ? NSNull() : monitor.app,
        "usb": monitor.usb.map(Config.usbFilterJSON) ?? NSNull(),
        "idle_s": monitor.idleSeconds ?? IdleWatch.defaultSeconds,
        "at": monitor.at.map(\.description),
        "days": monitor.days.map(\.rawValue),
        "run": monitor.run.map(\.argv),
        "timeout_s": monitor.timeout,
        "cooldown_s": monitor.cooldown,
        "alert": monitor.alert,
        "notify": monitor.notify,
      ]
      if monitor.warning == nil { row["warning"] = NSNull() }
      if monitor.error == nil { row["error"] = NSNull() }
      rows.append(row)
    }
    return try? JSONSerialization.data(
      withJSONObject: ["monitors": rows, "login_env": loginEnv], options: [.sortedKeys])
  }

  static func startupConfigure(startup: Config.Startup, loginEnv: [String: String]) -> Data? {
    let payload: [String: Any] = [
      "run": startup.run.map(\.argv),
      "timeout_s": startup.timeoutSeconds,
      "login_env": loginEnv,
    ]
    return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
  }

  static func telemetryLevelValue(_ raw: String) -> Double {
    switch raw {
    case "ok": return 0
    case "warning": return 1
    case "error": return 2
    default: return -1
    }
  }
}

/// Wires the `monitors` and `startup` plugins (`host.notify`, `host.alert`,
/// `host.command`, `host.status_eval`, `monitors.v1`, `startup.v1`,
/// `monitors:snapshot`, and `monitors:triggered`) into `AppDelegate`.
extension AppDelegate {
  func wireMonitorsAndStartupBridge() {
    pluginManager.hostRPC.onHostNotify = { [weak self] command, scope, completion in
      scope.enqueue(on: .main) {
        guard let self else {
          completion("notifications are unavailable in this process")
          return
        }
        self.performNotify(command, completion: completion)
      }
    }

    pluginManager.hostRPC.onHostAlert = { [weak self] alert, scope in
      scope.enqueue(on: .main) {
        self?.presentMonitorAlert(alert)
      }
    }

    pluginManager.hostRPC.onHostCommand = { [weak self] command, scope, completion in
      scope.enqueue(on: .main) {
        guard let self else {
          completion(false, "unavailable")
          return
        }
        let words = command.argv
        if words.count >= 3,
          let prompt = self.pluginManager.commandConfirmation(
            CommandName(words[1], words[2]), in: self.pluginSelectorContext())
        {
          FlashLog.warn(
            "[plugin] host.command refused confirmation-gated command",
            fields: ["command": "\(words[1]) \(words[2])", "prompt": prompt])
          completion(false, "refused")
          return
        }
        self.performMappedCommand(command) { outcome in
          switch outcome {
          case .performed: completion(true, "performed")
          case .chordSent: completion(true, "chord_sent")
          case .failed: completion(false, "failed")
          case .unavailable: completion(false, "unavailable")
          case .noTarget: completion(false, "no_target")
          case .refused: completion(false, "refused")
          }
        }
      }
    }

    pluginManager.hostRPC.onHostStatusEval = { [weak self] templates, scope, completion in
      scope.enqueue(on: .main) {
        guard let controller = self?.statusBarController else {
          completion(Array(repeating: "", count: templates.count))
          return
        }
        controller.evaluateTemplates(templates, completion: completion)
      }
    }
  }

  /// Handle `monitors:snapshot` and `monitors:triggered` events emitted by the
  /// `monitors` plugin.
  func handleMonitorsPluginEvent(_ event: PluginEvent) {
    switch event.name {
    case "monitors:snapshot":
      if let rows = event.payload["monitors"] as? [[String: Any]] {
        monitorSnapshotsJSON = rows
        debugStateDidChange()
      }
      if let metrics = event.payload["metrics"] as? [[String: Any]] {
        for entry in metrics {
          guard let monitor = entry["monitor"] as? String else { continue }
          if let value = entry["value"] as? Double {
            FlashTelemetry.record(.monitorValue, value, ["monitor": monitor])
          } else if let num = entry["value"] as? NSNumber {
            FlashTelemetry.record(.monitorValue, num.doubleValue, ["monitor": monitor])
          }
          if let level = entry["level"] as? String {
            FlashTelemetry.record(
              .monitorLevel, MonitorsAndStartupPayload.telemetryLevelValue(level),
              ["monitor": monitor])
          }
        }
      }
    case "monitors:triggered":
      guard let monitor = event.payload["monitor"] as? String,
        let level = event.payload["level"] as? String
      else { return }
      if hostEventHasSubscriber(HostEvent.monitorTriggered.rawValue) {
        emitHostEvent(
          PluginEvent(.monitorTriggered, payload: ["monitor": monitor, "level": level]))
      }
    default:
      break
    }
  }

  /// Push effective monitors configuration to `StatusBarController` (for
  /// segment/OTLP/`#()` observation), core event watches (for demand-gated OS
  /// sources), and `monitors.v1` `configure`.
  func reconcileMonitorsPlugin(with effective: Config) {
    statusBarController?.updateMonitorWatches(effective.monitorWatchSpecs)
    eventMonitorWatches = effective.eventMonitorWatches
    reconcileHostEventSources()
    guard config.plugins.isOfficialPluginEnabled("monitors") else {
      monitorSnapshotsJSON = []
      debugStateDidChange()
      return
    }
    FlashProcessEnvironment.shared.whenResolved(on: .main) { [weak self] in
      guard let self, self.moduleRegistry.isActive(.monitors) else { return }
      let latest = PluginPresetMerger.merge(
        config: self.config, presets: self.pluginManager.pluginPresets())
      guard
        let payload = MonitorsAndStartupPayload.monitorsConfigure(
          config: latest, loginEnv: FlashProcessEnvironment.shared.environment)
      else { return }
      let deliver = MainQueueCompletion<Data> { [weak self] replyPayload in
        guard let self,
          let obj = try? JSONSerialization.jsonObject(with: replyPayload) as? [String: Any],
          let rows = obj["monitors"] as? [[String: Any]]
        else { return }
        self.monitorSnapshotsJSON = rows
        self.debugStateDidChange()
      }
      _ = self.pluginManager.invokeServiceFromHost(
        service: "monitors.v1", method: "configure", payload: payload, timeoutMs: 10_000
      ) { outcome in
        guard case .ok(let raw) = outcome,
          let reply = try? ProtocolV1.ServiceCallReply.decodeBinary(raw)
        else { return }
        deliver.deliver { reply.payload }
      }
    }
  }

  /// Clear monitors state when the `.monitors` module deactivates.
  func deactivateMonitorsPlugin() {
    statusBarController?.updateMonitorWatches([:])
    eventMonitorWatches = [:]
    monitorSnapshotsJSON = []
    reconcileHostEventSources()
    guard config.plugins.isOfficialPluginEnabled("monitors"),
      let payload = try? JSONSerialization.data(
        withJSONObject: ["monitors": [], "login_env": [String: String]()])
    else { return }
    _ = pluginManager.invokeServiceFromHost(
      service: "monitors.v1", method: "configure", payload: payload, timeoutMs: 2_000
    ) { _ in }
  }

  /// Forward a host event to the `monitors` plugin only when at least one
  /// enabled event monitor matches its event name.
  func forwardEventToMonitorsPlugin(_ event: PluginEvent) {
    guard eventMonitorWatches.values.contains(where: { $0.listens(to: event.name) }) else {
      return
    }
    var body: [String: Any] = ["name": event.name, "payload": event.payload]
    if let bundleID = event.bundleID { body["bundle_id"] = bundleID }
    guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return }
    _ = pluginManager.invokeServiceFromHost(
      service: "monitors.v1", method: "event", payload: payload, timeoutMs: 5_000
    ) { _ in }
  }

  /// Trigger an immediate value-monitor evaluation when watched status inputs
  /// change in `StatusBarController`.
  func pokeMonitorsEvaluation() {
    guard moduleRegistry.isActive(.monitors),
      config.plugins.isOfficialPluginEnabled("monitors"),
      let payload = "{}".data(using: .utf8)
    else { return }
    _ = pluginManager.invokeServiceFromHost(
      service: "monitors.v1", method: "evaluate", payload: payload, timeoutMs: 5_000
    ) { _ in }
  }

  /// The Inspector `/monitors` array for `/api/state["monitors"]`.
  func monitorsJSON() -> [[String: Any]] {
    monitorSnapshotsJSON
  }

  /// A monitor rose into warning or error: show it as the one centred alert.
  /// A confirmation owns that alert while it asks, so the monitor's waits
  /// for the session to end rather than replace the question.
  func presentMonitorAlert(_ alert: StatusAlert) {
    guard hintSession.confirmation == nil else {
      pendingMonitorAlert = alert
      return
    }
    pendingMonitorAlert = nil
    shownConfigError = nil
    overlay.displayAlert(alert)
  }

  /// Show the alert held back by a confirmation, once none is asking.
  func presentPendingMonitorAlert() {
    guard let alert = pendingMonitorAlert, hintSession.confirmation == nil else { return }
    presentMonitorAlert(alert)
  }

  /// Trigger `[startup] run` once at launch via `startup.v1` `run_at_launch`
  /// when `[startup] run` is non-empty and the `startup` plugin is enabled.
  func runStartupCommandsAtLaunch() {
    guard !config.startup.run.isEmpty,
      config.plugins.isOfficialPluginEnabled("startup")
    else { return }
    FlashProcessEnvironment.shared.whenResolved(on: .main) { [weak self] in
      guard let self, !self.config.startup.run.isEmpty else { return }
      guard
        let payload = MonitorsAndStartupPayload.startupConfigure(
          startup: self.config.startup, loginEnv: FlashProcessEnvironment.shared.environment)
      else { return }
      _ = self.pluginManager.invokeServiceFromHost(
        service: "startup.v1", method: "run_at_launch", payload: payload,
        timeoutMs: UInt32(min(max(self.config.startup.timeoutSeconds * 1000, 10_000), 3_600_000))
      ) { _ in }
    }
  }

  /// Sync the latest `[startup]` configuration into `startup.v1` before
  /// dispatching `flash startup run`.
  func syncStartupConfigBeforeCommand(_ done: @escaping () -> Void) {
    let finish = MainQueueCompletion<Void> { _ in done() }
    FlashProcessEnvironment.shared.whenResolved(on: .main) { [weak self] in
      guard let self,
        let payload = MonitorsAndStartupPayload.startupConfigure(
          startup: self.config.startup, loginEnv: FlashProcessEnvironment.shared.environment)
      else {
        finish.deliver { () }
        return
      }
      _ = self.pluginManager.invokeServiceFromHost(
        service: "startup.v1", method: "configure", payload: payload, timeoutMs: 5_000
      ) { _ in
        finish.deliver { () }
      }
    }
  }

  /// Stop any in-flight monitor or startup command runs during application quit.
  func stopMonitorsAndStartupOnShutdown() {
    if let payload = try? JSONSerialization.data(withJSONObject: ["reason": "Flash quit"]) {
      _ = pluginManager.invokeServiceFromHost(
        service: "monitors.v1", method: "cancel_all", payload: payload, timeoutMs: 1_000
      ) { _ in }
    }
    if let payload = "{}".data(using: .utf8) {
      _ = pluginManager.invokeServiceFromHost(
        service: "startup.v1", method: "stop", payload: payload, timeoutMs: 1_000
      ) { _ in }
    }
  }
}

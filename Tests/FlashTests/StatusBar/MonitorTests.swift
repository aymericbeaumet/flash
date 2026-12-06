import CoreGraphics
import XCTest

@testable import flash

/// `[monitors.<name>]` configuration parsing, defaults, segment observation,
/// display-change event payloads, `/monitors` page route, and alert/confirmation
/// deferral. Runtime state machines, event matching, and sequential runs live
/// in the `monitors` plugin (`Plugins/monitors`).
final class MonitorTests: XCTestCase {
  // MARK: - Configuration

  private func messages(_ config: Config) -> [String] {
    config.loadingDiagnostics.map(\.message)
  }

  func testEveryMonitorKeyParses() throws {
    let config = ConfigLoader.parse(
      """
      [statusbar.sources.load]
      command = ["/usr/bin/true"]

      [monitors.load]
      enabled = false
      value = "#{flash.source.load}"
      message = "Load #{flash.source.load}"
      detail = "#{flash.source.load} runnable"
      warning = 4
      error = 8.5
      direction = "above"
      interval = 30
      """)
    XCTAssertEqual(messages(config), [])
    let monitor = try XCTUnwrap(config.monitors["load"])
    XCTAssertEqual(
      monitor,
      Config.Monitor(
        enabled: false, value: "#{flash.source.load}", message: "Load #{flash.source.load}",
        detail: "#{flash.source.load} runnable", warning: 4, error: 8.5, direction: .above,
        intervalSeconds: 30))
    XCTAssertNil(config.enabledMonitors["load"])
    XCTAssertNil(config.monitorWatchSpecs["load"])
    XCTAssertNotNil(config.monitorWatchSpecs["battery"])
  }

  func testAUserLayerRetunesABuiltInMonitorKeyByKey() throws {
    let config = ConfigLoader.parse(
      """
      [monitors.disk]
      warning = 80
      error = false

      [monitors.battery]
      enabled = false
      """)
    XCTAssertEqual(messages(config), [])
    let disk = try XCTUnwrap(config.monitors["disk"])
    XCTAssertEqual(disk.warning, 80)
    XCTAssertNil(disk.error, "false removes the bundled threshold")
    XCTAssertEqual(disk.value, Config.defaultMonitors["disk"]?.value)
    XCTAssertNil(config.enabledMonitors["battery"])
    XCTAssertNotNil(config.monitorWatchSpecs["disk"])
  }

  func testMalformedMonitorsAreReportedAndDoNotRun() {
    let config = ConfigLoader.parse(
      """
      [monitors."bad name"]
      value = "1"
      warning = 1

      [monitors.flat]
      value = "1"

      [monitors.backwards]
      value = "1"
      warning = 50
      error = 10

      [monitors.typo]
      value = "1"
      warning = "high"
      direction = "sideways"
      interval = 0
      treshold = 4

      [monitors.unknown]
      value = "#{flash.nope}"
      warning = 1
      """)
    let found = messages(config)
    for expected in [
      "monitor name 'bad name' must use only letters, digits, '_' and '-'",
      "monitors.flat needs a warning or an error threshold",
      "monitors.backwards.warning must be below .error when direction is \"above\"",
      "monitors.typo.warning must be a number, or false to remove it",
      "monitors.typo.direction must be \"above\" or \"below\"",
      "monitors.typo.interval must be an integer between 1 and 86400 (seconds)",
      "unknown config key 'monitors.typo.treshold'",
      "monitors.typo needs a warning or an error threshold",
      "monitors.unknown.value has unknown Flash value flash.nope",
    ] {
      XCTAssertTrue(found.contains { $0.hasPrefix(expected) }, "\(expected) in \(found)")
    }
    for name in ["flat", "backwards", "typo"] {
      XCTAssertNil(config.enabledMonitors[name], name)
      XCTAssertNil(config.monitorWatchSpecs[name], name)
    }
  }

  func testTheCoreMonitorValuesAreKnownToTheLanguage() {
    let config = ConfigLoader.parse(
      """
      [monitors.mine]
      value = "#{flash.plugins.error_count} #{flash.plugins.spawn_ms}"
      detail = "#{flash.plugins.errors} #{flash.plugins.spawn_id}"
      warning = 1
      """)
    XCTAssertEqual(messages(config), [])
  }

  func testMemoryPressureIsAPluginValueNotACoreOne() {
    let config = ConfigLoader.parse(
      """
      [monitors.mine]
      value = "#{flash.memory_pressure}"
      warning = 1
      """)
    XCTAssertEqual(
      messages(config), ["monitors.mine.value has unknown Flash value flash.memory_pressure"])
    XCTAssertEqual(
      Config.defaultMonitors["memory"]?.value, "#{flash.sysinfo.memory_pressure}%%")
  }

  func testTheBuiltInMonitorsReadOnlySegmentsTheBundledPluginsDeclare() throws {
    let declared = Dictionary(
      uniqueKeysWithValues: try SourceCommandFallbackTests.officialManifests().map {
        ($0.id, Set($0.status))
      })
    let read = ConfigLoader.parse("").statusSegmentsRead()
    XCTAssertEqual(
      read, ["sysinfo": ["disks_percent", "memory_pressure", "power_percent", "power_state"]])
    for (plugin, names) in read {
      let missing = names.subtracting(declared[plugin] ?? [])
      XCTAssertEqual(missing, [], "\(plugin) declares what the built-in monitors read")
    }
  }

  func testTheBuiltInPluginMonitorsNameThePluginsTheyCount() {
    XCTAssertEqual(Config.defaultMonitors["plugin_errors"]?.detail, "#{flash.plugins.errors}")
    XCTAssertEqual(
      Config.defaultMonitors["plugin_spawn"]?.detail,
      "#{flash.plugins.spawn_id} #{flash.plugins.spawn_ms} ms")
    for name in ["battery", "disk", "memory"] {
      XCTAssertEqual(Config.defaultMonitors[name]?.detail, "", "\(name) alerts with its value")
    }
  }

  func testAnEnabledMonitorKeepsThePluginSegmentsItReadsObserved() {
    var config = ConfigLoader.parse(
      """
      [monitors.battery]
      enabled = false

      [monitors.mine]
      value = "#{flash.sysinfo.cpu_percent}"
      message = "#{flash.sysinfo.cpu_label}"
      detail = "#{flash.sysinfo.cpu_top}"
      warning = 90
      """)
    XCTAssertFalse(config.statusBar.enabled)
    let observed = config.statusSegmentsRead()
    XCTAssertEqual(Set(observed.keys), ["sysinfo"])
    XCTAssertEqual(
      observed["sysinfo"],
      ["cpu_percent", "cpu_label", "cpu_top", "disks_percent", "memory_pressure"],
      "the custom monitor's cpu segments beside the built-in disk and memory monitors'")
    XCTAssertFalse(
      observed["sysinfo"]?.contains("power_percent") ?? false,
      "a disabled monitor observes nothing")
    config.monitors["mine"]?.enabled = false
    XCTAssertEqual(
      config.statusSegmentsRead()["sysinfo"], ["disks_percent", "memory_pressure"])
    config.monitors["memory"]?.enabled = false
    XCTAssertEqual(config.statusSegmentsRead()["sysinfo"], ["disks_percent"])
  }

  func testNotifyNeedsSomethingToSay() {
    let config = ConfigLoader.parse(
      """
      [monitors.loud]
      value = "1"
      warning = 1
      notify = true

      [monitors.silent]
      value = "1"
      run = ["/usr/bin/true"]
      notify = true

      [monitors.wake]
      event = "core:system.woke"
      run = ["/usr/bin/true"]
      notify = true

      [monitors.typo]
      value = "1"
      warning = 1
      notify = "yes"
      """)
    let messages = config.diagnostics.map(\.message)
    XCTAssertEqual(config.monitors["loud"]?.notify, true)
    XCTAssertTrue(
      messages.contains {
        $0.contains(
          "monitors.silent notifies on a rise, which needs a warning or an error threshold")
      }, "\(messages)")
    XCTAssertTrue(
      messages.contains { $0.contains("monitors.wake notifies with its message, which is empty") },
      "\(messages)")
    XCTAssertTrue(messages.contains { $0.contains("monitors.typo.notify must be true or false") })
    let event = ConfigLoader.parse(
      """
      [monitors.wake]
      event = "core:system.woke"
      message = "Awake"
      alert = false
      notify = true
      """)
    XCTAssertEqual(event.monitors["wake"]?.alert, false)
    XCTAssertEqual(event.monitors["wake"]?.notify, true)
    XCTAssertNotNil(event.eventMonitorWatches["wake"])
  }

  func testEventMonitorsParseAndRejectWhatOnlyAValueHas() throws {
    let config = ConfigLoader.parse(
      """
      [monitors.wake]
      event = "core:system.woke"
      run = ["flash", "caffeinate", "off"]

      [monitors.apps]
      event = ["core:apps.launched", "core:apps.terminated"]
      app = "com.apple.Safari"
      run = ["/usr/bin/true", "--flag"]
      message = "Safari came or went"

      [monitors.both]
      event = "core:system.woke"
      value = "1"
      run = ["/usr/bin/true"]

      [monitors.limited]
      event = "core:system.woke"
      warning = 3
      run = ["/usr/bin/true"]

      [monitors.nowhere]
      event = "core:nothing.*"
      run = ["/usr/bin/true"]

      [monitors.idle]
      event = "core:screen.locked"

      [monitors.stray]
      value = "1"
      warning = 1
      app = "com.apple.Safari"

      [monitors.changes]
      value = "#{flash.focused_app_name}"
      run = ["/usr/bin/true"]
      """)
    let found = messages(config)
    for expected in [
      "monitors.both watches either a value or an event, not both",
      "monitors.limited has thresholds, which only a value has",
      "monitors.nowhere.event \"core:nothing.*\" matches no host event",
      "monitors.idle needs a run or a message for its events",
      "monitors.stray.app narrows events; it needs an event",
    ] {
      XCTAssertTrue(found.contains { $0.hasPrefix(expected) }, "\(expected) in \(found)")
    }
    XCTAssertEqual(Set(config.eventMonitorWatches.keys), ["wake", "apps"])
    XCTAssertEqual(config.monitors["apps"]?.app, "com.apple.Safari")
    XCTAssertEqual(config.monitors["apps"]?.message, "Safari came or went")
    XCTAssertEqual(
      config.monitors["wake"]?.run,
      [parseMappingCommand(argv: ["flash", "caffeinate", "off"])].compactMap { $0 })
    XCTAssertEqual(config.monitors["apps"]?.run, [.shellCommand(["/usr/bin/true", "--flag"])])
    XCTAssertNil(config.monitorWatchSpecs["wake"], "value watches cover value monitors only")
    XCTAssertNotNil(config.monitorWatchSpecs["changes"])
  }

  func testADisplayChangeNamesWhatWasConnectedAndRemoved() throws {
    let before: [CGDirectDisplayID: String] = [1: "Built-in Retina Display"]
    let after: [CGDirectDisplayID: String] = [1: "Built-in Retina Display", 2: "Studio Display"]
    let added = try XCTUnwrap(SystemEventObservers.displayChange(from: before, to: after))
    XCTAssertEqual(added["added"] as? [String], ["Studio Display"])
    XCTAssertEqual(added["removed"] as? [String], [])
    let removed = try XCTUnwrap(SystemEventObservers.displayChange(from: after, to: before))
    XCTAssertEqual(removed["removed"] as? [String], ["Studio Display"])
    XCTAssertNil(SystemEventObservers.displayChange(from: after, to: after), "same displays")
  }

  // MARK: - The help page & alert deferral

  func testTheMonitorsPageAndItsCommand() {
    XCTAssertEqual(DebugServer.Page(path: "/monitors"), .monitors)
    XCTAssertEqual(DebugServer.Page.monitors.path, "/monitors")
    XCTAssertNil(DebugServer.Page(path: "/monitors/battery"))
    XCTAssertEqual(
      parseMappingCommand(argv: ["flash", "monitors", "show"])?.command, .showMonitors)
    XCTAssertEqual(
      parseMappingCommand(argv: ["flash", "monitors", "show"])?.command?.diagnosticDescription,
      "flash monitors show")
    XCTAssertNil(parseMappingCommand(argv: ["flash", "monitors", "show", "--name=x"]))
    XCTAssertNil(parseMappingCommand(argv: ["flash", "monitors_show"]))
    XCTAssertEqual(DebugServer.Page(path: "/docs/monitors"), .docs(page: "monitors"))
  }

  func testAMonitorAlertIsTheOneAlertAndOutlivesTeardown() throws {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer {
      panel.dismissAlert()
      panel.orderOut(nil)
    }
    panel.displayAlert(
      StatusAlert(title: "Startup disk almost full", value: "93%", style: .warning))
    let toast = try XCTUnwrap(panel.toast)
    XCTAssertTrue(toast.outlivesTeardown, "a mode change or app switch leaves it up")
    XCTAssertEqual(toast.layer.sublayers?.count, 2, "the message over the value")
    panel.hide()
    XCTAssertNotNil(panel.toast)
  }

  func testAConfirmationKeepsItsQuestionAndTheMonitorAlertFollowsIt() throws {
    _ = NSApplication.shared
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    defer {
      delegate.overlay.dismissAlert()
      delegate.overlay.orderOut(nil)
    }
    delegate.hintSession.phase = .confirming(.init(prompt: "Close?", command: .tabClose))
    delegate.overlay.displayAlert(.confirmation("Close?"))
    let alert = StatusAlert(title: "Battery low", value: "9%", style: .error)
    delegate.presentMonitorAlert(alert)
    XCTAssertEqual(delegate.pendingMonitorAlert, alert)
    XCTAssertFalse(try XCTUnwrap(delegate.overlay.toast).outlivesTeardown, "the question stays")
    delegate.clearHintSessionState()
    XCTAssertNil(delegate.pendingMonitorAlert)
    XCTAssertTrue(try XCTUnwrap(delegate.overlay.toast).outlivesTeardown, "then the alert shows")
  }

  func testWarningsAndErrorsStayUpLongEnoughToRead() {
    XCTAssertEqual(
      OverlayPanel.alertDurationMs(.standard, style: .warning),
      OverlayPanel.alertDurationMs(.standard, style: .error))
    XCTAssertTrue(OverlayPanel.AlertStyle.warning.outlivesTeardown)
  }
}

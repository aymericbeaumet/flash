import FlashCore
import XCTest

@testable import flash

final class ModuleRegistryTests: XCTestCase {
  // MARK: - ModuleDemand Archetypes

  func testSTTOnlyConfigDemandsOnlyDictation() {
    var config = Config()
    config.dictation.enabled = true
    config.mode.all.append(
      ModeMapping(key: "alt+<space>", action: .flashCommand(.dictate(.toggle))))
    config.prepareDerivedValues()

    let withoutPlugins = ModuleDemand.compute(from: config)
    XCTAssertEqual(withoutPlugins, [.dictation])

    // Even when bundled plugins exist on disk, an STT-only config keeps
    // hints, clipboard, status bar, monitors, and plugins strictly dormant.
    let withBundledPlugins = ModuleDemand.compute(
      from: config,
      installedPluginIDs: ["browsers", "defaults", "sysinfo", "terminals"])
    XCTAssertEqual(withBundledPlugins, [.dictation])

    // When dictation enhancement plugins are installed and enabled, `.plugins` wakes too.
    let withPolisherPlugin = ModuleDemand.compute(
      from: config,
      installedPluginIDs: ["polisher", "ollama", "sysinfo"])
    XCTAssertEqual(withPolisherPlugin, [.dictation, .plugins])

    // Turning off enhancement keeps `.plugins` dormant even when polisher/ollama are installed.
    config.dictation.enhance = false
    XCTAssertEqual(
      ModuleDemand.compute(from: config, installedPluginIDs: ["polisher", "ollama"]),
      [.dictation])
  }

  func testBareGridConfigDemandsOnlyHintsWithoutPlugins() {
    var config = Config()
    config.mode.all.append(
      ModeMapping(
        key: "cmd+shift+g",
        action: .flashCommand(.mouseGrid(.init(.click(.leftClick, modifiers: []))))))
    config.prepareDerivedValues()

    let modules = ModuleDemand.compute(
      from: config,
      installedPluginIDs: ["browsers", "defaults", "sysinfo", "terminals"])
    XCTAssertEqual(modules, [.hints])
  }

  func testHintsOnlyTargetConfigDemandsPluginsOnlyWhenHintPluginEnabled() {
    var config = Config()
    config.mode.all.append(
      ModeMapping(
        key: "cmd+shift+<space>",
        action: .flashCommand(.mouseTarget(.click(.leftClick, modifiers: [])))))
    config.prepareDerivedValues()

    XCTAssertEqual(ModuleDemand.compute(from: config, installedPluginIDs: []), [.hints])
    XCTAssertEqual(
      ModuleDemand.compute(from: config, installedPluginIDs: ["chromium", "sysinfo"]),
      [.hints])
    XCTAssertEqual(
      ModuleDemand.compute(from: config, installedPluginIDs: ["tmux", "sysinfo"]),
      [.hints, .plugins])
    XCTAssertEqual(
      ModuleDemand.compute(from: config, installedPluginIDs: ["wezterm", "sysinfo"]),
      [.hints, .plugins])
    XCTAssertEqual(
      ModuleDemand.compute(from: config, installedPluginIDs: ["kitty", "sysinfo"]),
      [.hints, .plugins])

    config.plugins.enabled = ["sysinfo"]
    XCTAssertEqual(
      ModuleDemand.compute(from: config, installedPluginIDs: ["tmux", "sysinfo"]),
      [.hints])
  }

  func testStatusBarOnlyConfigDemandsPluginsOnlyWhenSegmentsReferenceThem() {
    var config = Config()
    config.statusBar.enabled = true
    config.prepareDerivedValues()

    // Default template only uses `#{flash.mode}` and `#{flash.date}`.
    XCTAssertEqual(
      ModuleDemand.compute(from: config, installedPluginIDs: ["sysinfo", "terminals"]),
      [.statusBar])

    // Adding a plugin segment activates `.plugins`.
    config.statusBar.template = FlashStatusBarTemplate(
      template: "#{flash.sysinfo.cpu}")
    XCTAssertEqual(
      ModuleDemand.compute(from: config, installedPluginIDs: ["sysinfo", "terminals"]),
      [.statusBar, .plugins])

    // Omitting that plugin from [plugins] enabled keeps `.plugins` dormant.
    config.plugins.enabled = ["terminals"]
    XCTAssertEqual(
      ModuleDemand.compute(from: config, installedPluginIDs: ["sysinfo", "terminals"]),
      [.statusBar])
  }

  func testFlashlightOnlyConfigDemandsFlashlightClipboardAndPlugins() {
    var config = Config()
    config.mode.all.append(
      ModeMapping(
        key: "cmd+<space>",
        action: .flashCommand(.flashlight(query: nil, restoreMode: true))))
    config.prepareDerivedValues()

    XCTAssertEqual(
      ModuleDemand.compute(from: config),
      [.flashlight, .clipboard, .plugins])

    config.plugins.enabled = ["defaults"]
    XCTAssertEqual(
      ModuleDemand.compute(from: config),
      [.flashlight, .plugins])
  }

  func testWidgetsTilingAndCustomMonitorsDemandTargetedModules() {
    var tilingConfig = Config()
    tilingConfig.plugins.enabled = ["tiling"]
    tilingConfig.prepareDerivedValues()
    XCTAssertEqual(ModuleDemand.compute(from: tilingConfig), [.plugins])

    var widgetConfig = Config()
    widgetConfig.widgets["clock"] = Config.Widget(
      enabled: true, template: FlashStatusBarTemplate(template: "#{flash.date}"))
    widgetConfig.prepareDerivedValues()
    XCTAssertEqual(ModuleDemand.compute(from: widgetConfig), [.widgets])

    widgetConfig.widgets["cpu"] = Config.Widget(
      enabled: true, template: FlashStatusBarTemplate(template: "#{flash.sysinfo.cpu}"))
    XCTAssertEqual(ModuleDemand.compute(from: widgetConfig), [.widgets, .plugins])

    var monitorConfig = Config()
    monitorConfig.monitors["custom_disk"] = Config.Monitor(
      value: "#{flash.date}", warning: 80)
    monitorConfig.prepareDerivedValues()
    XCTAssertEqual(ModuleDemand.compute(from: monitorConfig), [.monitors, .plugins])
  }

  func testPowerUserConfigDemandsEveryModule() {
    var config = Config()
    config.mode.all.append(
      ModeMapping(key: "cmd+ctrl+[", action: .flashCommand(.normalMode)))
    config.dictation.enabled = true
    config.statusBar.enabled = true
    config.widgets["clock"] = Config.Widget(
      enabled: true, template: FlashStatusBarTemplate(template: "#{flash.date}"))
    config.prepareDerivedValues()

    XCTAssertEqual(ModuleDemand.compute(from: config), Set(FlashModuleID.allCases))
  }

  // MARK: - ModuleRegistry Lifecycle & On-Demand Wake

  func testReconcileActivatesReconfiguresAndDeactivatesCleanly() {
    let registry = ModuleRegistry(installedPluginIDs: { ["terminals", "sysinfo"] })
    var events: [String] = []
    for id in FlashModuleID.allCases {
      registry.register(
        id,
        activate: { _ in events.append("activate:\(id.rawValue)") },
        reconfigure: { _ in events.append("reconfigure:\(id.rawValue)") },
        deactivate: { events.append("deactivate:\(id.rawValue)") })
    }

    // 1. Start in STT-only mode.
    var sttConfig = Config()
    sttConfig.dictation.enabled = true
    sttConfig.prepareDerivedValues()
    let sttReport = registry.reconcile(with: sttConfig, reason: "launch")
    XCTAssertEqual(sttReport.active, ["dictation"])
    XCTAssertEqual(sttReport.dormant.count, FlashModuleID.allCases.count - 1)
    XCTAssertEqual(events, ["activate:dictation"])

    // 2. Reload with dictation still enabled → reconfigure only (not activate).
    events.removeAll()
    sttConfig.dictation.enhance = false
    _ = registry.reconcile(with: sttConfig, reason: "watch")
    XCTAssertEqual(events, ["reconfigure:dictation"])

    // 3. Reload switching to StatusBar-only → deactivates dictation, activates status_bar.
    events.removeAll()
    var barConfig = Config()
    barConfig.statusBar.enabled = true
    barConfig.prepareDerivedValues()
    let barReport = registry.reconcile(with: barConfig, reason: "watch")
    XCTAssertEqual(barReport.active, ["status_bar"])
    XCTAssertFalse(registry.isActive(.dictation))
    XCTAssertTrue(registry.isActive(.statusBar))
    XCTAssertEqual(events, ["deactivate:dictation", "activate:status_bar"])
  }

  func testEnsureActiveWakesDormantModulesForCLICommandsAndPinsAcrossReloads() {
    let registry = ModuleRegistry()
    var activated: [FlashModuleID] = []
    var deactivated: [FlashModuleID] = []
    for id in FlashModuleID.allCases {
      registry.register(
        id,
        activate: { _ in activated.append(id) },
        deactivate: { deactivated.append(id) })
    }

    var sttConfig = Config()
    sttConfig.dictation.enabled = true
    sttConfig.prepareDerivedValues()
    _ = registry.reconcile(with: sttConfig, reason: "launch")
    activated.removeAll()

    // On-demand CLI `flash mouse target` wakes `.hints` synchronously.
    let wokenHints = registry.ensureActive(
      for: .mouseTarget(.click(.leftClick, modifiers: [])))
    XCTAssertEqual(wokenHints, [.hints])
    XCTAssertTrue(registry.isActive(.hints))
    XCTAssertEqual(activated, [.hints])

    // Second invocation is an idempotent no-op.
    XCTAssertTrue(
      registry.ensureActive(for: .mouseTarget(.click(.leftClick, modifiers: []))).isEmpty)

    // Subsequent unrelated config reload keeps the on-demand-pinned `.hints` active.
    _ = registry.reconcile(with: sttConfig, reason: "watch")
    XCTAssertTrue(registry.isActive(.hints))
    XCTAssertTrue(deactivated.isEmpty)

    // Other CLI commands wake their respective dormant modules.
    XCTAssertEqual(
      registry.ensureActive(for: .flashlight(query: nil, restoreMode: false)), [.flashlight])
    XCTAssertEqual(
      registry.ensureActive(
        for: .pluginCommand(command: "caffeinate", subcommand: "toggle", args: [])),
      [.plugins])
    XCTAssertEqual(
      registry.ensureActive(for: .clipboardHistory(action: "show", id: nil, offset: 0)),
      [.clipboard])
    XCTAssertEqual(registry.ensureActive(for: .popupRestart(name: nil)), [.statusBar])
    XCTAssertEqual(registry.ensureActive(for: .showMonitors), [.monitors])
  }

  // MARK: - Observability (FlashStatusReport & Doctor)

  func testStatusReportAndDoctorExposeActiveAndDormantModules() throws {
    let delegate = AppDelegate()
    var sttConfig = Config()
    sttConfig.dictation.enabled = true
    sttConfig.dictation.enhance = false
    sttConfig.prepareDerivedValues()
    _ = delegate.moduleRegistry.reconcile(with: sttConfig, reason: "test")

    let report = delegate.statusReport()
    XCTAssertEqual(report.activeModules, ["dictation"])
    XCTAssertEqual(report.dormantModules.count, FlashModuleID.allCases.count - 1)
    XCTAssertTrue(report.dormantModules.contains("hints"))
    XCTAssertTrue(report.dormantModules.contains("clipboard"))
    XCTAssertTrue(report.dormantModules.contains("plugins"))

    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: report.data) as? [String: Any])
    XCTAssertEqual(json["active_modules"] as? [String], ["dictation"])
    XCTAssertEqual(json["dormant_modules"] as? [String], report.dormantModules)

    let doctorCheck = Doctor.modulesCheck(delegate.moduleRegistry.report())
    XCTAssertEqual(doctorCheck.id, "modules")
    XCTAssertEqual(doctorCheck.status, .ok)
    XCTAssertEqual(doctorCheck.summary, "1 active, \(FlashModuleID.allCases.count - 1) dormant")
    XCTAssertEqual(doctorCheck.details.first, "active: dictation")
  }
}

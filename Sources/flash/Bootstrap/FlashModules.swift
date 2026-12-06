import FlashCore
import Foundation

/// Composable runtime subsystems that Flash activates only when demanded by the
/// active configuration or woken on demand by a CLI / AppleEvent command.
enum FlashModuleID: String, CaseIterable, Hashable, Codable, Sendable {
  case hints
  case normalMode = "normal_mode"
  case dictation
  case statusBar = "status_bar"
  case widgets
  case flashlight
  case clipboard
  case plugins
  case monitors

  /// Runtime modules required to execute `command` on demand (e.g. when a CLI
  /// or AppleEvent invocation arrives while a module is dormant at startup).
  static func demanded(by command: URLCommand) -> Set<FlashModuleID> {
    switch command {
    case .confirm(let request):
      return demanded(by: request.command)
    case .mouseTarget, .mouseText, .mouseTargetScreen, .mouseTargetSystem, .mouseTargetOCR,
      .mouseGrid, .mouseScreens, .mouseStep, .mouseJump, .mouseNudge,
      .mouseRepeat, .mousePointer, .mouseButton, .holdMode,
      .scrollTarget, .focusInput:
      return [.hints]
    case .normalMode, .layerMode, .visualMode, .visualReselect:
      return [.normalMode, .hints]
    case .dictate:
      return [.dictation]
    case .popupRestart, .popupQuit, .terminalMode, .statusPush, .statusRefresh:
      return [.statusBar]
    case .flashlight, .commandMode, .enterCommand, .menuChoose:
      return [.flashlight]
    case .clipboardHistory, .clipboardRestore, .clipboardCapture, .clipboardClear:
      return [.clipboard, .plugins]
    case .pluginCommand, .showPlugins, .reloadPlugins, .loadPlugin, .unloadPlugin,
      .enablePlugin, .disablePlugin, .metricRecord:
      return [.plugins]
    case .showMonitors:
      return [.monitors]
    default:
      return []
    }
  }
}

/// Sorted snapshot of active vs dormant runtime modules for `flash resident status`
/// and `flash resident doctor`.
struct ModuleStatusReport: Equatable, Codable, Sendable {
  var active: [String]
  var dormant: [String]
}

/// Pure, exhaustive demand solver mapping a resolved `Config` (and the set of
/// installed plugin identifiers) to the exact subset of `FlashModuleID`s that
/// should be active at runtime.
struct ModuleDemand: Equatable, Sendable {
  /// Plugin identifiers known to contribute hint discovery providers.
  static let hintPluginIDs: Set<String> = ["tmux", "wezterm", "kitty"]
  /// Plugin identifiers contributing dictation transcript enhancement.
  static let dictationPluginIDs: Set<String> = ["polisher", "ollama"]

  var modules: Set<FlashModuleID>

  static func compute(
    from config: Config,
    installedPluginIDs: Set<String> = []
  ) -> Set<FlashModuleID> {
    var demanded: Set<FlashModuleID> = []

    // 1. Mappings reachable even when NORMAL mode is disabled.
    var baseMappings: [ModeMapping] = config.mode.all + config.mode.insert
    for app in config.mode.appMappings.values {
      baseMappings.append(contentsOf: app.all)
      baseMappings.append(contentsOf: app.insert)
    }
    if config.statusBar.enabled {
      for case .command(let action) in config.statusBar.clickActions.values {
        baseMappings.append(ModeMapping(key: "", action: action))
      }
    }

    var visitedLayers: Set<String> = []
    var pendingLayers: [String] = baseMappings.compactMap { layerName(in: $0.action) }
    while let name = pendingLayers.popLast() {
      guard visitedLayers.insert(name).inserted, let layer = config.mode.layers[name] else {
        continue
      }
      baseMappings.append(contentsOf: layer.mappings)
      for mapping in layer.mappings {
        if let nested = layerName(in: mapping.action) {
          pendingLayers.append(nested)
        }
      }
    }

    let baseCommands = baseMappings.compactMap { unwrapCommand($0.action) }

    // 2. `.normalMode`: enabled when an all-mode normal/leave binding exists,
    // custom layers are declared, or a reachable mapping enters NORMAL/layer/VISUAL.
    let normalModeActive =
      config.mode.containsAdvancedModeMapping
      || !config.mode.layers.isEmpty
      || baseCommands.contains(where: isNormalModeTrigger)
    if normalModeActive {
      demanded.insert(.normalMode)
    }

    // 3. Full reachable command set. Only include `[mode.normal]` / `[mode.hyper]` /
    // etc. when NORMAL mode is active, and only include `[mode.terminal]` when a
    // popup/terminal surface is actually reachable.
    var reachableCommands = baseCommands
    if normalModeActive {
      var normalMappings: [ModeMapping] =
        config.mode.normal + config.mode.hyper + config.mode.hold + config.mode.text
        + config.mode.visual + config.mode.command + config.mode.layerMappingEntries
      for app in config.mode.appMappings.values {
        normalMappings.append(contentsOf: app.normal)
        normalMappings.append(contentsOf: app.hyper)
        normalMappings.append(contentsOf: app.hold)
        normalMappings.append(contentsOf: app.text)
        normalMappings.append(contentsOf: app.visual)
        normalMappings.append(contentsOf: app.command)
      }
      reachableCommands.append(contentsOf: normalMappings.compactMap { unwrapCommand($0.action) })
    }

    let hasTerminalPopupTrigger =
      config.statusBar.enabled
      || reachableCommands.contains {
        if case .terminalMode = $0 { return true }
        return false
      }
    if hasTerminalPopupTrigger {
      var terminalMappings = config.mode.terminal
      for app in config.mode.appMappings.values {
        terminalMappings.append(contentsOf: app.terminal)
      }
      reachableCommands.append(
        contentsOf: terminalMappings.compactMap { unwrapCommand($0.action) })
    }

    // 4. `.dictation`
    if config.dictation.enabled || reachableCommands.contains(where: isDictationCommand) {
      demanded.insert(.dictation)
    }

    // 5. `.statusBar`
    let hasCustomPopups =
      !config.popups.isEmpty
      && (config.popups != Config.defaultPopups
        || config.valueSources.keys.contains { $0.hasPrefix("popup.") })
    let statusBarActive =
      config.statusBar.enabled
      || hasCustomPopups
      || reachableCommands.contains(where: isStatusBarOrPopupCommand)
    if statusBarActive {
      demanded.insert(.statusBar)
    }

    // 6. `.widgets`
    let widgetsActive = !config.enabledWidgets.isEmpty
    if widgetsActive {
      demanded.insert(.widgets)
    }

    // 7. `.monitors`: explicit user-authored/customized monitors, or default
    // monitors while NORMAL mode is active, or an explicit `monitors show` mapping.
    let hasExplicitEnabledMonitor = config.enabledMonitors.contains { name, monitor in
      Config.defaultMonitors[name] != monitor
        || config.valueSources.keys.contains { $0.hasPrefix("monitors.\(name).") }
    }
    let monitorsActive =
      hasExplicitEnabledMonitor
      || (normalModeActive && !config.enabledMonitors.isEmpty)
      || reachableCommands.contains(where: isMonitorsCommand)
    if monitorsActive {
      demanded.insert(.monitors)
    }

    // 9. `.hints`
    let hasTargetHintCommand = reachableCommands.contains(where: isTargetHintCommand)
    let hasAnyHintCommand = reachableCommands.contains(where: isAnyHintCommand)
    let hintsActive = normalModeActive || hasAnyHintCommand
    if hintsActive {
      demanded.insert(.hints)
    }

    // 10. `.flashlight`
    let flashlightActive =
      normalModeActive || reachableCommands.contains(where: isFlashlightCommand)
    if flashlightActive {
      demanded.insert(.flashlight)
    }

    // 11. `.clipboard`
    if config.plugins.isOfficialPluginEnabled("clipboard")
      && (flashlightActive || reachableCommands.contains(where: isClipboardCommand))
    {
      demanded.insert(.clipboard)
    }

    // 12. `.plugins`: active only when an active module, template, monitor,
    // third-party declaration, or reachable mapping actually needs plugins.
    let availablePlugins = installedPluginIDs.filter { config.plugins.isOfficialPluginEnabled($0) }
    let hasEnabledPluginsOrUnspecified =
      installedPluginIDs.isEmpty
      ? (config.plugins.enabled.map { !$0.isEmpty } ?? true) : !availablePlugins.isEmpty

    var pluginsActive =
      !config.plugins.thirdParty.isEmpty
      || reachableCommands.contains(where: isPluginCommand)
      || (config.telemetry.receiver.enabled
        && config.plugins.isOfficialPluginEnabled("telemetry"))
      || config.plugins.enabled?.contains("tiling") == true
      || (monitorsActive && config.plugins.isOfficialPluginEnabled("monitors"))
      || (!config.startup.run.isEmpty && config.plugins.isOfficialPluginEnabled("startup"))

    if !pluginsActive, normalModeActive || flashlightActive, hasEnabledPluginsOrUnspecified {
      pluginsActive = true
    }

    if !pluginsActive, demanded.contains(.clipboard) {
      pluginsActive = true
    }

    if !pluginsActive, demanded.contains(.dictation), config.dictation.enhance {
      let enabledDictationPlugins = availablePlugins.intersection(Self.dictationPluginIDs)
      if !enabledDictationPlugins.isEmpty {
        pluginsActive = true
      }
    }

    if !pluginsActive, hintsActive, hasTargetHintCommand {
      let enabledHintPlugins = availablePlugins.intersection(Self.hintPluginIDs)
      if !enabledHintPlugins.isEmpty {
        pluginsActive = true
      }
    }

    if !pluginsActive, statusBarActive {
      var templates: [FlashStatusBarTemplate] = Array(config.textPopups.values)
      if config.statusBar.enabled {
        templates.append(config.statusBar.template)
      }
      if templatesReferenceActivePlugins(templates, plugins: config.plugins) {
        pluginsActive = true
      }
    }

    if !pluginsActive, widgetsActive {
      let widgetTemplates = config.enabledWidgets.values.map(\.template)
      if templatesReferenceActivePlugins(widgetTemplates, plugins: config.plugins) {
        pluginsActive = true
      }
    }

    if !pluginsActive, monitorsActive {
      let monitorTemplates = config.monitorWatchSpecs.values.flatMap(\.templates)
      let hasPluginEventMonitor = config.eventMonitorWatches.values.contains { watch in
        watch.patterns.contains { !$0.raw.hasPrefix("core:") }
      }
      if hasPluginEventMonitor
        || templatesReferenceActivePlugins(monitorTemplates, plugins: config.plugins)
      {
        pluginsActive = true
      }
    }

    if pluginsActive {
      demanded.insert(.plugins)
    }

    return demanded
  }

  private static func unwrapCommand(_ action: MappingCommand) -> URLCommand? {
    guard case .flashCommand(let command) = action else { return nil }
    return unwrapConfirm(command)
  }

  private static func unwrapConfirm(_ command: URLCommand) -> URLCommand {
    if case .confirm(let request) = command {
      return unwrapConfirm(request.command)
    }
    return command
  }

  private static func layerName(in action: MappingCommand) -> String? {
    guard let command = unwrapCommand(action) else { return nil }
    if case .layerMode(let name) = command { return name }
    return nil
  }

  private static func isNormalModeTrigger(_ command: URLCommand) -> Bool {
    switch command {
    case .normalMode, .layerMode, .visualMode, .visualReselect:
      return true
    default:
      return false
    }
  }

  private static func isDictationCommand(_ command: URLCommand) -> Bool {
    if case .dictate = command { return true }
    return false
  }

  private static func isStatusBarOrPopupCommand(_ command: URLCommand) -> Bool {
    switch command {
    case .popupRestart, .popupQuit, .terminalMode, .statusPush, .statusRefresh:
      return true
    default:
      return false
    }
  }

  private static func isMonitorsCommand(_ command: URLCommand) -> Bool {
    if case .showMonitors = command { return true }
    return false
  }

  private static func isTargetHintCommand(_ command: URLCommand) -> Bool {
    switch command {
    case .mouseTarget, .mouseText, .mouseTargetScreen, .mouseTargetSystem, .mouseTargetOCR:
      return true
    default:
      return false
    }
  }

  private static func isAnyHintCommand(_ command: URLCommand) -> Bool {
    if isTargetHintCommand(command) { return true }
    switch command {
    case .mouseGrid, .mouseScreens, .mouseStep, .mouseJump, .mouseNudge, .mouseMove,
      .mouseRepeat, .mousePointer, .mouseButton,
      .scrollTarget, .focusInput:
      return true
    default:
      return false
    }
  }

  private static func isFlashlightCommand(_ command: URLCommand) -> Bool {
    switch command {
    case .flashlight, .commandMode, .enterCommand, .menuChoose:
      return true
    default:
      return false
    }
  }

  private static func isClipboardCommand(_ command: URLCommand) -> Bool {
    switch command {
    case .clipboardHistory, .clipboardRestore, .clipboardCapture, .clipboardClear,
      .yankSelection, .paste:
      return true
    default:
      return false
    }
  }

  private static func isPluginCommand(_ command: URLCommand) -> Bool {
    switch command {
    case .pluginCommand, .showPlugins, .reloadPlugins, .loadPlugin, .unloadPlugin,
      .enablePlugin, .disablePlugin, .metricRecord:
      return true
    default:
      return false
    }
  }

  private static func templatesReferenceActivePlugins(
    _ templates: [FlashStatusBarTemplate],
    plugins: Config.Plugins
  ) -> Bool {
    for template in templates {
      for variable in template.variables {
        guard case .plugin(let source) = variable.source else { continue }
        switch source {
        case .statusSegment(let pluginID, _):
          if plugins.isOfficialPluginEnabled(pluginID) { return true }
        case .loadedCount, .readyCount, .errorCount, .errors, .spawnMs, .spawnID:
          return true
        }
      }
      for token in template.program.dependencies.values {
        if token.hasPrefix("flash.plugins.") { return true }
        if TelemetryQuery.isTelemetryKey(token) && plugins.isOfficialPluginEnabled("telemetry") {
          return true
        }
        if let parsed = FlashStatusBarTemplateEngine.pluginSegment(for: token) {
          if plugins.isOfficialPluginEnabled(parsed.pluginID) { return true }
        }
      }
    }
    return false
  }
}

/// Main-thread lifecycle coordinator for Flash's composable runtime modules.
/// Reconciles active/dormant modules against config reloads and wakes dormant
/// modules synchronously on first CLI/AppleEvent demand.
final class ModuleRegistry {
  struct Lifecycle {
    var activate: (Config) -> Void
    var reconfigure: (Config) -> Void
    var deactivate: () -> Void
  }

  private(set) var active: Set<FlashModuleID> = []
  private(set) var onDemandActivated: Set<FlashModuleID> = []
  private(set) var latestConfig: Config = .default

  var dormant: Set<FlashModuleID> {
    Set(FlashModuleID.allCases).subtracting(active)
  }

  private let installedPluginIDsProvider: () -> Set<String>
  private var lifecycles: [FlashModuleID: Lifecycle] = [:]

  init(installedPluginIDs: @escaping () -> Set<String> = { [] }) {
    self.installedPluginIDsProvider = installedPluginIDs
  }

  func register(
    _ id: FlashModuleID,
    activate: @escaping (Config) -> Void,
    reconfigure: @escaping (Config) -> Void = { _ in },
    deactivate: @escaping () -> Void = {}
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    lifecycles[id] = Lifecycle(
      activate: activate, reconfigure: reconfigure, deactivate: deactivate)
  }

  func isActive(_ id: FlashModuleID) -> Bool {
    active.contains(id)
  }

  func report() -> ModuleStatusReport {
    ModuleStatusReport(
      active: active.map(\.rawValue).sorted(),
      dormant: dormant.map(\.rawValue).sorted())
  }

  /// Reconcile active runtime modules against `config`:
  /// - Deactivates modules no longer demanded (and not on-demand-pinned)
  /// - Reconfigures modules that remain active
  /// - Activates newly demanded modules
  @discardableResult
  func reconcile(with config: Config, reason: String = "config") -> ModuleStatusReport {
    dispatchPrecondition(condition: .onQueue(.main))
    latestConfig = config
    let demanded = ModuleDemand.compute(
      from: config, installedPluginIDs: installedPluginIDsProvider())
    let target = demanded.union(onDemandActivated)

    let toDeactivate = active.subtracting(target).sorted { $0.rawValue < $1.rawValue }
    let toReconfigure = active.intersection(target).sorted { $0.rawValue < $1.rawValue }
    let toActivate = target.subtracting(active).sorted { $0.rawValue < $1.rawValue }

    for id in toDeactivate {
      active.remove(id)
      lifecycles[id]?.deactivate()
    }
    for id in toReconfigure {
      lifecycles[id]?.reconfigure(config)
    }
    for id in toActivate {
      active.insert(id)
      lifecycles[id]?.activate(config)
    }

    let snapshot = report()
    let activeList = snapshot.active.isEmpty ? "none" : snapshot.active.joined(separator: ",")
    let dormantList = snapshot.dormant.isEmpty ? "none" : snapshot.dormant.joined(separator: ",")
    FlashLog.info(
      "[modules] reconcile active=\(activeList) dormant=\(dormantList)",
      fields: ["reason": reason, "active": activeList, "dormant": dormantList])
    return snapshot
  }

  /// Synchronously wake a dormant module on first runtime use so CLI and
  /// AppleEvent commands never hit a dead end.
  @discardableResult
  func ensureActive(_ id: FlashModuleID, reason: String = "on_demand") -> Bool {
    dispatchPrecondition(condition: .onQueue(.main))
    onDemandActivated.insert(id)
    guard !active.contains(id) else { return false }
    active.insert(id)
    lifecycles[id]?.activate(latestConfig)
    FlashLog.info(
      "[modules] wake module=\(id.rawValue) reason=\(reason)",
      fields: ["module": id.rawValue, "reason": reason])
    return true
  }

  /// Synchronously wake every dormant module required by `command`.
  @discardableResult
  func ensureActive(for command: URLCommand) -> Set<FlashModuleID> {
    let required = FlashModuleID.demanded(by: command).sorted { $0.rawValue < $1.rawValue }
    var woken: Set<FlashModuleID> = []
    for id in required {
      if ensureActive(id, reason: "command:\(command.diagnosticDescription)") {
        woken.insert(id)
      }
    }
    return woken
  }

  func clearOnDemandPin(_ id: FlashModuleID) {
    dispatchPrecondition(condition: .onQueue(.main))
    onDemandActivated.remove(id)
  }
}

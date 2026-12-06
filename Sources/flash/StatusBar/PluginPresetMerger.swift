import Foundation

/// Merges plugin-declared `status_modules`, `popups`, `widgets`, and `monitors`
/// presets as first-class defaults underneath user `flash.toml` overrides.
enum PluginPresetMerger {
  struct Presets: Equatable {
    var statusModules: [String: String] = [:]
    var popups: [String: PluginPopupPreset] = [:]
    var widgets: [String: PluginWidgetPreset] = [:]
    var monitors: [String: PluginMonitorPreset] = [:]

    var isEmpty: Bool {
      statusModules.isEmpty && popups.isEmpty && widgets.isEmpty && monitors.isEmpty
    }
  }

  /// Collects all presets from `manifests` under deterministic `<plugin_id>.<name>`
  /// keys (already validated conflict-free by `NamespaceLedger`).
  static func collect(from manifests: [PluginManifest]) -> Presets {
    var out = Presets()
    for manifest in manifests.sorted(by: { $0.id < $1.id }) {
      for (name, template) in manifest.statusModules {
        out.statusModules["\(manifest.id).\(name)"] = template
      }
      for (name, popup) in manifest.popups {
        out.popups["\(manifest.id).\(name)"] = popup
      }
      for (name, widget) in manifest.widgets {
        out.widgets["\(manifest.id).\(name)"] = widget
      }
      for (name, monitor) in manifest.monitors {
        out.monitors["\(manifest.id).\(name)"] = monitor
      }
    }
    return out
  }

  /// Returns a copy of `config` enriched with plugin presets where the user has
  /// not declared an overriding entry of the same name.
  ///
  /// - Plugin `popups` are on-demand and become immediately invocable unless
  ///   overridden by `[popup."<id>.<name>"]`.
  /// - Plugin `widgets` default to `enabled = false` so a plugin never paints
  ///   onto the user's desktop uninvited; if the user enables
  ///   `[widgets."<id>.<name>"]` without supplying `template`, it inherits the
  ///   preset's template and geometry defaults.
  /// - Plugin `monitors` default to `enabled = true` unless the user overrides
  ///   or disables `[monitors."<id>.<name>"]`.
  static func merge(config: Config, presets: Presets) -> Config {
    guard !presets.isEmpty else { return config }
    var merged = config
    let modules = StatusModuleExpander.lookupTable(
      userModules: merged.statusBar.modules, pluginModules: presets.statusModules)

    for (key, preset) in presets.popups where merged.popups[key] == nil {
      if let popup = convertPopup(preset, key: key, modules: modules) {
        merged.popups[key] = popup
      }
    }

    var filledWidgetKeys: Set<String> = []
    for (key, preset) in presets.widgets {
      let base = convertWidget(preset, key: key, modules: modules)
      if var existing = merged.widgets[key] {
        if existing.template.template.isEmpty {
          existing.template = base.template
          if existing.columns == 0 { existing.columns = base.columns }
          merged.widgets[key] = existing
          filledWidgetKeys.insert(key)
        }
      } else {
        merged.widgets[key] = base
      }
    }

    for (key, preset) in presets.monitors where merged.monitors[key] == nil {
      if let monitor = convertMonitor(preset, modules: modules) {
        merged.monitors[key] = monitor
      }
    }

    if !filledWidgetKeys.isEmpty || !presets.statusModules.isEmpty {
      merged.diagnostics.removeAll { diag in
        if filledWidgetKeys.contains(where: { diag.message == "widgets.\($0).template is required" }
        ) {
          return true
        }
        if presets.statusModules.keys.contains(where: {
          diag.message.contains("references undefined status module \($0)")
        }) {
          return true
        }
        return false
      }
    }

    if !presets.statusModules.isEmpty {
      ConfigLoader.applyStatusBarTemplates(into: &merged, pluginModules: presets.statusModules)
    }

    return merged
  }

  private static func convertPopup(
    _ preset: PluginPopupPreset, key: String, modules: [String: String]
  ) -> Config.Popup? {
    if let rawText = preset.text, preset.command == nil {
      let expanded = StatusModuleExpander.expand(rawText, modules: modules).text
      return .text(
        FlashStatusBarTemplate(template: expanded, origin: StatusFormatOrigin("popup.\(key).text")))
    }
    if let command = preset.command, !command.isEmpty, preset.text == nil {
      var terminal = Config.Terminal(command: command)
      if let size = preset.size, size.count == 2, size[0] > 0, size[1] > 0 {
        terminal.size = Config.PopupSize(columns: .cells(size[0]), rows: .cells(size[1]))
      }
      if preset.persistent == true {
        terminal.lifecycle = .persistent
        terminal.pauseHidden = preset.pauseHidden ?? false
      }
      return .terminal(terminal)
    }
    return nil
  }

  private static func convertWidget(
    _ preset: PluginWidgetPreset, key: String, modules: [String: String]
  ) -> Config.Widget {
    var widget = Config.Widget()
    // Presets never paint onto the desktop until explicitly opted into by config.
    widget.enabled = false
    let joined = preset.lines.joined(separator: "\n")
    let expanded = StatusModuleExpander.expand(joined, modules: modules).text
    widget.template = FlashStatusBarTemplate(
      template: expanded, origin: StatusFormatOrigin("widgets.\(key).template"))
    if let rawAnchor = preset.anchor, let anchor = Config.Widget.Anchor(rawValue: rawAnchor) {
      widget.anchor = anchor
    }
    if let width = preset.width, width > 0 {
      widget.columns = width
    }
    if let fontSize = preset.fontSize, fontSize > 0 {
      widget.fontSize = fontSize
    }
    return widget
  }

  private static func convertMonitor(
    _ preset: PluginMonitorPreset, modules: [String: String]
  ) -> Config.Monitor? {
    var monitor = Config.Monitor()
    if let rawEvent = preset.event, !rawEvent.trimmed.isEmpty {
      monitor.event = [rawEvent.trimmed]
    } else if let rawValue = preset.value, !rawValue.trimmed.isEmpty {
      monitor.value = StatusModuleExpander.expand(rawValue, modules: modules).text
    } else {
      return nil
    }
    if let msg = preset.message {
      monitor.message = StatusModuleExpander.expand(msg, modules: modules).text
    }
    if let detail = preset.detail {
      monitor.detail = StatusModuleExpander.expand(detail, modules: modules).text
    }
    if let above = preset.above {
      monitor.warning = above
      monitor.direction = .above
    } else if let below = preset.below {
      monitor.warning = below
      monitor.direction = .below
    }
    if let interval = preset.interval, interval > 0 {
      monitor.intervalSeconds = Double(interval)
    }
    if let notify = preset.notify { monitor.notify = notify }
    if let alert = preset.alert { monitor.alert = alert }
    return monitor
  }
}

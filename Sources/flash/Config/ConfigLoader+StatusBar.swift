import FlashCore
import Foundation
import TOMLKit

/// `[statusbar]`: its format, sources and templates.
extension ConfigLoader {
  static func applyStatusBar(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, sourceURL: URL?,
    into config: inout Config
  ) {
    guard let table else { return }
    applyFields(
      statusBarScalarFields, from: table, path: ["statusbar"], locations: locations, into: &config,
      section: \.statusBar)
    applyStatusBarSources(table, locations: locations, sourceURL: sourceURL, into: &config)
    if let modules = sectionTable(
      table["modules"], name: "statusbar.modules", locations: locations, into: &config)
    {
      for (name, value) in modules {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let location = locations.location(for: ["statusbar", "modules", name])
        guard NamespaceLedger.isValidPresetKey(trimmedName) else {
          config.addDiagnostic(
            "statusbar.modules.\(name) module name must be lowercase [a-z0-9_-]",
            location: location)
          continue
        }
        guard let template = value.string, !template.utf8.contains(0) else {
          config.addDiagnostic(
            "statusbar.modules.\(trimmedName) must be a status format string",
            location: location)
          continue
        }
        config.statusBar.modules[trimmedName] = template
        config.recordLocation(path: "statusbar.modules.\(trimmedName)", location: location)
      }
    }
    if let click = sectionTable(
      table["click"], name: "statusbar.click", locations: locations, into: &config)
    {
      for (name, value) in click {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let location = locations.location(for: ["statusbar", "click", name])
        guard !trimmedName.isEmpty else { continue }
        if let url = value.string {
          if URLParsing.url(url) != nil, !url.isEmpty {
            config.statusBar.clickActions[trimmedName] = .url(url)
            config.recordLocation(path: "statusbar.click.\(trimmedName)", location: location)
          } else {
            config.addDiagnostic(
              "statusbar.click.\(name) must be a valid URL or a [\"flash\", \"<topic>\", \"<action>\", …] action array",
              location: location)
          }
        } else if let action = parseMappingCommandValue(value, sourceURL: sourceURL) {
          config.statusBar.clickActions[trimmedName] = .command(action)
          config.recordLocation(path: "statusbar.click.\(trimmedName)", location: location)
        } else {
          config.addDiagnostic(
            "statusbar.click.\(name) must be a URL string or a [\"flash\", \"<topic>\", \"<action>\", …] action array",
            location: location)
        }
      }
    }
  }

  private static func statusProcessInteger(
    _ table: TOMLTable, key: String, fallback: Int, range: ClosedRange<Int>,
    path: String, location: ConfigLocation?, into config: inout Config
  ) -> Int? {
    guard let value = table[key] else { return fallback }
    guard let integer = value.int ?? value.double.flatMap({ Int(exactly: $0) }),
      range.contains(integer)
    else {
      config.addDiagnostic(
        "\(path).\(key) must be an integer between \(range.lowerBound) and \(range.upperBound)",
        location: location)
      return nil
    }
    return integer
  }

  static func parseStatusProcess(
    _ table: TOMLTable, path: String, sourceURL: URL?, allowedKeys: Set<String>,
    directoryKey: String = "working_directory", location: ConfigLocation?, into config: inout Config
  ) -> (command: [String], workingDirectory: String?, environment: [String: String])? {
    func invalid(_ message: String) {
      config.addDiagnostic("\(path) \(message)", location: location)
    }
    if let key = table.keys.sorted().first(where: { !allowedKeys.contains($0) }) {
      invalid("contains unknown key \"\(key)\"")
      return nil
    }
    guard let values = table["command"]?.array, !values.isEmpty,
      values.allSatisfy({ $0.string != nil }), let head = values.first?.string, !head.isEmpty
    else {
      invalid("command must be a nonempty array of strings")
      return nil
    }
    let command =
      [head.hasPrefix("$") ? head : resolveCommandArgument(head, sourceURL: sourceURL)]
      + values.dropFirst().compactMap(\.string)
    guard command.allSatisfy({ !$0.utf8.contains(0) }) else {
      invalid("command must not contain NUL bytes")
      return nil
    }
    var directory: String?
    if let value = table[directoryKey] {
      guard let raw = value.string, !raw.isEmpty, !raw.utf8.contains(0) else {
        invalid("\(directoryKey) must be a nonempty path string")
        return nil
      }
      directory =
        raw.hasPrefix("$")
        ? raw
        : resolveCommandArgument(
          raw.hasPrefix("/") || raw.hasPrefix("~") ? raw : "./" + raw, sourceURL: sourceURL)
    }
    var environment: [String: String] = [:]
    if let value = table["env"] {
      guard let entries = value.table else {
        invalid("env must be a table of strings")
        return nil
      }
      for (key, entry) in entries {
        guard !key.isEmpty, !key.contains("="), !key.utf8.contains(0),
          let string = entry.string, !string.utf8.contains(0)
        else {
          invalid("env must have valid environment names and string values")
          return nil
        }
        environment[key] = string
      }
    }
    return (command, directory, environment)
  }

  private static func applyStatusBarSources(
    _ table: TOMLTable, locations: ConfigSourceLocationIndex, sourceURL: URL?,
    into config: inout Config
  ) {
    guard
      let sources = sectionTable(
        table["sources"], name: "statusbar.sources", locations: locations, into: &config)
    else { return }
    for (name, value) in sources {
      let path = "statusbar.sources.\(name)"
      let location = locations.location(for: ["statusbar", "sources", name])
      guard let definition = value.table else {
        config.addDiagnostic("\(path) must be a table with command argv", location: location)
        continue
      }
      if definition["command"] == nil {
        if let key = definition.keys.sorted().first(where: { !pushedStatusSourceKeys.contains($0) })
        {
          config.addDiagnostic(
            "\(path).\(key) needs a command; a source without one is set by `status set`",
            location: location)
          continue
        }
      }
      guard
        let parsed = definition["command"] == nil
          ? (command: [String](), workingDirectory: String?.none, environment: [String: String]())
          : parseStatusProcess(
            definition, path: path, sourceURL: sourceURL, allowedKeys: statusSourceKeys,
            location: location, into: &config),
        let interval = statusProcessInteger(
          definition, key: "interval", fallback: Int(config.statusBar.refreshIntervalSeconds),
          range: 0...86400, path: path, location: location, into: &config),
        let history = statusProcessInteger(
          definition, key: "history", fallback: 0, range: 2...512, path: path, location: location,
          into: &config)
      else { continue }
      if definition["history"] != nil, definition["cycle_interval"] != nil {
        config.addDiagnostic(
          "\(path) history keeps numeric samples and cannot combine with cycle_interval",
          location: location)
        continue
      }
      var output = FlashStatusBarSourceOutput.text
      if let raw = definition["output"] {
        let names = FlashStatusBarSourceOutput.allCases.map { "\"\($0.rawValue)\"" }
        guard let name = raw.string, let parsed = FlashStatusBarSourceOutput(rawValue: name) else {
          config.addDiagnostic(
            "\(path).output must be one of \(names.joined(separator: ", "))", location: location)
          continue
        }
        output = parsed
      }
      var cycle: Double?
      if definition["cycle_interval"] != nil {
        guard
          let seconds = statusProcessInteger(
            definition, key: "cycle_interval", fallback: 60, range: 1...86400, path: path,
            location: location, into: &config)
        else { continue }
        cycle = Double(seconds)
      }
      config.statusBar.sources[name] = FlashStatusBarSourceDefinition(
        command: parsed.command, workingDirectory: parsed.workingDirectory,
        environment: parsed.environment, intervalSeconds: Double(interval),
        cycleIntervalSeconds: cycle, timeoutSeconds: config.statusBar.commandTimeoutSeconds,
        historyLength: history > 0 ? history : nil, output: output)
      config.recordLocation(path: path, location: location)
      if definition["interval"] == nil {
        config.statusBar.sourcesUsingDefaultInterval.insert(name)
      } else {
        config.statusBar.sourcesUsingDefaultInterval.remove(name)
      }
    }
  }

  static func applyStatusBarTemplates(
    into config: inout Config,
    pluginModules: [String: String] = [:]
  ) {
    for name in config.statusBar.sources.keys {
      if config.statusBar.sourcesUsingDefaultInterval.contains(name) {
        config.statusBar.sources[name]?.intervalSeconds = config.statusBar.refreshIntervalSeconds
      }
      config.statusBar.sources[name]?.timeoutSeconds = config.statusBar.commandTimeoutSeconds
    }
    let moduleLookup = StatusModuleExpander.lookupTable(
      userModules: config.statusBar.modules, pluginModules: pluginModules)
    func compiled(
      _ rawText: String, path: String, widget: Bool = false, into config: inout Config
    ) -> FlashStatusBarTemplate {
      let expansion = StatusModuleExpander.expand(rawText, modules: moduleLookup)
      for msg in expansion.diagnostics {
        config.addDiagnostic("\(path) \(msg)", location: config.valueLocations[path])
      }
      let text = expansion.text
      let program = StatusFormatProgram.compile(source: text, origin: StatusFormatOrigin(path))
      for diagnostic in program.diagnostics {
        config.addDiagnostic(
          "\(path): \(diagnostic.message) (format byte \(diagnostic.span.bytes.lowerBound))",
          location: config.valueLocations[path])
      }
      var variables: [FlashStatusBarTemplateVariable] = []
      func diagnose(_ message: String) {
        config.addDiagnostic("\(path) \(message)", location: config.valueLocations[path])
      }
      for token in program.dependencies.values.sorted() {
        let source: FlashStatusBarSource?
        if let sdk = FlashStatusBarTemplateEngine.sdkValue(for: token) {
          source = .sdk(sdk)
        } else if token.hasPrefix("flash.plugins.") {
          if let aggregate = FlashStatusBarTemplateEngine.pluginAggregateValue(for: token) {
            source = .plugin(aggregate)
          } else {
            source = nil
            diagnose("has invalid plugin value \(token)")
          }
        } else if token.hasPrefix("flash.plugin.") {
          source = nil
          diagnose(
            "uses retired flash.plugin.* syntax (\(token)); write flash.<plugin>.<segment> or flash.plugins.<metric>"
          )
        } else if token.hasPrefix("flash.source.") || token.hasPrefix("flash.history.") {
          source = nil
          let history = token.hasPrefix("flash.history.")
          let name = String(token.dropFirst((history ? "flash.history." : "flash.source.").count))
          if config.statusBar.sources[name] == nil {
            diagnose("references undefined source \(name)")
          } else if history, config.statusBar.sources[name]?.historyLength == nil {
            diagnose("reads \(token), but statusbar.sources.\(name) sets no history")
          }
        } else if TelemetryQuery.isTelemetryKey(token) {
          source = nil
          if TelemetryQuery(key: token) == nil {
            diagnose(
              "has invalid telemetry value \(token); write #{flash.otel[.<field>]:<metric>"
                + "[<attribute>=<value>]…}")
          } else if !config.telemetry.receiver.enabled {
            diagnose("reads \(token), but [telemetry.receiver] is not enabled")
          }
        } else if token.hasPrefix("flash.widget.") {
          source = nil
          if !(widget && ["flash.widget.name", "flash.widget.columns"].contains(token)) {
            diagnose("has unknown Flash value \(token)")
          }
        } else if let parsed = FlashStatusBarTemplateEngine.pluginSegment(for: token) {
          source = .plugin(.statusSegment(pluginID: parsed.pluginID, name: parsed.segment))
        } else {
          source = nil
          if token.hasPrefix("flash.") { diagnose("has unknown Flash value \(token)") }
        }
        if let source {
          variables.append(.init(id: "\(path).\(token)", token: token, source: source))
        }
      }
      return FlashStatusBarTemplate(
        template: text, variables: variables, sourceNames: Set(config.statusBar.sources.keys),
        origin: StatusFormatOrigin(path))
    }
    config.statusBar.template = compiled(
      config.statusBar.template.template, path: "statusbar.template", into: &config)
    for (name, popup) in config.textPopups.sorted(by: { $0.key < $1.key }) {
      let text = popup.template.replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
      config.popups[name] = .text(compiled(text, path: "popup.\(name)", into: &config))
    }
    for name in config.widgets.keys.sorted() {
      guard let widget = config.widgets[name] else { continue }
      let path = "widgets.\(name)"
      guard !widget.template.template.isEmpty else {
        if widget.enabled {
          config.addDiagnostic(
            "\(path).template is required", location: config.valueLocations[path])
        }
        continue
      }
      let template = compiled(
        widget.template.template, path: "\(path).template", widget: true, into: &config)
      config.widgets[name]?.template = template
      let interactive = StatusFormatDocument.styleTokens(in: template.template)
        .compactMap { token in
          ["link=", "popup=", "range="].first { token.lowercased().hasPrefix($0) }
        }
      if widget.enabled, !interactive.isEmpty {
        config.addDiagnostic(
          "\(path) uses \(Set(interactive).sorted().joined(separator: ", ")) but widgets are "
            + "click-through; links, popups and click ranges do nothing there",
          location: config.valueLocations["\(path).template"])
      }
    }
    for name in config.monitors.keys.sorted() {
      guard var monitor = config.monitors[name] else { continue }
      if !monitor.value.isEmpty {
        monitor.value =
          compiled(monitor.value, path: "monitors.\(name).value", into: &config)
          .template
      }
      if !monitor.message.isEmpty {
        monitor.message =
          compiled(
            monitor.message, path: "monitors.\(name).message", into: &config
          ).template
      }
      if !monitor.detail.isEmpty {
        monitor.detail =
          compiled(monitor.detail, path: "monitors.\(name).detail", into: &config)
          .template
      }
      config.monitors[name] = monitor
    }
  }
}

import FlashCore
import Foundation
import TOMLKit

enum ConfigLoader {
  static func candidatePaths(environment: [String: String]) -> [URL] {
    if let p = environment["FLASH_CONFIG"], !p.isEmpty {
      return [URL(fileURLWithPath: (p as NSString).expandingTildeInPath)]
    }
    var out: [URL] = []
    let home = FileManager.default.homeDirectoryForCurrentUser
    if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
      out.append(
        URL(fileURLWithPath: (xdg as NSString).expandingTildeInPath)
          .appendingPathComponent("flash/flash.toml"))
    }
    out.append(home.appendingPathComponent(".config/flash/flash.toml"))
    return out
  }

  static func resolvePath(environment: [String: String]) -> URL {
    let candidates = candidatePaths(environment: environment)
    return candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
      ?? candidates.first
      ?? FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".config/flash/flash.toml")
  }

  struct Layer {
    var text: String
    var sourceURL: URL?
    var diagnosticLabel: String?
    var valueSource: ConfigValueSource?

    init(
      text: String, sourceURL: URL? = nil, diagnosticLabel: String? = nil,
      valueSource: ConfigValueSource? = nil
    ) {
      self.text = text
      self.sourceURL = sourceURL
      self.diagnosticLabel = diagnosticLabel
      self.valueSource = valueSource
    }
  }

  struct UserFile: Equatable {
    var url: URL
    var contents: Data?
  }

  static func userFile(environment: [String: String]) -> UserFile {
    let url = resolvePath(environment: environment)
    return UserFile(url: url, contents: try? Data(contentsOf: url))
  }

  /// Production entry point: starts from Swift's parity-tested `Config()`
  /// defaults (skipping runtime parsing of `config.default.toml`), overlays
  /// only the user's `flash.toml` and `FLASH_*` env vars, and loads bundled
  /// plugin settings lazily if `[plugins.<id>]` tables are authored.
  static func load(_ file: UserFile, environment: [String: String]) -> Config {
    var layers: [Layer] = []
    if let data = file.contents, let text = String(data: data, encoding: .utf8) {
      let resolved = file.url.resolvingSymlinksInPath()
      let name = resolved.lastPathComponent
      let source: ConfigValueSource? =
        name == "config.default.toml" ? nil : ConfigValueSource(layer: "config", detail: name)
      layers.append(Layer(text: text, sourceURL: resolved, valueSource: source))
    }
    return parseLayers(
      layers, environment: environment, pluginSettingsProvider: { PluginSettingsCatalog.bundled() })
  }

  static func embeddedDefaultLayer(in bundle: Bundle = .main) -> Layer? {
    guard
      let url = bundle.url(forResource: "config.default", withExtension: "toml"),
      let text = try? String(contentsOf: url, encoding: .utf8)
    else { return nil }
    return Layer(
      text: text, sourceURL: url.resolvingSymlinksInPath(), diagnosticLabel: "config.default.toml")
  }

  static func parse(
    _ text: String, sourceURL: URL? = nil, environment: [String: String] = [:]
  ) -> Config {
    parseLayers([Layer(text: text, sourceURL: sourceURL)], environment: environment)
  }

  static func parseLayers(
    _ layers: [Layer], environment: [String: String] = [:],
    pluginSettings: PluginSettingsCatalog? = nil
  ) -> Config {
    parseLayers(
      layers, environment: environment,
      pluginSettingsProvider: pluginSettings.map { catalog in { catalog } })
  }

  private static func parseLayers(
    _ layers: [Layer], environment: [String: String],
    pluginSettingsProvider: (() -> PluginSettingsCatalog)?
  ) -> Config {
    var config = Config()
    var pendingModeMappings: [PendingModeMapping] = []
    var resolvedCatalog: PluginSettingsCatalog?
    let loadCatalog: () -> PluginSettingsCatalog? = {
      if let resolvedCatalog { return resolvedCatalog }
      resolvedCatalog = pluginSettingsProvider?()
      return resolvedCatalog
    }

    for layer in layers + environmentLayers(environment) {
      config.activeValueSource = layer.valueSource
      let before = config.diagnostics.count
      let locations = ConfigSourceLocationIndex(text: layer.text)
      do {
        apply(
          root: try TOMLTable(string: layer.text), locations: locations, sourceURL: layer.sourceURL,
          pluginSettings: loadCatalog, pendingModeMappings: &pendingModeMappings, into: &config)
      } catch let error as TOMLParseError {
        config.addDiagnostic(
          "TOML parse error: \(error.description)",
          location: ConfigLocation(line: error.source.begin.line, column: error.source.begin.column)
        )
      } catch {
        config.addDiagnostic("TOML parse error: \(error)")
      }
      for index in before..<config.diagnostics.count {
        let d = config.diagnostics[index]
        config.diagnostics[index] = ConfigDiagnostic(
          message: layer.diagnosticLabel.map { "\($0): \(d.message)" } ?? d.message,
          location: d.location, file: d.file ?? layer.sourceURL?.path)
      }
    }
    config.activeValueSource = nil
    config.mode.refreshLeaderDerivedDefaults()
    applyPendingModeMappings(pendingModeMappings, into: &config)
    applyStatusBarTemplates(into: &config)
    diagnoseMonitors(into: &config)
    diagnoseTelemetry(into: &config)
    config.prepareDerivedValues()
    return config
  }

  private static func apply(
    root: TOMLTable, locations: ConfigSourceLocationIndex, sourceURL: URL?,
    pluginSettings: () -> PluginSettingsCatalog?,
    pendingModeMappings: inout [PendingModeMapping], into config: inout Config
  ) {
    func section(_ name: String) -> TOMLTable? {
      sectionTable(root[name], name: name, locations: locations, into: &config)
    }
    applyFields(
      appFields, from: section("app"), path: ["app"], locations: locations, into: &config,
      section: \.app)
    applyFields(
      keyboardFields, from: section("keyboard"), path: ["keyboard"], locations: locations,
      into: &config, section: \.keyboard)
    applyDictation(section("dictation"), locations: locations, into: &config)
    applyFields(
      hintsFields, from: section("hints"), path: ["hints"], locations: locations, into: &config,
      section: \.hints)
    let plugins = section("plugins")
    applyPlugins(plugins, locations: locations, sourceURL: sourceURL, into: &config)
    applyPluginSettings(plugins, locations: locations, catalog: pluginSettings, into: &config)
    applyStatusBar(section("statusbar"), locations: locations, sourceURL: sourceURL, into: &config)
    applyPopups(section("popup"), locations: locations, sourceURL: sourceURL, into: &config)
    applyWidgets(section("widgets"), locations: locations, into: &config)
    applyMonitors(section("monitors"), locations: locations, sourceURL: sourceURL, into: &config)
    applyFlashlight(section("flashlight"), locations: locations, into: &config)
    applyMode(
      section("mode"), locations: locations, sourceURL: sourceURL,
      pendingModeMappings: &pendingModeMappings, into: &config)
    applyWindowRules(root["window_rules"], locations: locations, into: &config)
    if let overlay = section("overlay") {
      applyFields(
        overlayFields, from: overlay, path: ["overlay"], locations: locations, into: &config,
        section: \.overlay)
      if let dark = sectionTable(
        overlay["dark"], name: "overlay.dark", locations: locations, into: &config)
      {
        applyFields(
          darkOverlayFields, from: dark, path: ["overlay", "dark"], locations: locations,
          into: &config, section: \.overlay.dark)
        warnUnknownKeys(
          in: dark, known: Set(darkOverlayFields.map(\.key)), path: ["overlay", "dark"],
          locations: locations, into: &config)
      }
    }
    applyFields(
      debugFields, from: section("debug"), path: ["debug"], locations: locations, into: &config,
      section: \.debug)
    applyTelemetry(section("telemetry"), locations: locations, into: &config)
    applyStartup(section("startup"), locations: locations, sourceURL: sourceURL, into: &config)
    for name in removedSections.keys.sorted() where root[name] != nil {
      config.addDiagnostic(
        "[\(name)] was removed; \(removedSections[name] ?? "")",
        location: locations.location(for: [name]))
    }
    warnUnknownKeys(
      in: root, known: topLevelSections.union(removedSections.keys), path: [],
      locations: locations, into: &config)
    for (section, known) in sectionKeys {
      guard let table = root[section]?.table else { continue }
      let allowed =
        section == "plugins"
        ? known.union(table.keys.filter { table[$0]?.table != nil }) : known
      warnUnknownKeys(
        in: table, known: allowed, path: [section], locations: locations, into: &config)
    }
  }

  static let removedSections: [String: String] = [
    "macos":
      "Flash no longer writes macOS preferences. Run defaults write (and killall Dock, "
      + "Finder or SystemUIServer) from [startup] run instead; see docs/startup.md"
  ]

  static func sectionTable(
    _ value: (any TOMLValueConvertible)?, name: String,
    locations: ConfigSourceLocationIndex, into config: inout Config
  ) -> TOMLTable? {
    guard let value else { return nil }
    guard let table = value.table else {
      config.addDiagnostic(
        "[\(name)] must be a table of keys ([\(name)] on its own line), not a single value",
        location: locations.location(for: [name]))
      return nil
    }
    return table
  }

  static let topLevelSections: Set<String> = Set(sectionKeys.keys).union([
    "popup", "widgets", "monitors", "window_rules", "telemetry",
  ])

  static func warnUnknownKeys(
    in table: TOMLTable, known: Set<String>, path: [String],
    locations: ConfigSourceLocationIndex, into config: inout Config
  ) {
    for key in table.keys where !known.contains(key) {
      let fullPath = path + [key]
      let suggestion = closestKnownKey(to: key, in: known).map { " — did you mean '\($0)'?" } ?? ""
      config.addDiagnostic(
        "unknown config key '\(fullPath.joined(separator: "."))'\(suggestion)",
        location: locations.location(for: fullPath))
    }
  }

  static func closestKnownKey(to typo: String, in known: Set<String>) -> String? {
    let best = known.map { ($0, levenshtein(typo, $0)) }.min { $0.1 < $1.1 }
    guard let best, best.1 <= 3, best.1 < typo.count else { return nil }
    return best.0
  }

  private static func levenshtein(_ s1: String, _ s2: String) -> Int {
    let a = Array(s1)
    let b = Array(s2)
    if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
    var prev = Array(0...b.count)
    var curr = prev
    for i in 1...a.count {
      curr[0] = i
      for j in 1...b.count {
        curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
      }
      swap(&prev, &curr)
    }
    return prev[b.count]
  }

  static let modeLabelKeys: Set<String> = [
    "normal", "insert", "command", "terminal", "hyper", "hold", "visual", "visual_line",
  ]
  static let modeNormalKeys: Set<String> = ["leader", "hyper", "mappings"]
  static let modeTextKeys: Set<String> = ["enabled", "mappings"]
  static let layerKeys: Set<String> = ["label", "sticky", "mappings"]
  static let windowRuleKeys: Set<String> = [
    "bundle_id", "app", "title_contains", "role", "subrole",
    "position", "x", "y", "width", "height", "screen",
    "float", "workspace", "layout",
  ]
  static let statusSourceKeys: Set<String> = [
    "command", "working_directory", "env", "interval", "cycle_interval", "history", "output",
  ]
  static let pushedStatusSourceKeys: Set<String> = ["history", "cycle_interval"]
}

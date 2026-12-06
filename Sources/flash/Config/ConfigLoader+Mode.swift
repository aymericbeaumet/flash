import FlashCore
import Foundation
import TOMLKit

/// `[mode]`, its per-mode tables and `[mode.layers.<name>]`.
extension ConfigLoader {
  static let precedenceBound = 10_000

  static func applyMode(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, sourceURL: URL?,
    pendingModeMappings: inout [PendingModeMapping], into config: inout Config
  ) {
    guard let table else { return }

    if let value = table["labels"] {
      let location = locations.location(for: ["mode", "labels"])
      let current = config.mode.labels
      if let parsed = stringTableValue(value),
        let normal = parsed["normal"], let insert = parsed["insert"],
        let command = parsed["command"],
        let terminal = parsed["terminal"] ?? current.terminal as String?,
        let hyper = parsed["hyper"] ?? current.hyper as String?,
        let hold = parsed["hold"] ?? current.hold as String?,
        let visual = parsed["visual"] ?? current.visual as String?,
        let visualLine = parsed["visual_line"] ?? current.visualLine as String?,
        [normal, insert, command, terminal, hyper, hold, visual, visualLine].allSatisfy({
          (1...32).contains($0.count)
        })
      {
        for key in parsed.keys where !modeLabelKeys.contains(key) {
          config.addDiagnostic(
            "mode.labels: unknown key '\(key)' (valid keys are normal, insert, command, terminal, hyper, hold, visual, visual_line)",
            location: location)
        }
        config.mode.labels = Config.Mode.Labels(
          normal: normal, insert: insert, command: command, terminal: terminal, hyper: hyper,
          hold: hold, visual: visual, visualLine: visualLine)
        config.recordLocation(path: "mode.labels", location: location)
      } else {
        config.addDiagnostic(
          "mode.labels must be { normal = \"...\", insert = \"...\", command = \"...\", terminal = \"...\", hyper = \"...\" } "
            + "with each label 1-32 characters",
          location: location)
      }
    }

    applyFields(
      modeScalarFields, from: table, path: ["mode"], locations: locations, into: &config,
      section: \.mode)

    func applyScopeSection(
      _ scoped: TOMLTable, scope: ModeScope, bundleID: String? = nil, path: [String],
      known: Set<String> = ["mappings"], extraHint: String = ""
    ) {
      let dotted = path.joined(separator: ".")
      applyModeMappingTable(
        sectionTable(
          scoped["mappings"], name: "\(dotted).mappings", locations: locations, into: &config),
        scope: scope, bundleID: bundleID, path: path + ["mappings"], locations: locations,
        sourceURL: sourceURL, pendingModeMappings: &pendingModeMappings, into: &config)
      let displayPath =
        bundleID.map { "mode.apps.\"\($0)\".\(scope.rawValue).mappings" } ?? "\(dotted).mappings"
      for (key, _) in scoped where !known.contains(key) {
        config.addDiagnostic(
          "\(dotted): unknown key '\(key)' — mappings belong under [\(displayPath)]\(extraHint)",
          location: locations.location(for: path + [key]))
      }
    }

    if let normal = sectionTable(
      table["normal"], name: "mode.normal", locations: locations, into: &config)
    {
      if normal["leader"]?.bool == false {
        config.mode.normalLeader = nil
        config.recordLocation(
          path: "mode.normal.leader",
          location: locations.location(for: ["mode", "normal", "leader"]))
      } else {
        applyValue(
          normal["leader"], path: ["mode", "normal", "leader"],
          message:
            "mode.normal.leader must be a single key (e.g. \"\\\\\" or \",\"), or false to clear it",
          locations: locations, into: &config,
          parse: {
            guard let raw = $0.string else { return nil }
            let token = canonicalNormalModeKeyToken(raw)
            return NormalModeInterpreter.translateLeader(token) != nil ? token : nil
          }, assign: { $1.mode.normalLeader = $0 })
      }
      applyValue(
        normal["hyper"], path: ["mode", "normal", "hyper"],
        message:
          "mode.normal.hyper must be one key (\"<leader>\", \"a\", \"<space>\", \"cmd+space\")",
        locations: locations, into: &config,
        parse: { raw in
          raw.string.flatMap { Config.Mode.resolveHyperKey($0, leader: "\\") != nil ? $0 : nil }
        },
        assign: { $1.mode.hyperKey = $0 })
      applyScopeSection(
        normal, scope: .normal, path: ["mode", "normal"], known: modeNormalKeys,
        extraHint: "; valid keys are leader, hyper, mappings")
    }

    if let text = sectionTable(
      table["text"], name: "mode.text", locations: locations, into: &config)
    {
      applyValue(
        text["enabled"], path: ["mode", "text", "enabled"],
        message: "mode.text.enabled must be true or false", locations: locations, into: &config,
        parse: { $0.bool }, assign: { $1.mode.textEnabled = $0 })
      applyScopeSection(
        text, scope: .text, path: ["mode", "text"], known: modeTextKeys,
        extraHint: "; valid keys are enabled, mappings")
    }

    for scope in [ModeScope.all, .insert, .command, .terminal, .hyper, .hold, .visual] {
      let name = scope.rawValue
      guard
        let scoped = sectionTable(
          table[name], name: "mode.\(name)", locations: locations, into: &config)
      else { continue }
      applyScopeSection(scoped, scope: scope, path: ["mode", name])
    }

    applyLayers(
      sectionTable(table["layers"], name: "mode.layers", locations: locations, into: &config),
      locations: locations, sourceURL: sourceURL, pendingModeMappings: &pendingModeMappings,
      into: &config)

    if let apps = sectionTable(
      table["apps"], name: "mode.apps", locations: locations, into: &config)
    {
      for (bundleID, value) in apps {
        let appPath = ["mode", "apps", bundleID]
        guard isValidBundleID(bundleID) else {
          config.addDiagnostic(
            "mode.apps bundle ID '\(bundleID)' must contain a dot and only letters, digits, dots, or hyphens",
            location: locations.location(for: appPath))
          continue
        }
        guard
          let app = sectionTable(
            value, name: "mode.apps.\(bundleID)", locations: locations, into: &config)
        else { continue }
        for (scopeName, scopeValue) in app {
          let scopePath = appPath + [scopeName]
          guard let scope = ModeScope(rawValue: scopeName) else {
            config.addDiagnostic(
              "mode.apps.\(bundleID): unknown scope '\(scopeName)' — valid scopes are all, normal, insert, command, terminal, hyper, hold, text, visual",
              location: locations.location(for: scopePath))
            continue
          }
          guard
            let scoped = sectionTable(
              scopeValue, name: "mode.apps.\(bundleID).\(scopeName)", locations: locations,
              into: &config)
          else { continue }
          if scope == .text {
            applyValue(
              scoped["enabled"], path: scopePath + ["enabled"],
              message: "mode.apps.\(bundleID).text.enabled must be true or false",
              locations: locations, into: &config, parse: { $0.bool },
              assign: { $1.mode.appMappings[bundleID, default: .init()].engagesText = $0 })
          }
          applyScopeSection(
            scoped, scope: scope, bundleID: bundleID, path: scopePath,
            known: scope == .text ? modeTextKeys : ["mappings"])
        }
      }
    }
  }

  private static func applyLayers(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, sourceURL: URL?,
    pendingModeMappings: inout [PendingModeMapping], into config: inout Config
  ) {
    guard let table else { return }
    for (name, value) in table {
      let path = ["mode", "layers", name]
      let dotted = path.joined(separator: ".")
      guard Config.Mode.isValidLayerName(name) else {
        config.addDiagnostic(
          "\(dotted): a layer name is 1–32 characters of a-z, 0-9, _ and -",
          location: locations.location(for: path))
        continue
      }
      guard !Config.Mode.reservedLayerNames.contains(name) else {
        config.addDiagnostic(
          "\(dotted): \(name) is a built-in mode or mapping scope; name the layer otherwise",
          location: locations.location(for: path))
        continue
      }
      guard let layer = sectionTable(value, name: dotted, locations: locations, into: &config)
      else { continue }
      if config.mode.layers[name] == nil { config.mode.layers[name] = .init() }
      applyValue(
        layer["label"], path: path + ["label"],
        message: "\(dotted).label must be a string of 1-32 characters", locations: locations,
        into: &config, parse: { $0.string.flatMap { (1...32).contains($0.count) ? $0 : nil } },
        assign: { $1.mode.layers[name]?.label = $0 })
      applyValue(
        layer["sticky"], path: path + ["sticky"],
        message: "\(dotted).sticky must be true (stay after a mapping) or false (leave after one)",
        locations: locations, into: &config, parse: { $0.bool },
        assign: { $1.mode.layers[name]?.sticky = $0 })
      applyModeMappingTable(
        sectionTable(
          layer["mappings"], name: "\(dotted).mappings", locations: locations, into: &config),
        scope: .normal, layer: name, path: path + ["mappings"], locations: locations,
        sourceURL: sourceURL, pendingModeMappings: &pendingModeMappings, into: &config)
      for (key, _) in layer where !layerKeys.contains(key) {
        config.addDiagnostic(
          "\(dotted): unknown key '\(key)' — valid keys are label, sticky and mappings",
          location: locations.location(for: path + [key]))
      }
    }
  }

  private static func applyModeMappingTable(
    _ table: TOMLTable?, scope: ModeScope, bundleID: String? = nil, layer: String? = nil,
    path: [String], locations: ConfigSourceLocationIndex, sourceURL: URL?,
    pendingModeMappings: inout [PendingModeMapping], into config: inout Config
  ) {
    guard let table else { return }
    for (key, value) in table where !key.isEmpty {
      let location = locations.location(for: path + [key])
      guard let canonical = NormalModeInterpreter.canonicalizeMappingKey(key) else {
        config.addDiagnostic(
          "mapping \"\(key)\" uses invalid syntax — non-letter/number keys must be wrapped in <name>",
          location: location)
        continue
      }
      if let name = NormalModeInterpreter.bareFunctionKeyName(key) {
        let keys = key.map(String.init)
        config.addDiagnostic(
          "mapping \"\(key)\" is the keys \(keys.joined(separator: ", ")); write \"<\(name)>\" "
            + "for the \(name.uppercased()) key, or \"\(keys.joined(separator: " "))\" for "
            + "those keys in turn",
          location: location)
        continue
      }
      switch parseMappingValue(value, sourceURL: sourceURL) {
      case .success(let parsed):
        pendingModeMappings.append(
          PendingModeMapping(
            scope: scope, bundleID: bundleID, layer: layer, rawKey: key, key: canonical,
            value: parsed, location: location ?? ConfigLocation(line: 1, column: 1),
            file: sourceURL?.path))
      case .failure(let error):
        config.addDiagnostic(error.message(mappingKey: key), location: location)
      }
    }
  }
}

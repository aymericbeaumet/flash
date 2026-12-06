import FlashCore
import Foundation

/// The configuration as JSON: what a plugin receives, and what the page and
/// `config show` present.
extension Config {
  func pluginConfigJSON(for pluginID: String) -> String {
    let table = plugins.settings[pluginID]?.mapValues(\.jsonValue) ?? [:]
    guard
      let data = try? JSONSerialization.data(withJSONObject: table, options: [.sortedKeys]),
      let json = String(data: data, encoding: .utf8)
    else { return "{}" }
    return json
  }

  static func usbFilterJSON(_ filter: USBDeviceFilter) -> [String: Any] {
    var object: [String: Any] = [:]
    if let vendorID = filter.vendorID { object["vendor_id"] = vendorID }
    if let productID = filter.productID { object["product_id"] = productID }
    if let name = filter.name { object["name"] = name }
    return object
  }

  var resolvedConfigJSON: String {
    var modeJSON: [String: Any] = [
      "apps": mode.appMappings.mapValues { app -> [String: Any] in
        var dict: [String: Any] = [
          "unmapped": app.unmapped.reduce(into: [String: [String]]()) {
            $0[$1.key.rawValue] = $1.value.sorted()
          },
          "text_enabled": app.engagesText.map { $0 as Any } ?? NSNull(),
        ]
        for scope in ModeScope.allCases {
          dict[scope.rawValue] = app.mappings(for: scope).map(Self.mappingJSONValue)
        }
        return dict
      },
      "labels": [
        "command": mode.labels.command, "hyper": mode.labels.hyper, "insert": mode.labels.insert,
        "normal": mode.labels.normal, "terminal": mode.labels.terminal, "hold": mode.labels.hold,
        "visual": mode.labels.visual, "visual_line": mode.labels.visualLine,
      ],
      "layers": mode.layers.mapValues { layer in
        [
          "label": layer.label ?? NSNull(), "sticky": layer.sticky,
          "mappings": layer.mappings.map(Self.mappingJSONValue),
          "unmapped": layer.unmapped.sorted(),
        ] as [String: Any]
      },
      "hyper_key": mode.hyperKey,
      "hyper_key_atom": mode.resolvedHyperKey ?? NSNull(),
      "normal_leader": mode.normalLeader ?? NSNull(),
      "scroll_smooth_ms": mode.scrollSmoothMs,
      "text_enabled": mode.textEnabled,
    ]
    for scope in ModeScope.allCases {
      let list =
        scope == .terminal
        ? mode.effectiveTerminalMappings : mode[keyPath: Mode.keyPath(for: scope)]
      modeJSON[scope.rawValue] = list.map(Self.mappingJSONValue)
    }
    var hintsJSON = ConfigLoader.encodeFields(ConfigLoader.hintsFields, from: hints)
    hintsJSON["keys"] = effectiveHintKeys()
    hintsJSON["magic_modifiers"] = effectiveMagicModifiers
    hintsJSON["mouse_grid_keys"] = resolvedMouseGridKeys.map { String($0) }

    var flashlightJSON = ConfigLoader.encodeFields(ConfigLoader.flashlightFields, from: flashlight)
    flashlightJSON["aliases"] = flashlight.aliases
    flashlightJSON["bangs"] = flashlight.bangs.mapValues {
      ["url": $0.url, "description": $0.description] as [String: Any]
    }
    flashlightJSON["precedence"] = flashlight.precedence

    var overlayJSON = ConfigLoader.encodeFields(ConfigLoader.overlayFields, from: overlay)
    overlayJSON["dark"] = ConfigLoader.encodeFields(
      ConfigLoader.darkOverlayFields, from: overlay.dark)

    var pluginsJSON = ConfigLoader.encodeFields(ConfigLoader.pluginsScalarFields, from: plugins)
    pluginsJSON["enabled"] = plugins.enabled ?? NSNull()
    pluginsJSON["third_party"] = plugins.thirdParty.map(\.raw)
    pluginsJSON["configured"] = plugins.settings.keys.sorted()

    var popupJSON = ConfigLoader.encodeFields(ConfigLoader.popupStyleFields, from: popupStyle)
    popupJSON["popups"] = popups.mapValues { popup -> [String: Any] in
      switch popup {
      case .text: return ["kind": "text"]
      case .terminal(let t):
        return [
          "kind": "terminal", "persistent": t.lifecycle == .persistent,
          "pause_hidden": t.pauseHidden, "size": t.size.description,
        ]
      }
    }

    var statusBarJSON = ConfigLoader.encodeFields(
      ConfigLoader.statusBarScalarFields, from: statusBar)
    statusBarJSON["sources"] = statusBar.sources.keys.sorted()
    statusBarJSON["modules"] = statusBar.modules.keys.sorted()

    var exporterJSON = ConfigLoader.encodeFields(
      ConfigLoader.telemetryExporterScalarFields, from: telemetry.exporter)
    exporterJSON["headers"] = telemetry.exporter.headers.keys.sorted()
    exporterJSON["signals"] = telemetry.exporter.signals.sorted().map(\.rawValue)

    var startupJSON = ConfigLoader.encodeFields(ConfigLoader.startupScalarFields, from: startup)
    startupJSON["run"] = startup.run.map(\.argv)

    var dictationJSON = ConfigLoader.encodeFields(
      ConfigLoader.dictationScalarFields, from: dictation)
    dictationJSON["replacements"] = dictation.replacements

    return compactJSON([
      "debug": ConfigLoader.encodeFields(ConfigLoader.debugFields, from: debug),
      "keyboard": ConfigLoader.encodeFields(ConfigLoader.keyboardFields, from: keyboard),
      "hints": hintsJSON,
      "flashlight": flashlightJSON,
      "mode": modeJSON,
      "overlay": overlayJSON,
      "plugins": pluginsJSON,
      "dictation": dictationJSON,
      "window_rules": windowRules.count,
      "popup": popupJSON,
      "statusbar": statusBarJSON,
      "widgets": widgets.mapValues {
        ConfigLoader.encodeFields(ConfigLoader.widgetFields, from: $0)
      },
      "monitors": monitors.mapValues { monitor -> [String: Any] in
        var dict = ConfigLoader.encodeFields(ConfigLoader.monitorScalarFields, from: monitor)
        dict["warning"] = monitor.warning as Any? ?? NSNull()
        dict["error"] = monitor.error as Any? ?? NSNull()
        dict["event"] = monitor.event
        dict["usb"] = monitor.usb.map(Self.usbFilterJSON) ?? NSNull()
        dict["run"] = monitor.run.isEmpty ? NSNull() : monitor.run.map(\.argv) as Any
        return dict
      },
      "telemetry": [
        "receiver": ConfigLoader.encodeFields(
          ConfigLoader.telemetryReceiverFields, from: telemetry.receiver),
        "exporter": exporterJSON,
      ],
      "startup": startupJSON,
      "warnings": warnings,
    ])
  }

  private static func mappingJSONValue(_ mapping: ModeMapping) -> [String: Any] {
    [
      "command": mapping.action.configValue, "key": mapping.key,
      "repeat": mapping.repeatsOnFinalKey,
    ]
  }

  func resolvedConfigSources() -> [String: Any] {
    var tree: [String: Any] = [:]
    for (path, source) in valueSources {
      Self.insert(source, at: Self.jsonPath(for: path), into: &tree)
    }
    insertMappingSources(into: &tree)
    if var mode = tree["mode"] as? [String: Any],
      let hyper = mode["hyper_key"] as? [String: Any], let mark = hyper["$"]
    {
      var atom = mode["hyper_key_atom"] as? [String: Any] ?? [:]
      atom["$"] = mark
      mode["hyper_key_atom"] = atom
      tree["mode"] = mode
    }
    return tree
  }

  private static func jsonPath(for tomlPath: String) -> [String] {
    switch tomlPath {
    case "mode.normal.leader": return ["mode", "normal_leader"]
    case "mode.normal.hyper": return ["mode", "hyper_key"]
    default: break
    }
    var parts = tomlPath.split(separator: ".").map(String.init)
    if parts.count >= 2, parts[0] == "popup", !ConfigLoader.popupStyleKeys.contains(parts[1]) {
      parts.insert("popups", at: 1)
    }
    return parts
  }

  private static func insert(
    _ source: ConfigValueSource, at path: [String], into node: inout [String: Any]
  ) {
    guard let head = path.first else { return }
    var child = node[head] as? [String: Any] ?? [:]
    if path.count == 1 {
      child["$"] = ["layer": source.layer, "where": source.detail]
    } else {
      insert(source, at: Array(path.dropFirst()), into: &child)
    }
    node[head] = child
  }

  private static func source(forMappingOrigin origin: String) -> ConfigValueSource? {
    if origin.isEmpty || origin == ModeMapping.defaultOrigin { return nil }
    let parts = origin.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
      return ConfigValueSource(layer: origin, detail: origin)
    }
    return ConfigValueSource(layer: parts[0], detail: parts[1])
  }

  private func insertMappingSources(into tree: inout [String: Any]) {
    func add(_ mappings: [ModeMapping], at path: [String]) {
      for mapping in mappings {
        guard let source = Self.source(forMappingOrigin: mapping.origin) else { continue }
        Self.insert(source, at: path + [mapping.key], into: &tree)
      }
    }
    for scope in ModeScope.allCases {
      let list =
        scope == .terminal
        ? mode.effectiveTerminalMappings : mode[keyPath: Mode.keyPath(for: scope)]
      add(list, at: ["mode", scope.rawValue])
    }
    for (name, layer) in mode.layers {
      add(layer.mappings, at: ["mode", "layers", name, "mappings"])
    }
    for (bundle, app) in mode.appMappings {
      for scope in ModeScope.allCases {
        add(app.mappings(for: scope), at: ["mode", "apps", bundle, scope.rawValue])
      }
    }
  }

  var resolvedHintsKeysJSON: String {
    let scores = Dictionary(
      uniqueKeysWithValues: resolvedAlphabet.keyScores.map { (String($0.key), $0.value) })
    return compactJSON([
      "chars": String(resolvedAlphabet.chars),
      "chars_array": resolvedAlphabet.chars.map(String.init),
      "default": Alphabet.defaultKeys,
      "key_scores": scores,
      "layout": resolvedAlphabet.layoutName ?? NSNull(),
      "left_hand": String(resolvedAlphabet.leftHand.sorted()),
      "raw": hints.keys,
      "warning": resolvedAlphabet.warning ?? NSNull(),
    ])
  }

  private func compactJSON(_ object: Any) -> String {
    guard JSONSerialization.isValidJSONObject(object),
      let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
      let json = String(data: data, encoding: .utf8)
    else { return "{}" }
    return json
  }
}

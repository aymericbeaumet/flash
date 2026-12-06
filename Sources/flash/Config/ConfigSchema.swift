import Foundation
import TOMLKit

/// The JSON Schema (draft-07) of `flash.toml`. Scalar/enum/color types derive
/// from `ConfigLoader.fieldSchemaTypes`, key sets from `ConfigLoader.sectionKeys`,
/// descriptions from `config.default.toml` comments, and plugin tables from manifests.
enum ConfigSchema {
  static let publishedURL =
    "https://raw.githubusercontent.com/aymericbeaumet/flash/main/docs/schema/flash.schema.json"

  static func json(defaults text: String, pluginSettings: PluginSettingsCatalog) -> String {
    let data = try? JSONSerialization.data(
      withJSONObject: document(defaults: text, pluginSettings: pluginSettings),
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    return (data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}") + "\n"
  }

  static func document(defaults text: String, pluginSettings: PluginSettingsCatalog)
    -> [String: Any]
  {
    let defaults = (try? TOMLTable(string: text)).map(plain) as? [String: Any] ?? [:]
    let builder = Builder(
      defaults: defaults, comments: comments(in: text), pluginSettings: pluginSettings)
    var root = builder.object(
      properties: Dictionary(
        uniqueKeysWithValues: ConfigLoader.topLevelSections.map { ($0, builder.section($0)) }))
    root["$schema"] = "http://json-schema.org/draft-07/schema#"
    root["$id"] = publishedURL
    root["title"] = "flash.toml"
    root["description"] =
      "Flash's configuration. Every key is optional: config.default.toml holds the defaults "
      + "and documents each one (flash help show --topic=configuration)."
    return root
  }

  static let colorPattern = "^#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?$"
  static let optionalColorPattern = "^(#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?)?$"

  /// Structural/union types beyond what `ConfigLoader.fieldSchemaTypes` declares,
  /// merged with `fieldSchemaTypes` as one map.
  static var declaredTypes: [String: [String: Any]] {
    func strings(_ values: [String]) -> [String: Any] { ["type": "string", "enum": values] }
    let argv: [String: Any] = [
      "type": "array", "items": ["type": "string"], "minItems": 1,
      "description": "An argv array: [\"flash\", \"<topic>\", \"<action>\", …] runs a Flash "
        + "command; any other head is an executable run without a shell.",
    ]
    let number: [String: Any] = ["type": "number"]
    let integer: [String: Any] = ["type": "integer"]
    let boolean: [String: Any] = ["type": "boolean"]
    let string: [String: Any] = ["type": "string"]
    let stringList: [String: Any] = ["type": "array", "items": string]
    let stringOrList: [String: Any] = ["anyOf": [string, stringList]]
    let percent: [String: Any] = ["type": "number", "minimum": 0, "maximum": 100]
    let threshold: [String: Any] = [
      "anyOf": [number, ["const": false]],
      "description": "A threshold; false removes an inherited one.",
    ]
    let structural: [String: [String: Any]] = [
      "window_rules.*.x": percent, "window_rules.*.y": percent,
      "window_rules.*.width": percent, "window_rules.*.height": percent,
      "window_rules.*.bundle_id": string, "window_rules.*.app": string,
      "window_rules.*.title_contains": string, "window_rules.*.role": string,
      "window_rules.*.subrole": string,
      "window_rules.*.position": strings(WindowPosition.allCases.map(\.rawValue)),
      "window_rules.*.screen": integer,
      "window_rules.*.float": boolean,
      "window_rules.*.workspace": ["anyOf": [string, integer]],
      "window_rules.*.layout": strings(WindowRuleTilingLayout.allCases.map(\.rawValue)),
      "monitors.*.at": stringOrList,
      "monitors.*.days": stringOrList,
      "monitors.*.warning": threshold, "monitors.*.error": threshold,
      "monitors.*.event": string,
      "monitors.*.run": [
        "anyOf": [argv, ["type": "array", "items": argv, "minItems": 1]],
        "description": "One argv array, or a list of them run in order.",
      ],
      "monitors.*.usb": [
        "type": "object", "additionalProperties": false,
        "properties": [
          "vendor_id": ["type": "integer", "minimum": 0, "maximum": 65535],
          "product_id": ["type": "integer", "minimum": 0, "maximum": 65535],
          "name": string,
        ],
        "description": "The USB device core:usb.attached and core:usb.detached must name: "
          + "vendor_id and product_id exactly, name as a part of the product name; any "
          + "subset, never empty.",
      ],
      "statusbar.sources": ["type": "object"],
      "statusbar.sources.*.command": argv,
      "statusbar.sources.*.output": strings(FlashStatusBarSourceOutput.allCases.map(\.rawValue)),
      "statusbar.sources.*.env": ["type": "object", "additionalProperties": string],
      "statusbar.sources.*.interval": integer, "statusbar.sources.*.cycle_interval": integer,
      "statusbar.sources.*.history": integer, "statusbar.sources.*.working_directory": string,
      "flashlight.aliases": ["type": "object", "additionalProperties": string],
      "flashlight.bangs": [
        "type": "object",
        "additionalProperties": [
          "anyOf": [
            ["type": "string", "pattern": "^https?://"],
            [
              "type": "object", "additionalProperties": false, "required": ["url"],
              "properties": [
                "url": ["type": "string", "pattern": "^https?://"], "description": string,
              ],
            ],
          ],
          "description": "A bang of your own: an http or https URL, {query} where the query "
            + "goes (none: a quicklink), as a string or { url, description }.",
        ],
      ],
      "flashlight.precedence": ["type": "object", "additionalProperties": integer],
      "plugins.enabled": [
        "type": "array",
        "items": ["type": "string", "pattern": "^[a-z0-9._-]+$"],
        "description": "Explicit flat list of enabled official plugin ids. Omit to enable all "
          + "bundled plugins, or run 'flash plugins audit --write' to commit installed ones.",
      ],
      "plugins.third_party": stringList,
      "mode.normal.leader": ["anyOf": [string, ["const": false]]],
      "mode.normal.hyper": ["anyOf": [string, ["const": false]]],
      "mode.text.enabled": boolean,
      "mode.apps.*.text.enabled": boolean,
      "popup.*.text": ["type": "string", "description": "A status format shown in the pager."],
      "popup.*.command": argv,
      "popup.*.cwd": string,
      "popup.*.env": ["type": "object", "additionalProperties": string],
      "popup.*.size": [
        "type": "string", "pattern": "^[0-9.]+%?x[0-9.]+%?$",
        "description": "Columns x rows in cells, or a percentage of the screen: \"100x28\", "
          + "\"90%x85%\".",
      ],
      "popup.*.persistent": boolean,
      "popup.*.pause_hidden": [
        "type": "boolean",
        "description": "Stop a persistent popup's process while hidden and continue it when "
          + "shown (needs persistent = true).",
      ],
      "telemetry.exporter.signals": [
        "type": "array", "items": strings(TelemetrySignal.allCases.map(\.rawValue)),
      ],
      "telemetry.exporter.headers": ["type": "object", "additionalProperties": string],
      "dictation.replacements": ["type": "object", "additionalProperties": string],
      "startup.run": [
        "anyOf": [argv, ["type": "array", "items": argv]],
        "description": "Commands run in order, once at each launch and on startup run: a list "
          + "of argv arrays (one argv array is one command, [] none).",
      ],
    ]
    return ConfigLoader.fieldSchemaTypes.merging(structural) { _, new in new }
  }

  static func setting(_ declaration: PluginSettingDeclaration) -> [String: Any] {
    func bound(_ value: Double) -> Any { Int(exactly: value) ?? value }
    var node: [String: Any] = ["description": declaration.description]
    switch declaration.type {
    case .string: node["type"] = "string"
    case .integer: node["type"] = "integer"
    case .number: node["type"] = "number"
    case .boolean: node["type"] = "boolean"
    case .stringArray:
      node["type"] = "array"
      node["items"] = ["type": "string"]
    }
    node["enum"] = declaration.allowed
    if declaration.fetchURL {
      node["pattern"] = declaration.fetchLoopback ? #"^(https?://\S+)?$"# : #"^(https://\S+)?$"#
    }
    node["minimum"] = declaration.min.map(bound)
    node["maximum"] = declaration.max.map(bound)
    node["default"] = declaration.defaultValue?.jsonValue
    return node
  }

  static let untypedKeys: Set<String> = ["plugins.*", "monitors.*.value"]

  private struct Builder {
    let defaults: [String: Any]
    let comments: [String: String]
    let pluginSettings: PluginSettingsCatalog
    let declared = ConfigSchema.declaredTypes

    func object(
      properties: [String: Any], additional: Any = false, description: String? = nil
    ) -> [String: Any] {
      var node: [String: Any] = [
        "type": "object", "properties": properties, "additionalProperties": additional,
      ]
      if let description { node["description"] = description }
      return node
    }

    func value(at path: [String]) -> Any? {
      var current: Any? = defaults
      for key in path { current = (current as? [String: Any])?[key] }
      return current
    }

    func key(_ path: [String], pattern: [String]? = nil) -> [String: Any] {
      let dotted = path.joined(separator: ".")
      let lookup = (pattern ?? path).joined(separator: ".")
      var node = declared[lookup] ?? value(at: path).map(ConfigSchema.inferred) ?? [:]
      if node["description"] == nil, let comment = comments[dotted] ?? comments[lookup] {
        node["description"] = comment
      }
      return node
    }

    func keys(_ names: Set<String>, under path: [String], pattern: [String]? = nil) -> [String: Any]
    {
      Dictionary(
        uniqueKeysWithValues: names.map { name in
          (name, key(path + [name], pattern: pattern.map { $0 + [name] }))
        })
    }

    func section(_ name: String) -> [String: Any] {
      let description = comments[name]
      switch name {
      case "popup":
        return object(
          properties: keys(ConfigLoader.popupStyleKeys, under: ["popup"]),
          additional: [
            "description": "A named popup ([popup.<name>]): text or command, not both.",
            "anyOf": [
              object(
                properties: keys(
                  ConfigLoader.textPopupKeys, under: ["popup", "*"], pattern: ["popup", "*"])
              ).merging(["required": ["text"]]) { $1 },
              object(
                properties: keys(
                  ConfigLoader.terminalPopupKeys, under: ["popup", "*"], pattern: ["popup", "*"])
              ).merging(["required": ["command"]]) { $1 },
            ],
          ], description: description)
      case "widgets":
        return map(of: named("widgets", ConfigLoader.widgetKeys), description: description)
      case "monitors":
        return map(of: named("monitors", ConfigLoader.monitorKeys), description: description)
      case "window_rules":
        return [
          "type": "array",
          "description": description
            ?? "Window placement and tiling rules ([[window_rules]]); see docs/windows.md and docs/tiling.md.",
          "items": named("window_rules", ConfigLoader.windowRuleKeys),
        ]
      case "telemetry":
        return object(
          properties: [
            "receiver": object(
              properties: keys(
                ConfigLoader.telemetryReceiverKeys, under: ["telemetry", "receiver"]),
              description: comments["telemetry.receiver"]),
            "exporter": object(
              properties: keys(
                ConfigLoader.telemetryExporterKeys, under: ["telemetry", "exporter"]),
              description: comments["telemetry.exporter"]),
          ], description: description)
      default:
        return fixed(name, description: description)
      }
    }

    func named(_ section: String, _ names: Set<String>) -> [String: Any] {
      let sample = (value(at: [section]) as? [String: Any])?.keys.sorted().first
      return object(
        properties: Dictionary(
          uniqueKeysWithValues: names.map { name in
            var node =
              declared["\(section).*.\(name)"]
              ?? sample.flatMap { value(at: [section, $0, name]) }.map(ConfigSchema.inferred)
              ?? [:]
            if node["description"] == nil,
              let comment = sample.flatMap({ comments["\(section).\($0).\(name)"] })
            {
              node["description"] = comment
            }
            return (name, node)
          }))
    }

    func map(of item: [String: Any], description: String?) -> [String: Any] {
      var node: [String: Any] = ["type": "object", "additionalProperties": item]
      if let description { node["description"] = description }
      return node
    }

    func fixed(_ name: String, description: String?) -> [String: Any] {
      var properties = keys(ConfigLoader.sectionKeys[name] ?? [], under: [name])
      var additional: Any = false
      switch name {
      case "plugins":
        additional = [
          "type": "object", "description": "A third-party plugin's settings ([plugins.<id>]).",
        ]
        for (id, declared) in pluginSettings.declared {
          properties[id] = object(
            properties: declared.merging(PluginSettings.host) { declared, _ in declared }
              .mapValues(ConfigSchema.setting),
            description: "The \(id) plugin's settings.")
        }
      case "overlay":
        let dark = (value(at: ["overlay", "dark"]) as? [String: Any])?.keys.sorted() ?? []
        properties["dark"] = object(
          properties: Dictionary(
            uniqueKeysWithValues: dark.map { key in
              var node: [String: Any] = [
                "type": "string", "pattern": ConfigSchema.optionalColorPattern,
              ]
              node["description"] = comments["overlay.dark.\(key)"]
              return (key, node)
            }), description: comments["overlay.dark"])
      case "statusbar":
        properties["sources"] = map(
          of: named("statusbar.sources", ConfigLoader.statusSourceKeys)
            .merging(["description": "A named status source ([statusbar.sources.<name>])."]) {
              $1
            },
          description: comments["statusbar.sources"])
        properties["modules"] = map(
          of: ["type": "string"],
          description: comments["statusbar.modules"]
            ?? "Reusable named status-format fragments expanded via #{module:user.<name>}.")
        properties["click"] = map(
          of: [
            "anyOf": [
              ["type": "string", "format": "uri"],
              declared["statusbar.sources.*.command"] ?? [:],
            ]
          ], description: comments["statusbar.click"])
      case "mode":
        properties = mode(properties)
      default: break
      }
      return object(properties: properties, additional: additional, description: description)
    }

    func mode(_ base: [String: Any]) -> [String: Any] {
      var properties = base
      let argv = declared["popup.*.command"] ?? [:]
      let labelSchema: [String: Any] = ["type": "string", "minLength": 1, "maxLength": 64]
      let mappingValue: [String: Any] = [
        "anyOf": [
          argv, ["const": false],
          [
            "type": "object", "additionalProperties": false, "required": ["command"],
            "properties": [
              "command": argv, "repeat": ["type": "boolean"], "label": labelSchema,
            ],
          ],
          [
            "type": "object", "additionalProperties": false, "required": ["commands"],
            "properties": [
              "commands": ["type": "array", "items": argv, "minItems": 1],
              "repeat": ["type": "boolean"],
              "label": labelSchema,
            ],
          ],
        ],
        "description": "A command (argv array) for the key, false to remove an inherited one, "
          + "{ command = [...], repeat = true, label = \"...\" }, or "
          + "{ commands = [[...], [...]], label = \"...\" } to run commands in sequence.",
      ]
      let mappings: [String: Any] = [
        "type": "object", "additionalProperties": mappingValue,
        "description": "Key → command. Keys use Flash's key syntax (docs/mappings.md).",
      ]
      let scoped = object(properties: ["mappings": mappings])
      properties["labels"] = object(
        properties: Dictionary(
          uniqueKeysWithValues: ConfigLoader.modeLabelKeys.map {
            ($0, ["type": "string", "minLength": 1, "maxLength": 32] as [String: Any])
          }), description: comments["mode.labels"])
      properties["normal"] = object(
        properties: Dictionary(
          uniqueKeysWithValues: ConfigLoader.modeNormalKeys.map { key in
            (key, key == "mappings" ? mappings : self.key(["mode", "normal", key]))
          }), description: comments["mode.normal"])
      for scope in ["all", "insert", "command", "terminal", "hyper", "hold", "visual"] {
        properties[scope] = scoped.merging(
          comments["mode.\(scope).mappings"].map { ["description": $0] } ?? [:]
        ) { $1 }
      }
      properties["text"] = object(
        properties: [
          "enabled": key(["mode", "text", "enabled"]),
          "mappings": mappings.merging(
            comments["mode.text.mappings"].map { ["description": $0] } ?? [:]
          ) { $1 },
        ], description: comments["mode.text"])
      let appText = object(
        properties: [
          "enabled": key(["mode", "apps", "*", "text", "enabled"]),
          "mappings": mappings,
        ],
        description: "enabled = true engages this app's fields although a plugin declared it "
          + "an editor with its own text editing; false never engages them. Its text mappings "
          + "share this table.")
      properties["apps"] = map(
        of: object(
          properties: Dictionary(
            uniqueKeysWithValues: [
              "all", "normal", "insert", "command", "terminal", "hyper", "hold", "visual",
            ].map { ($0, scoped) } + [("text", appText)]),
          description: "Mappings for one exact bundle ID, by mode scope, and its text switch."),
        description: comments["mode.apps"])
      properties["layers"] = map(
        of: object(
          properties: [
            "label": ["type": "string", "minLength": 1, "maxLength": 32],
            "sticky": ["type": "boolean"],
            "mappings": mappings,
          ]), description: comments["mode.layers"])
      return properties
    }
  }

  static func inferred(_ value: Any) -> [String: Any] {
    switch value {
    case is Bool: return ["type": "boolean"]
    case is Int: return ["type": "integer"]
    case is Double: return ["type": "number"]
    case let string as String:
      return string.range(of: colorPattern, options: .regularExpression) != nil
        ? ["type": "string", "pattern": colorPattern] : ["type": "string"]
    case let array as [Any]:
      return ["type": "array", "items": array.first.map(inferred) ?? [:]]
    case is [String: Any]: return ["type": "object"]
    default: return [:]
    }
  }

  static func plain(_ value: any TOMLValueConvertible) -> Any {
    switch value.type {
    case .table:
      var result: [String: Any] = [:]
      for (key, child) in value.table ?? [:] { result[key] = plain(child) }
      return result
    case .array: return (value.array ?? []).map(plain)
    case .string: return value.string ?? ""
    case .int: return value.int ?? 0
    case .double: return value.double ?? 0
    case .bool: return value.bool ?? false
    case .date, .time, .dateTime: return "\(value)"
    }
  }

  static func comments(in text: String) -> [String: String] {
    var result: [String: String] = [:]
    var table: [String] = []
    var block: [String] = []
    let keyLine = try? NSRegularExpression(pattern: #"^("[^"]+"|[A-Za-z0-9_-]+)\s*="#)
    for raw in text.components(separatedBy: "\n") {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("#:") { continue }
      if line.hasPrefix("#") {
        let comment = line.dropFirst().trimmingCharacters(in: .whitespaces)
        let isExample =
          comment.hasPrefix("[") || comment.hasPrefix("]")
          || keyLine?.firstMatch(in: comment, range: NSRange(comment.startIndex..., in: comment))
            != nil
        if isExample { block = [] } else if !comment.isEmpty { block.append(comment) }
        continue
      }
      defer { block = [] }
      if line.hasPrefix("[") {
        let name = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        table = name.split(separator: ".").map {
          String($0).trimmingCharacters(in: .init(charactersIn: "\""))
        }
        if !block.isEmpty { result[table.joined(separator: ".")] = block.joined(separator: " ") }
        continue
      }
      guard let match = keyLine?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
        let range = Range(match.range(at: 1), in: line), !block.isEmpty
      else { continue }
      let key = line[range].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
      result[(table + [key]).joined(separator: ".")] = block.joined(separator: " ")
    }
    return result
  }
}

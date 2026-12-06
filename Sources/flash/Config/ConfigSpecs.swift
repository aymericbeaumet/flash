import FlashCore
import Foundation
import TOMLKit

/// Single-source-of-truth declarative field tables for every config section.
extension ConfigLoader {
  private static var strSchema: [String: Any] { ["type": "string"] }
  private static var intSchema: [String: Any] { ["type": "integer"] }
  private static var strListSchema: [String: Any] { ["type": "array", "items": strSchema] }

  static let appFields: [ConfigField<Config.App>] = [
    .bool("menu_bar_icon", \.menuBarIcon, json: .omit),
    .bool("autostart", \.autostart, json: .omit),
    .string(
      "keyboard_layout", \.keyboardLayout, validate: { KeyboardLayout.Setting($0) != nil },
      message: {
        "\($0) must be \"auto\" or an input-source ID such as \"com.apple.keylayout.US\""
      }, json: .omit),
    .enumCase(
      "updates", \.updates, message: { "\($0) must be \"install\", \"check\" or \"off\"" },
      json: .omit),
    .bool("hide_from_capture", \.hideFromCapture, json: .omit),
  ]

  static let keyboardFields: [ConfigField<Config.Keyboard>] = [
    .string(
      "layout", \.layout, validate: { Alphabet.layouts[$0.lowercased()] != nil },
      transform: { $0.lowercased() },
      message: { "\($0) must be one of \(Alphabet.layoutNames.joined(separator: ", "))" },
      schema: ["type": "string", "enum": Alphabet.layoutNames])
  ]

  static let dictationScalarFields: [ConfigField<Config.Dictation>] = [
    .bool("enabled", \.enabled, schema: true),
    .stringArray(
      "microphones", \.microphones,
      message: { "\($0) must be an array of microphone names, model UIDs or UIDs" },
      schema: strListSchema),
    .stringArray(
      "vocabulary", \.vocabulary,
      message: { "\($0) must be an array of strings" },
      schema: strListSchema),
    .string(
      "model_dir", \.modelDir,
      validate: { !$0.trimmed.isEmpty },
      message: { "\($0) must be a non-empty directory path" },
      schema: strSchema),
    .bool("enhance", \.enhance, schema: true),
    .bool("prewarm", \.prewarm, schema: true),
    .bool("sounds", \.sounds, schema: true),
  ]

  static let debugFields: [ConfigField<Config.Debug>] = [
    .bool("show_hints_bounds", \.showHintsBounds, env: true),
    .hexColor("hints_bounds_bg", \.hintsBoundsBG, env: true),
    .hexColor("hints_bounds_fg", \.hintsBoundsFG, env: true),
    .custom(
      "log_level", env: .string,
      schema: ["type": "string", "enum": ["trace", "debug", "info", "warn", "error", "fatal"]],
      json: { $0.logLevel.name },
      apply: { raw, dotted, loc, debug, config in
        guard let text = raw.string, let lvl = FlashLog.Level.parse(text) else {
          config.addDiagnostic(
            "\(dotted) must be one of: trace, debug, info, warn, error, fatal", location: loc)
          return false
        }
        debug.logLevel = lvl
        return true
      }),
    .bool("http_inspector_enabled", \.httpInspectorEnabled),
    .string(
      "http_inspector_host", \.httpInspectorHost,
      validate: { ["localhost", "127.0.0.1", "::1"].contains($0) },
      message: { "\($0) must be \"localhost\", \"127.0.0.1\", or \"::1\"" }),
    .int("http_inspector_port", \.httpInspectorPort, range: 1...65535, inRangeStyle: true),
  ]

  static let hintsFields: [ConfigField<Config.Hints>] = [
    .string(
      "keys", \.keys, validate: { !$0.trimmed.isEmpty && Alphabet.resolve($0).warning == nil },
      message: {
        "\($0) must be a layout selector like \"<qwerty_homerow+qwerty_toprow>\" or a string of ASCII letters"
      }, env: true, json: .omit),
    .int("min_length", \.minLength, range: 1...8, env: true),
    .custom("magic_modifiers", env: .strings) { raw, dotted, loc, hints, config in
      guard let value = stringArrayValue(raw) else {
        config.addDiagnostic("\(dotted) must be an array of strings", location: loc)
        return false
      }
      let unknown = KeyModifier.parseList(value).unknown
      if !unknown.isEmpty {
        config.addDiagnostic(
          "\(dotted): unknown modifier(s) \(unknown.joined(separator: ", ")) (use cmd/ctrl/alt/shift)",
          location: loc)
      }
      let unknownSet = Set(unknown)
      hints.magicModifiers = value.filter { !unknownSet.contains($0) }
      return true
    },
    .string(
      "key_priority", \.keyPriority,
      validate: {
        let keys = Alphabet.priorityKeys($0)
        return keys.count == $0.filter { !$0.isWhitespace }.count
          && keys.allSatisfy { $0.isASCII && ($0.isLetter || $0 == ";" || $0 == "'") }
      },
      message: { "\($0) must be a string of hint keys, best first (no repeats)" }),
    .enumCase(
      "label_order", \.labelOrder,
      message: { "\($0) must be \"reading\", \"center\" or \"zones\"" }),
    .enumCase(
      "grid_style", \.gridStyle,
      message: { "\($0) must be \"grid\" or \"bisect\"" }),
    .bool("pointer_follows_focus", \.pointerFollowsFocus),
    .int("pointer_step", \.pointerStep, range: 1...500),
    .int("pointer_acceleration", \.pointerAcceleration, range: 0...100),
    .int("pointer_max_step", \.pointerMaxStep, range: 1...1000),
    .int("mouse_grid_steps", \.mouseGridSteps, range: 2...6),
    .double("mouse_grid_opacity", \.mouseGridOpacity, range: 0.0...1.0, bounds: "0.0 and 1.0"),
    .custom("mouse_grid_keys", schema: strListSchema) { raw, dotted, loc, hints, config in
      guard let value = stringArrayValue(raw) else {
        config.addDiagnostic(
          "\(dotted) must be an array of strings, one per keyboard row", location: loc)
        return false
      }
      if let problem = MouseGridKeys.problem(in: value) {
        config.addDiagnostic(problem.message, location: loc)
        return false
      }
      hints.mouseGridKeys = value
      return true
    },
    .bool("mouse_grid_cursor_follow", \.mouseGridCursorFollow),
    .bool("mouse_grid_preview", \.mouseGridPreview),
    .bool("restore_pointer", \.restorePointer),
    .bool("ocr_fallback", \.ocrFallback, schema: true),
    .enumCase(
      "ocr_recognition_level", \.ocrRecognitionLevel,
      message: { "\($0) must be \"fast\" or \"accurate\"" }),
  ]

  static let overlayFields: [ConfigField<Config.Overlay>] = [
    .double("font_size", \.fontSize, range: 1...200, env: true),
    .hexColor("hint_fg", \.hintFG, env: true),
    .hexColor("hint_bg_top", \.hintBGTop, env: true),
    .hexColor("hint_bg_bottom", \.hintBGBottom, env: true),
    .hexColor("hint_border", \.hintBorder, env: true),
    .hexColor("important_hint_fg", \.importantHintFG, env: true, json: .omit),
    .hexColor("important_hint_bg_top", \.importantHintBGTop, env: true, json: .omit),
    .hexColor("important_hint_bg_bottom", \.importantHintBGBottom, env: true, json: .omit),
    .hexColor("important_hint_border", \.importantHintBorder, env: true, json: .omit),
    .bool("window_border", \.windowBorder, json: .omit),
    .double(
      "window_border_size", \.windowBorderSize, range: 0...20,
      unit: "points; 0 keeps the per-mode defaults", json: .omit),
    .hexColor(
      "window_border_color", \.windowBorderColor, allowEmpty: "empty keeps the per-mode colors",
      json: .omit),
    .double(
      "alert_duration", \.alertDuration, range: 0.2...30.0, unit: "seconds", bounds: "0.2 and 30",
      json: .omit),
    .int("banner_duration_ms", \.bannerDurationMs, range: 100...10_000, unit: "ms", json: .omit),
    .enumCase("hint_placement", \.hintPlacement),
    .bool("click_feedback", \.clickFeedback),
  ]

  static let darkOverlayFields: [ConfigField<Config.Overlay.DarkHintColors>] = [
    ("hint_fg", \.hintFG), ("hint_bg_top", \.hintBGTop), ("hint_bg_bottom", \.hintBGBottom),
    ("hint_border", \.hintBorder), ("important_hint_fg", \.importantHintFG),
    ("important_hint_bg_top", \.importantHintBGTop),
    ("important_hint_bg_bottom", \.importantHintBGBottom),
    ("important_hint_border", \.importantHintBorder),
  ].map { .hexColor($0.0, $0.1, allowEmpty: "empty keeps overlay.\($0.0)") }

  static let flashlightFields: [ConfigField<Config.Flashlight>] = [
    .stringArray(
      "ignored_apps", \.ignoredApps, message: { "\($0) must be an array of strings" }, env: true,
      schema: strListSchema),
    .custom("app_directories", schema: strListSchema) { raw, dotted, loc, fl, config in
      guard let value = stringArrayValue(raw) else {
        config.addDiagnostic("\(dotted) must be an array of directory paths", location: loc)
        return false
      }
      guard !value.isEmpty else {
        config.addDiagnostic(
          "\(dotted) must not be empty (remove the key to use the defaults)", location: loc)
        return false
      }
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      let roots = value.filter {
        let p = ($0 as NSString).expandingTildeInPath
        return p == "/" || p == home
      }
      guard roots.isEmpty else {
        config.addDiagnostic(
          "\(dotted) must not include a filesystem root or the bare home directory: "
            + roots.joined(separator: ", "), location: loc)
        return false
      }
      fl.appDirectories = value
      return true
    },
    .int("suggestion_count", \.suggestionCount, range: 1...100, env: true),
    .int("precedence_alive_bonus", \.precedenceAliveBonus, range: 0...precedenceBound),
    .double(
      "frecency_half_life_days", \.frecencyHalfLifeDays, range: 0.5...365.0,
      bounds: "0.5 and 365", json: .omit),
    .int("frecency_max_boost", \.frecencyMaxBoost, range: 0...10_000, unit: "0 = off", json: .omit),
    .int("live_query_timeout_ms", \.liveQueryTimeoutMs, range: 50...5_000, unit: "ms", json: .omit),
  ]

  static let modeScalarFields: [ConfigField<Config.Mode>] = [
    .int("sequence_timeout_ms", \.sequenceTimeoutMs, range: 0...10_000, unit: "ms", json: .omit),
    .int("which_key_ms", \.whichKeyMs, range: 0...10_000, unit: "ms; 0 turns it off", json: .omit),
    .int("scroll_step", \.scrollStep, range: 10...500, unit: "pixels", json: .omit),
    .int("scroll_step_lines", \.scrollStepLines, range: 1...1000, unit: "lines", json: .omit),
    .int("scroll_page_lines", \.scrollPageLines, range: 1...1000, unit: "lines", json: .omit),
    .int(
      "move_page_lines", \.movePageLines, range: 1...200, unit: "arrows", json: .omit,
      schema: ["type": "integer", "minimum": 1, "maximum": 200]),
    .int(
      "scroll_smooth_ms", \.scrollSmoothMs, range: 0...SmoothScroll.maxDurationMs,
      unit: "ms; 0 scrolls at once"),
    .int("click_hold_ms", \.clickHoldMs, range: 0...200, unit: "ms", json: .omit),
    .int("send_key_interval_ms", \.sendKeyIntervalMs, range: 0...500, unit: "ms", json: .omit),
  ]

  static let pluginsScalarFields: [ConfigField<Config.Plugins>] = [
    .bool("watching_enabled", \.watchingEnabled),
    .int(
      "install_timeout", \.installTimeoutSeconds, range: 10...1_800, unit: "seconds", json: .omit),
    .int("startup_timeout", \.startupTimeoutSeconds, range: 1...120, unit: "seconds", json: .omit),
  ]

  static let popupStyleFields: [ConfigField<Config.PopupStyle>] = [
    .hexColor("fg", \.foreground, requireHash: true, schema: true),
    .hexColor("bg", \.background, requireHash: true, schema: true),
    .hexColor("border", \.borderColor, requireHash: true, schema: true),
    .double("border_size", \.borderWidth, range: 0...12, unit: "points"),
    .double("corner_radius", \.cornerRadius, range: 0...64, unit: "points"),
    .double("padding", \.padding, range: 0...64, unit: "points"),
    .double("min_width", \.minWidth, range: 80...2_000, unit: "points"),
    .double("max_width", \.maxWidth, range: 80...2_000, unit: "points"),
    .double("offset", \.offset, range: 0...64, unit: "points"),
  ]

  static let widgetFields: [ConfigField<Config.Widget>] = [
    .bool("enabled", \.enabled, schema: true),
    .custom(
      "template", schema: strSchema, json: { $0.template.template },
      apply: { raw, dotted, loc, widget, config in
        guard let text = raw.string else {
          config.addDiagnostic("\(dotted) must be a template string", location: loc)
          return false
        }
        widget.template.template = text.replacingOccurrences(of: "\r\n", with: "\n")
        return true
      }),
    .custom(
      "screen",
      schema: ["anyOf": [["type": "string", "enum": ["primary", "all"]], intSchema]]
    ) { raw, dotted, loc, widget, config in
      let parsed: Config.Widget.Screen? =
        switch (raw.string?.lowercased(), raw.int) {
        case ("primary", _): .primary
        case ("all", _): .all
        case (nil, let i?) where (1...64).contains(i): .index(i)
        default: nil
        }
      guard let parsed else {
        config.addDiagnostic(
          "\(dotted) must be \"primary\", \"all\" or a display number from 1 "
            + "(displays count left to right)", location: loc)
        return false
      }
      widget.screen = parsed
      return true
    },
    .enumCase(
      "anchor", \.anchor,
      message: {
        "\($0) must be one of "
          + Config.Widget.Anchor.allCases.map(\.rawValue).joined(separator: ", ")
      }),
    .double("gap_x", \.gapX, range: 0...4_096, unit: "points", json: .omit, schema: true),
    .double("gap_y", \.gapY, range: 0...4_096, unit: "points", json: .omit, schema: true),
    .int("columns", \.columns, range: 0...1_000, unit: "0 fits the content", schema: intSchema),
    .int("max_columns", \.maxColumns, range: 1...1_000, json: .omit, schema: intSchema),
    .custom("font", schema: strSchema) { raw, dotted, loc, widget, config in
      guard let value = raw.string else {
        config.addDiagnostic("\(dotted) must be a font name string", location: loc)
        return false
      }
      widget.font = value
      if StatusWidgetFont.resolve(name: value, size: 13) == nil {
        config.addDiagnostic(
          "\(dotted) '\(value)' is not an installed monospaced font; using the system monospaced font",
          location: loc)
      }
      return true
    },
    .double("font_size", \.fontSize, range: 6...200, unit: "points", json: .omit, schema: true),
    .double(
      "line_spacing", \.lineSpacing, range: 0...200, unit: "points", json: .omit, schema: true),
    .hexColor("fg", \.foreground, requireHash: true, rgbOnly: true, json: .omit, schema: true),
    .hexColor("bg", \.background, requireHash: true, json: .omit, schema: true),
    .hexColor("border", \.border, requireHash: true, json: .omit, schema: true),
    .double("border_size", \.borderSize, range: 0...64, unit: "points", json: .omit, schema: true),
    .double(
      "corner_radius", \.cornerRadius, range: 0...200, unit: "points", json: .omit, schema: true),
    .double("padding", \.padding, range: 0...200, unit: "points", json: .omit, schema: true),
    .intAsDouble(
      "interval", \.intervalSeconds, range: 0...86_400,
      unit: "seconds; 0 follows statusbar.interval", schema: true),
    .bool("hide_from_capture", \.hideFromCapture, json: .omit, schema: true),
  ]

  static let monitorScalarFields: [ConfigField<Config.Monitor>] = [
    .bool("enabled", \.enabled),
    .string(
      "value", \.value, validate: { !$0.isEmpty },
      message: { "\($0) must be a non-empty status format string" }),
    .string("message", \.message, message: { "\($0) must be a status format string" }),
    .string(
      "detail", \.detail, message: { "\($0) must be a status format string" }, json: .omit,
      schema: strSchema),
    .enumCase("direction", \.direction, message: { "\($0) must be \"above\" or \"below\"" }),
    .intAsDouble("interval", \.intervalSeconds, range: 1...86_400, unit: "seconds"),
    .string(
      "app", \.app, validate: { !$0.isEmpty }, message: { "\($0) must be a bundle identifier" },
      schema: strSchema),
    .bool("alert", \.alert, schema: true),
    .bool("notify", \.notify, json: .omit, schema: true),
    .intAsOptional(
      "timeout", \.timeoutSeconds, range: MonitorRunDefaults.timeoutRange, unit: "seconds",
      json: .custom { $0.timeout }, schema: true),
    .intAsOptional(
      "idle", \.idleSeconds, range: IdleWatch.secondsRange, unit: "seconds", schema: true),
    .intAsOptional(
      "cooldown", \.cooldownSeconds, range: MonitorRunDefaults.cooldownRange, unit: "seconds",
      json: .custom { $0.cooldown }, schema: true),
  ]

  static let statusBarScalarFields: [ConfigField<Config.StatusBar>] = [
    .bool("enabled", \.enabled),
    .custom(
      "template", json: { $0.template.template },
      apply: { raw, dotted, loc, bar, config in
        guard let value = raw.string else {
          config.addDiagnostic("\(dotted) must be a quoted template string", location: loc)
          return false
        }
        bar.template.template = value
        return true
      }),
    .custom(
      "monitor",
      schema: [
        "anyOf": [
          ["type": "string", "enum": ["all", "primary"]],
          ["type": "integer", "minimum": 1, "maximum": 64],
        ]
      ],
      apply: { raw, dotted, loc, bar, config in
        let parsed: Config.StatusBar.Monitor? =
          switch (raw.string?.lowercased(), raw.int) {
          case ("all", _): .all
          case ("primary", _): .primary
          case (nil, let i?) where (1...64).contains(i): .index(i)
          default: nil
          }
        guard let parsed else {
          config.addDiagnostic(
            "\(dotted) must be \"all\", \"primary\" or a display number from 1 "
              + "(displays count left to right)", location: loc)
          return false
        }
        bar.monitor = parsed
        return true
      }),
    .intAsDouble(
      "interval", \.refreshIntervalSeconds, range: 0...86_400,
      unit: "seconds; 0 disables polling", json: .omit),
    .double("font_size", \.fontSize, range: 8...32, unit: "points", json: .omit),
    .double(
      "command_timeout", \.commandTimeoutSeconds, range: 1...60, unit: "seconds", json: .omit),
    .double("notch_margin", \.notchMargin, range: 0...64, unit: "points", json: .omit),
    .stringArray(
      "link_schemes", \.linkSchemes,
      validate: { $0.allSatisfy(StatusLinkPolicy.isSchemeName) && Set($0).count == $0.count },
      message: {
        "\($0) must be an array of lowercase URL scheme names "
          + "(\"slack\", \"x-apple.systempreferences\"), each once; http, https and mailto "
          + "are always allowed"
      }, json: .omit,
      schema: [
        "type": "array", "uniqueItems": true,
        "items": ["type": "string", "pattern": "^[a-z][a-z0-9+.-]*$"],
      ]),
  ]

  static let telemetryReceiverFields: [ConfigField<Config.Telemetry.Receiver>] = [
    .bool("enabled", \.enabled),
    .int("port", \.port, range: 1...65535, inRangeStyle: true),
    .string(
      "token", \.token,
      validate: {
        $0.utf8.count <= 1024
          && !$0.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0)
              || CharacterSet.controlCharacters.contains($0)
          }
      },
      message: { "\($0) must be printable text of at most 1024 bytes, without spaces" },
      json: .custom { !$0.token.isEmpty }, schema: strSchema),
    .int("max_series", \.maxSeries, range: 1...10_000, inRangeStyle: true),
    .int("max_points", \.maxPoints, range: 2...1000, inRangeStyle: true),
    .int("max_logs", \.maxLogs, range: 0...100_000, inRangeStyle: true),
    .int("max_spans", \.maxSpans, range: 0...100_000, inRangeStyle: true),
  ]

  static let telemetryExporterScalarFields: [ConfigField<Config.Telemetry.Exporter>] = [
    .string(
      "endpoint", \.endpoint, validate: { $0.isEmpty || isValidExportEndpoint($0) },
      message: {
        "\($0) must be empty or an http(s) URL with a host and no credentials, query or fragment"
      }),
    .enumCase(
      "protocol", \.encoding, message: { "\($0) must be \"http/json\"" }),
    .custom(
      "compression", schema: ["type": "string", "enum": ["none", "gzip"]],
      json: { $0.gzip ? "gzip" : "none" },
      apply: { raw, dotted, loc, exporter, config in
        guard let text = raw.string, ["none", "gzip"].contains(text) else {
          config.addDiagnostic("\(dotted) must be \"none\" or \"gzip\"", location: loc)
          return false
        }
        exporter.gzip = text == "gzip"
        return true
      }),
    .string(
      "service_name", \.serviceName, validate: { !$0.isEmpty && $0.utf8.count <= 255 },
      message: { "\($0) must be a non-empty string of at most 255 bytes" }),
    .int("interval", \.intervalSeconds, range: 1...3600, unit: "seconds"),
  ]

  static let startupScalarFields: [ConfigField<Config.Startup>] = [
    .int(
      "timeout", \.timeoutSeconds, range: MonitorRunDefaults.timeoutRange,
      unit: "seconds per command")
  ]

  static let popupStyleKeys = Set(popupStyleFields.map(\.key))
  static let widgetKeys = Set(widgetFields.map(\.key))
  static let monitorKeys = Set(monitorScalarFields.map(\.key)).union([
    "warning", "error", "event", "usb", "at", "days", "run",
  ])
  static let telemetryReceiverKeys = Set(telemetryReceiverFields.map(\.key))
  static let telemetryExporterKeys = Set(telemetryExporterScalarFields.map(\.key))
    .union(["headers", "signals"])
  static let pluginsSettingKeys = Set(pluginsScalarFields.map(\.key))
    .union(["enabled", "third_party"])

  static let sectionKeys: [String: Set<String>] = [
    "app": Set(appFields.map(\.key)),
    "keyboard": Set(keyboardFields.map(\.key)),
    "dictation": Set(dictationScalarFields.map(\.key)).union(["replacements"]),
    "hints": Set(hintsFields.map(\.key)),
    "plugins": pluginsSettingKeys,
    "statusbar": Set(statusBarScalarFields.map(\.key)).union(["click", "modules", "sources"]),
    "flashlight": Set(flashlightFields.map(\.key)).union(["aliases", "bangs", "precedence"]),
    "mode": Set(modeScalarFields.map(\.key)).union([
      "labels", "normal", "all", "insert", "command", "terminal", "hyper", "hold", "text",
      "visual", "apps", "layers",
    ]),
    "overlay": Set(overlayFields.map(\.key)).union(["dark"]),
    "debug": Set(debugFields.map(\.key)),
    "startup": Set(startupScalarFields.map(\.key)).union(["run"]),
  ]

  static let environmentFields: [ConfigEnvField] =
    envFields("hints", hintsFields) + envFields("overlay", overlayFields)
    + envFields("flashlight", flashlightFields) + envFields("debug", debugFields)

  static var fieldSchemaTypes: [String: [String: Any]] {
    [
      schemaTypes("app", appFields), schemaTypes("keyboard", keyboardFields),
      schemaTypes("dictation", dictationScalarFields),
      schemaTypes("debug", debugFields),
      schemaTypes("hints", hintsFields), schemaTypes("overlay", overlayFields),
      schemaTypes("flashlight", flashlightFields), schemaTypes("mode", modeScalarFields),
      schemaTypes("popup", popupStyleFields), schemaTypes("widgets.*", widgetFields),
      schemaTypes("monitors.*", monitorScalarFields),
      schemaTypes("statusbar", statusBarScalarFields),
      schemaTypes("telemetry.receiver", telemetryReceiverFields),
      schemaTypes("telemetry.exporter", telemetryExporterScalarFields),
    ].reduce(into: [:]) { $0.merge($1) { _, new in new } }
  }
}

import FlashCore
import Foundation
import TOMLKit

/// `[popup]`, `[popup.<name>]` and `[widgets.<name>]`.
extension ConfigLoader {
  static let textPopupKeys: Set<String> = ["text"]
  static let terminalPopupKeys: Set<String> = [
    "command", "cwd", "env", "size", "persistent", "pause_hidden",
  ]

  static func applyPopups(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, sourceURL: URL?,
    into config: inout Config
  ) {
    guard let table else { return }
    for (key, value) in table {
      if let definition = value.table {
        applyPopup(
          named: key, definition, locations: locations, sourceURL: sourceURL, into: &config)
      } else if value.array != nil {
        config.addDiagnostic(
          "popup.\(key) must be a style value or a [popup.\(key)] table",
          location: locations.location(for: ["popup", key]))
      } else if !popupStyleKeys.contains(key) {
        let suggestion =
          closestKnownKey(to: key, in: popupStyleKeys).map { " — did you mean '\($0)'?" }
          ?? "; a named popup is a table: [popup.\(key)] with text = \"…\" or command = [...]"
        config.addDiagnostic(
          "unknown config key 'popup.\(key)'\(suggestion)",
          location: locations.location(for: ["popup", key]))
      }
    }
    applyFields(
      popupStyleFields, from: table, path: ["popup"], locations: locations, into: &config,
      section: \.popupStyle)
  }

  private static func applyPopup(
    named name: String, _ definition: TOMLTable, locations: ConfigSourceLocationIndex,
    sourceURL: URL?, into config: inout Config
  ) {
    let dotted = "popup.\(name)"
    let location = locations.location(for: ["popup", name])
    guard isValidConfigIdentifier(name) else {
      config.addDiagnostic(
        "popup name '\(name)' must use only letters, digits, '_' and '-'", location: location)
      return
    }
    func invalid(_ message: String, at key: String? = nil) {
      config.addDiagnostic(
        "\(dotted)\(message)",
        location: key.flatMap { locations.location(for: ["popup", name, $0]) } ?? location)
      config.invalidPopupNames.insert(name)
    }
    let isText = definition["text"] != nil
    guard isText != (definition["command"] != nil) else {
      invalid(" must set exactly one of text (a status format) or command (an argv array)")
      return
    }
    let allowed = isText ? textPopupKeys : terminalPopupKeys
    if let key = definition.keys.sorted().first(where: { !allowed.contains($0) }) {
      let suggestion =
        isText
        ? terminalPopupKeys.contains(key)
          ? " (\(key) belongs to command popups; a text popup takes only text)" : ""
        : closestKnownKey(to: key, in: allowed).map { " — did you mean '\($0)'?" } ?? ""
      invalid(": unknown key '\(key)'\(suggestion)", at: key)
      return
    }
    if isText {
      guard let text = definition["text"]?.string else {
        invalid(".text must be a status format string", at: "text")
        return
      }
      config.popups[name] = .text(FlashStatusBarTemplate(template: text, variables: []))
      config.popupSourceURLs[name] = sourceURL
      config.recordLocation(
        path: dotted, location: locations.location(for: ["popup", name, "text"]))
      config.invalidPopupNames.remove(name)
      return
    }
    var size = Config.PopupSize.default
    if let value = definition["size"] {
      guard let raw = value.string, let parsed = Config.PopupSize(raw) else {
        invalid(
          ".size must be \"COLUMNSxROWS\", each side a cell count from 1 to 1000 or a "
            + "percentage of the screen from 1% to 100% (a fraction is allowed), "
            + "like \"100x28\", \"90%x85%\" or \"78.615%x78.615%\"",
          at: "size")
        return
      }
      size = parsed
    }
    guard definition["persistent"] == nil || definition["persistent"]?.bool != nil else {
      invalid(".persistent must be true or false", at: "persistent")
      return
    }
    guard definition["pause_hidden"] == nil || definition["pause_hidden"]?.bool != nil else {
      invalid(".pause_hidden must be true or false", at: "pause_hidden")
      return
    }
    let persistent = definition["persistent"]?.bool == true
    let pauseHidden = definition["pause_hidden"]?.bool == true
    guard persistent || !pauseHidden else {
      invalid(
        ".pause_hidden needs persistent = true: a fresh popup's process stops when it hides",
        at: "pause_hidden")
      return
    }
    guard
      let parsed = parseStatusProcess(
        definition, path: dotted, sourceURL: sourceURL, allowedKeys: terminalPopupKeys,
        directoryKey: "cwd", location: location, into: &config)
    else {
      config.invalidPopupNames.insert(name)
      return
    }
    config.popups[name] = .terminal(
      Config.Terminal(
        command: parsed.command, workingDirectory: parsed.workingDirectory,
        environment: parsed.environment, size: size,
        lifecycle: persistent ? .persistent : .fresh, pauseHidden: pauseHidden))
    config.popupSourceURLs.removeValue(forKey: name)
    config.invalidPopupNames.remove(name)
    config.recordLocation(path: dotted, location: location)
  }

  static func applyWidgets(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, into config: inout Config
  ) {
    guard let table else { return }
    for (name, value) in table {
      let path = ["widgets", name]
      let dotted = "widgets.\(name)"
      guard isValidConfigIdentifier(name) else {
        config.addDiagnostic(
          "widget name '\(name)' must use only letters, digits, '_' and '-'",
          location: locations.location(for: path))
        continue
      }
      guard let definition = value.table else {
        config.addDiagnostic(
          "\(dotted) must be a table of keys ([\(dotted)] on its own line)",
          location: locations.location(for: path))
        continue
      }
      warnUnknownKeys(
        in: definition, known: widgetKeys, path: path, locations: locations, into: &config)
      var widget = config.widgets[name] ?? Config.Widget()
      applyFields(
        widgetFields, from: definition, path: path, locations: locations, into: &widget,
        config: &config)
      config.widgets[name] = widget
    }
  }
}

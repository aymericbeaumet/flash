import FlashCore
import Foundation
import TOMLKit

/// `[monitors.<name>]` and `[startup]`.
extension ConfigLoader {
  static func applyStartup(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, sourceURL: URL?,
    into config: inout Config
  ) {
    guard let table else { return }
    if let raw = table["run"] {
      let location = locations.location(for: ["startup", "run"])
      if raw.array?.isEmpty == true {
        config.startup.run = []
        config.recordLocation(path: "startup.run", location: location)
      } else if let steps = parseMonitorRun(raw, sourceURL: sourceURL) {
        if steps.contains(where: { step in
          if case .flashCommand(.pluginCommand(let cmd, let sub, _)) = step {
            return cmd == "startup" && sub == "run"
          }
          return false
        }) {
          config.addDiagnostic(
            "startup.run cannot run startup run: it would start itself again", location: location)
        } else {
          config.startup.run = steps
          config.recordLocation(path: "startup.run", location: location)
        }
      } else {
        config.addDiagnostic(
          "startup.run must be a list of commands run in order, each [\"flash\", \"<topic>\", "
            + "\"<action>\", …] or an executable with its arguments ([\"killall\", \"Dock\"])",
          location: location)
      }
    }
    applyFields(
      startupScalarFields, from: table, path: ["startup"], locations: locations, into: &config,
      section: \.startup)
  }

  static func applyMonitors(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, sourceURL: URL?,
    into config: inout Config
  ) {
    guard let table else { return }
    for (name, value) in table {
      let path = ["monitors", name]
      let dotted = "monitors.\(name)"
      guard isValidConfigIdentifier(name) else {
        config.addDiagnostic(
          "monitor name '\(name)' must use only letters, digits, '_' and '-'",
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
        in: definition, known: monitorKeys, path: path, locations: locations, into: &config)
      var monitor = config.monitors[name] ?? Config.Monitor()
      applyFields(
        monitorScalarFields, from: definition, path: path, locations: locations, into: &monitor,
        config: &config)
      for (field, kp) in [("warning", \Config.Monitor.warning), ("error", \Config.Monitor.error)] {
        guard let raw = definition[field] else { continue }
        let location = locations.location(for: path + [field])
        if raw.bool == false {
          monitor[keyPath: kp] = nil
        } else if let number = raw.double ?? raw.int.map(Double.init), number.isFinite {
          monitor[keyPath: kp] = number
        } else {
          config.addDiagnostic(
            "\(dotted).\(field) must be a number, or false to remove it", location: location)
          continue
        }
        config.recordLocation(path: "\(dotted).\(field)", location: location)
      }
      func applyList<T>(
        _ field: String, message: String, parse: (String) -> T?,
        assign: ([T]) -> Void
      ) {
        guard let raw = definition[field] else { return }
        let location = locations.location(for: path + [field])
        let items = (raw.string.map { [$0] } ?? stringArrayValue(raw))?.map(parse)
        if let items, !items.isEmpty, items.allSatisfy({ $0 != nil }) {
          assign(items.compactMap { $0 })
          config.recordLocation(path: "\(dotted).\(field)", location: location)
        } else {
          config.addDiagnostic("\(dotted).\(field) \(message)", location: location)
        }
      }
      applyList(
        "event", message: "must be a host event name or glob (\"core:system.woke\"), or a list",
        parse: { $0.trimmed.isEmpty ? nil : $0 }, assign: { monitor.event = $0 })
      applyList(
        "at", message: "must be a time of day as \"HH:MM\" (\"09:55\"), or a list of them",
        parse: ClockTime.init, assign: { monitor.at = $0 })
      applyList(
        "days", message: "must be a day of the week (\"mon\" through \"sun\"), or a list of them",
        parse: Weekday.init, assign: { monitor.days = $0 })
      if let raw = definition["usb"] {
        let location = locations.location(for: path + ["usb"])
        if let filter = parseUSBDeviceFilter(
          raw, path: path + ["usb"], dotted: "\(dotted).usb", location: location,
          locations: locations, into: &config)
        {
          monitor.usb = filter
          config.recordLocation(path: "\(dotted).usb", location: location)
        }
      }
      if let raw = definition["run"] {
        let location = locations.location(for: path + ["run"])
        if raw.bool == false {
          monitor.run = []
          config.recordLocation(path: "\(dotted).run", location: location)
        } else if let steps = parseMonitorRun(raw, sourceURL: sourceURL) {
          monitor.run = steps
          config.recordLocation(path: "\(dotted).run", location: location)
        } else {
          config.addDiagnostic(
            "\(dotted).run must be a command array, [\"flash\", \"<topic>\", \"<action>\", …] "
              + "or an executable with its arguments, a list of such commands run in order, "
              + "or false to remove it",
            location: location)
        }
      }
      config.monitors[name] = monitor
    }
  }

  private static func parseUSBDeviceFilter(
    _ raw: any TOMLValueConvertible, path: [String], dotted: String,
    location: ConfigLocation?, locations: ConfigSourceLocationIndex, into config: inout Config
  ) -> USBDeviceFilter? {
    guard let table = raw.table else {
      config.addDiagnostic(
        "\(dotted) must be a table naming the device: "
          + "{ vendor_id = 0x05ac, product_id = 0x024f, name = \"Keyboard\" }, any subset",
        location: location)
      return nil
    }
    let keys = ["vendor_id", "product_id", "name"]
    var valid = true
    for key in table.keys.sorted() where !keys.contains(key) {
      config.addDiagnostic(
        "\(dotted): unknown key '\(key)'; known keys: \(keys.joined(separator: ", "))",
        location: locations.location(for: path + [key]) ?? location)
      valid = false
    }
    var filter = USBDeviceFilter()
    for (key, kp) in [
      ("vendor_id", \USBDeviceFilter.vendorID), ("product_id", \USBDeviceFilter.productID),
    ] {
      guard let value = table[key] else { continue }
      if let id = value.int, (0...0xFFFF).contains(id) {
        filter[keyPath: kp] = id
      } else {
        config.addDiagnostic(
          "\(dotted).\(key) must be an integer between 0 and 65535 (0x05ac)",
          location: locations.location(for: path + [key]) ?? location)
        valid = false
      }
    }
    if let value = table["name"] {
      if let text = value.string, !text.isEmpty {
        filter.name = text
      } else {
        config.addDiagnostic(
          "\(dotted).name must be a non-empty string, a part of the product name",
          location: locations.location(for: path + ["name"]) ?? location)
        valid = false
      }
    }
    guard valid else { return nil }
    guard !filter.isEmpty else {
      config.addDiagnostic(
        "\(dotted) must name the device: a vendor_id, a product_id or a name", location: location)
      return nil
    }
    return filter
  }

  static func parseMonitorRun(_ raw: any TOMLValueConvertible, sourceURL: URL?)
    -> [MappingCommand]?
  {
    guard let items = raw.array, !items.isEmpty else { return nil }
    guard items.allSatisfy({ $0.array != nil }) else {
      return parseMappingCommandValue(raw, sourceURL: sourceURL).map { [$0] }
    }
    var steps: [MappingCommand] = []
    for item in items {
      guard let step = parseMappingCommandValue(item, sourceURL: sourceURL) else { return nil }
      steps.append(step)
    }
    return steps
  }

  static func diagnoseMonitors(into config: inout Config) {
    for name in config.monitors.keys.sorted() {
      guard let monitor = config.monitors[name], monitor.enabled, let problem = monitor.problem
      else { continue }
      let location = [
        "value", "event", "warning", "error", "run", "app", "usb", "direction", "timeout",
        "cooldown", "notify", "enabled",
      ].compactMap { config.valueLocations["monitors.\(name).\($0)"] }.first
      config.addDiagnostic("monitors.\(name)\(problem)", location: location)
    }
  }
}

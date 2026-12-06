import FlashCore
import Foundation
import TOMLKit

/// `[telemetry]`: the receiver and the exporter.
extension ConfigLoader {
  static let reservedTelemetryHeaders: Set<String> = [
    "content-type", "content-length", "content-encoding", "transfer-encoding", "host",
    "connection", "user-agent",
  ]

  static func applyTelemetry(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, into config: inout Config
  ) {
    guard let table else { return }
    warnUnknownKeys(
      in: table, known: ["receiver", "exporter"], path: ["telemetry"], locations: locations,
      into: &config)
    if let value = table["receiver"] {
      if let receiver = value.table {
        warnUnknownKeys(
          in: receiver, known: telemetryReceiverKeys, path: ["telemetry", "receiver"],
          locations: locations, into: &config)
        applyFields(
          telemetryReceiverFields, from: receiver, path: ["telemetry", "receiver"],
          locations: locations, into: &config, section: \.telemetry.receiver)
      } else {
        config.addDiagnostic(
          "telemetry.receiver must be a table ([telemetry.receiver] on its own line)",
          location: locations.location(for: ["telemetry", "receiver"]))
      }
    }
    if let value = table["exporter"] {
      if let exporter = value.table {
        applyTelemetryExporter(exporter, locations: locations, into: &config)
      } else {
        config.addDiagnostic(
          "telemetry.exporter must be a table ([telemetry.exporter] on its own line)",
          location: locations.location(for: ["telemetry", "exporter"]))
      }
    }
  }

  private static func applyTelemetryExporter(
    _ table: TOMLTable, locations: ConfigSourceLocationIndex, into config: inout Config
  ) {
    let path = ["telemetry", "exporter"]
    warnUnknownKeys(
      in: table, known: telemetryExporterKeys, path: path, locations: locations, into: &config)
    applyFields(
      telemetryExporterScalarFields, from: table, path: path, locations: locations, into: &config,
      section: \.telemetry.exporter)
    if let value = table["headers"] {
      let location = locations.location(for: path + ["headers"])
      if let headers = stringTableValue(value),
        headers.allSatisfy({ isValidHeaderName($0.key) && isValidHeaderValue($0.value) }),
        headers.keys.allSatisfy({ !reservedTelemetryHeaders.contains($0.lowercased()) })
      {
        config.telemetry.exporter.headers = headers
        config.recordLocation(path: "telemetry.exporter.headers", location: location)
      } else {
        config.addDiagnostic(
          "telemetry.exporter.headers must be a table of header names to string values "
            + "(no line breaks, and not \(reservedTelemetryHeaders.sorted().joined(separator: ", ")))",
          location: location)
      }
    }
    if let value = table["signals"] {
      let location = locations.location(for: path + ["signals"])
      let names = stringArrayValue(value) ?? ["?"]
      let signals = names.compactMap(TelemetrySignal.init(rawValue:))
      if signals.count == names.count, Set(signals).count == signals.count {
        config.telemetry.exporter.signals = Set(signals)
        config.recordLocation(path: "telemetry.exporter.signals", location: location)
      } else {
        config.addDiagnostic(
          "telemetry.exporter.signals must be an array naming each of \"metrics\", \"logs\" "
            + "and \"traces\" at most once",
          location: location)
      }
    }
  }

  static func isValidExportEndpoint(_ raw: String) -> Bool {
    guard let components = URLParsing.components(raw),
      let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
      let host = components.host, !host.isEmpty,
      components.user == nil, components.password == nil, components.query == nil,
      components.fragment == nil
    else { return false }
    return true
  }

  static func isValidHeaderName(_ name: String) -> Bool {
    !name.isEmpty
      && name.unicodeScalars.allSatisfy {
        $0.isASCII
          && (CharacterSet.alphanumerics.contains($0)
            || "!#$%&'*+-.^_`|~".unicodeScalars.contains($0))
      }
  }

  static func isValidHeaderValue(_ value: String) -> Bool {
    value.utf8.count <= 4096
      && !value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
  }

  static func diagnoseTelemetry(into config: inout Config) {
    let telemetry = config.telemetry
    let locations = config.valueLocations
    if !telemetry.exporter.endpoint.isEmpty, let url = URLParsing.url(telemetry.exporter.endpoint),
      Config.Telemetry.targetsReceiver(url, receiver: telemetry.receiver)
    {
      config.addDiagnostic(
        "telemetry.exporter.endpoint is Flash's own receiver; the exporter stays off rather "
          + "than feed Flash's telemetry back into itself",
        location: locations["telemetry.exporter.endpoint"])
    }
    if !telemetry.exporter.endpoint.isEmpty, telemetry.exporter.signals.isEmpty {
      config.addDiagnostic(
        "telemetry.exporter.signals is empty, so the exporter has nothing to send",
        location: locations["telemetry.exporter.signals"])
    }
    if telemetry.receiver.enabled, telemetry.receiver.port == config.debug.httpInspectorPort {
      config.addDiagnostic(
        "telemetry.receiver.port \(telemetry.receiver.port) is the help server's "
          + "debug.http_inspector_port; pick another",
        location: locations["telemetry.receiver.port"])
    }
  }
}

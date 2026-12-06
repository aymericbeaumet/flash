import Foundation
import TOMLKit

extension ConfigLoader {
  /// Environment values become the final TOML layers, so all entry points use
  /// the same field validation before deriving the runtime configuration.
  static func environmentLayers(_ environment: [String: String]) -> [Layer] {
    environmentFields.compactMap { field in
      let name = "FLASH_" + field.path.replacingOccurrences(of: ".", with: "_").uppercased()
      guard let value = environment[name] else { return nil }
      return Layer(
        text: "\(field.path) = \(tomlLiteral(value, kind: field.kind))",
        diagnosticLabel: name,
        valueSource: ConfigValueSource(layer: "env", detail: name))
    }
  }

  private static func tomlLiteral(_ raw: String, kind: ConfigEnvKind) -> String {
    let value: Any
    switch kind {
    case .string: value = raw
    case .integer: value = Int(raw).map { $0 as Any } ?? raw
    case .number: value = Double(raw).flatMap { $0.isFinite ? $0 as Any : nil } ?? raw
    case .boolean: value = raw == "true" ? true : raw == "false" ? false : raw as Any
    case .strings:
      if let table = try? TOMLTable(string: "value = \(raw)"), table.keys.count == 1,
        let array = table["value"]?.array, array.allSatisfy({ $0.string != nil })
      {
        value = array.compactMap(\.string)
      } else {
        value = raw
      }
    }
    // JSON strings and arrays share TOML's basic-string escape vocabulary;
    // slash escaping stays off because TOML rejects `\/`.
    let data = try! JSONSerialization.data(
      withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self)
  }
}

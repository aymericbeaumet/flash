import FlashCore
import Foundation
import TOMLKit

enum ConfigEnvKind { case string, integer, number, boolean, strings }

struct ConfigEnvField {
  let path: String
  let kind: ConfigEnvKind
}

/// Single-source-of-truth descriptor for one key in `Section`: parsing,
/// validation, unknown-key set membership, optional `FLASH_*` env override,
/// JSON Schema node, and `resolvedConfigJSON` projection.
///
/// `@unchecked Sendable`: every instance is an immutable static descriptor
/// whose closures are pure functions and whose `schema` dictionary holds only
/// immutable JSON-schema primitives.
struct ConfigField<Section>: @unchecked Sendable {
  enum JSONPolicy {
    case `public`
    case omit
    case custom((Section) -> Any)
  }

  let key: String
  let envKind: ConfigEnvKind?
  let schema: [String: Any]?
  let apply:
    (any TOMLValueConvertible, String, ConfigLocation?, inout Section, inout Config) -> Bool
  let encodeJSON: (Section) -> Any?

  private static func project<T>(_ policy: JSONPolicy, _ read: @escaping (Section) -> T)
    -> (Section) -> Any?
  {
    switch policy {
    case .public: return { read($0) }
    case .omit: return { _ in nil }
    case .custom(let fn): return fn
    }
  }

  private static func intRule(
    _ key: String, range: ClosedRange<Int>, unit: String?, inRangeStyle: Bool,
    env: Bool, schema: [String: Any]?,
    encode: @escaping (Section) -> Any?, assign: @escaping (Int, inout Section) -> Void
  ) -> Self {
    Self(
      key: key, envKind: env ? .integer : nil, schema: schema,
      apply: { raw, dotted, location, section, config in
        guard let value = raw.int ?? raw.double.flatMap({ Int(exactly: $0) }),
          range.contains(value)
        else {
          let message =
            inRangeStyle
            ? "\(dotted) must be an integer in \(range.lowerBound)..\(range.upperBound)"
            : "\(dotted) must be an integer between \(range.lowerBound) and \(range.upperBound)"
              + (unit.map { " (\($0))" } ?? "")
          config.addDiagnostic(message, location: location)
          return false
        }
        assign(value, &section)
        return true
      }, encodeJSON: encode)
  }

  static func bool(
    _ key: String, _ kp: WritableKeyPath<Section, Bool>,
    env: Bool = false, json: JSONPolicy = .public, schema: Bool = false
  ) -> Self {
    Self(
      key: key, envKind: env ? .boolean : nil, schema: schema ? ["type": "boolean"] : nil,
      apply: { raw, dotted, location, section, config in
        guard let value = raw.bool else {
          config.addDiagnostic("\(dotted) must be true or false", location: location)
          return false
        }
        section[keyPath: kp] = value
        return true
      }, encodeJSON: project(json) { $0[keyPath: kp] })
  }

  static func int(
    _ key: String, _ kp: WritableKeyPath<Section, Int>, range: ClosedRange<Int>,
    unit: String? = nil, inRangeStyle: Bool = false, env: Bool = false,
    json: JSONPolicy = .public, schema: [String: Any]? = nil
  ) -> Self {
    intRule(
      key, range: range, unit: unit, inRangeStyle: inRangeStyle, env: env, schema: schema,
      encode: project(json) { $0[keyPath: kp] }, assign: { $1[keyPath: kp] = $0 })
  }

  static func intAsDouble(
    _ key: String, _ kp: WritableKeyPath<Section, Double>, range: ClosedRange<Int>,
    unit: String? = nil, json: JSONPolicy = .public, schema: Bool = false
  ) -> Self {
    intRule(
      key, range: range, unit: unit, inRangeStyle: false, env: false,
      schema: schema ? ["type": "integer"] : nil,
      encode: project(json) { $0[keyPath: kp] }, assign: { $1[keyPath: kp] = Double($0) })
  }

  static func intAsOptional(
    _ key: String, _ kp: WritableKeyPath<Section, Int?>, range: ClosedRange<Int>,
    unit: String? = nil, json: JSONPolicy = .omit, schema: Bool = false
  ) -> Self {
    intRule(
      key, range: range, unit: unit, inRangeStyle: false, env: false,
      schema: schema ? ["type": "integer"] : nil,
      encode: project(json) { $0[keyPath: kp] as Any? ?? NSNull() },
      assign: { $1[keyPath: kp] = $0 })
  }

  static func intAsCGFloat(
    _ key: String, _ kp: WritableKeyPath<Section, CGFloat>, range: ClosedRange<Int>,
    unit: String? = nil, json: JSONPolicy = .public
  ) -> Self {
    intRule(
      key, range: range, unit: unit, inRangeStyle: false, env: false, schema: nil,
      encode: project(json) { Int($0[keyPath: kp]) }, assign: { $1[keyPath: kp] = CGFloat($0) })
  }

  static func double(
    _ key: String, _ kp: WritableKeyPath<Section, Double>, range: ClosedRange<Double>,
    unit: String? = nil, bounds: String? = nil, env: Bool = false,
    json: JSONPolicy = .public, schema: Bool = false
  ) -> Self {
    Self(
      key: key, envKind: env ? .number : nil, schema: schema ? ["type": "number"] : nil,
      apply: { raw, dotted, location, section, config in
        guard let value = raw.double ?? raw.int.map(Double.init), range.contains(value) else {
          let fmt: (Double) -> String = { Int(exactly: $0).map(String.init) ?? String($0) }
          let span = bounds ?? "\(fmt(range.lowerBound)) and \(fmt(range.upperBound))"
          config.addDiagnostic(
            "\(dotted) must be a number between \(span)\(unit.map { " (\($0))" } ?? "")",
            location: location)
          return false
        }
        section[keyPath: kp] = value
        return true
      }, encodeJSON: project(json) { $0[keyPath: kp] })
  }

  static func hexColor(
    _ key: String, _ kp: WritableKeyPath<Section, String>, requireHash: Bool = false,
    allowEmpty: String? = nil, rgbOnly: Bool = false, env: Bool = false,
    json: JSONPolicy = .public, schema: Bool = false
  ) -> Self {
    Self(
      key: key, envKind: env ? .string : nil,
      schema: schema ? ["type": "string", "pattern": ConfigSchema.colorPattern] : nil,
      apply: { raw, dotted, location, section, config in
        let valid =
          raw.string.map { text in
            (allowEmpty != nil && text.isEmpty)
              || ((!requireHash || text.hasPrefix("#")) && (!rgbOnly || text.count == 7)
                && ConfigLoader.isValidHexColor(text))
          } ?? false
        guard valid, let text = raw.string else {
          let shape = rgbOnly ? "#RRGGBB" : "#RRGGBB or #RRGGBBAA"
          config.addDiagnostic(
            "\(dotted) must be a hex color like \(shape)\(allowEmpty.map { " (\($0))" } ?? "")",
            location: location)
          return false
        }
        section[keyPath: kp] = text
        return true
      }, encodeJSON: project(json) { $0[keyPath: kp] })
  }

  static func enumCase<T: RawRepresentable & CaseIterable>(
    _ key: String, _ kp: WritableKeyPath<Section, T>, caseInsensitive: Bool = false,
    message: ((String) -> String)? = nil, env: Bool = false, json: JSONPolicy = .public,
    emitSchema: Bool = true
  ) -> Self where T.RawValue == String {
    let values = T.allCases.map(\.rawValue)
    return Self(
      key: key, envKind: env ? .string : nil,
      schema: emitSchema ? ["type": "string", "enum": values] : nil,
      apply: { raw, dotted, location, section, config in
        guard let text = raw.string,
          let parsed = T(rawValue: caseInsensitive ? text.lowercased() : text)
        else {
          config.addDiagnostic(
            message?(dotted)
              ?? "\(dotted) must be one of " + values.map { "\"\($0)\"" }.joined(separator: ", "),
            location: location)
          return false
        }
        section[keyPath: kp] = parsed
        return true
      }, encodeJSON: project(json) { $0[keyPath: kp].rawValue })
  }

  static func string(
    _ key: String, _ kp: WritableKeyPath<Section, String>,
    validate: @escaping (String) -> Bool = { _ in true },
    transform: @escaping (String) -> String = { $0 },
    message: @escaping (String) -> String, env: Bool = false,
    json: JSONPolicy = .public, schema: [String: Any]? = nil
  ) -> Self {
    Self(
      key: key, envKind: env ? .string : nil, schema: schema,
      apply: { raw, dotted, location, section, config in
        guard let text = raw.string, validate(text) else {
          config.addDiagnostic(message(dotted), location: location)
          return false
        }
        section[keyPath: kp] = transform(text)
        return true
      }, encodeJSON: project(json) { $0[keyPath: kp] })
  }

  static func stringArray(
    _ key: String, _ kp: WritableKeyPath<Section, [String]>,
    validate: @escaping ([String]) -> Bool = { _ in true },
    message: @escaping (String) -> String, env: Bool = false,
    json: JSONPolicy = .public, schema: [String: Any]? = nil
  ) -> Self {
    Self(
      key: key, envKind: env ? .strings : nil, schema: schema,
      apply: { raw, dotted, location, section, config in
        guard let items = ConfigLoader.stringArrayValue(raw), validate(items) else {
          config.addDiagnostic(message(dotted), location: location)
          return false
        }
        section[keyPath: kp] = items
        return true
      }, encodeJSON: project(json) { $0[keyPath: kp] })
  }

  static func custom(
    _ key: String, env: ConfigEnvKind? = nil, schema: [String: Any]? = nil,
    json: @escaping (Section) -> Any? = { _ in nil },
    apply:
      @escaping (any TOMLValueConvertible, String, ConfigLocation?, inout Section, inout Config)
      -> Bool
  ) -> Self {
    Self(key: key, envKind: env, schema: schema, apply: apply, encodeJSON: json)
  }
}

/// Marker preventing `applyValue<T>` from ever inferring `T = Optional<...>`,
/// which would turn a failed `nil` parse into `.some(nil)`.
protocol ConfigScalarValue {}
extension Bool: ConfigScalarValue {}
extension Int: ConfigScalarValue {}
extension Double: ConfigScalarValue {}
extension CGFloat: ConfigScalarValue {}
extension String: ConfigScalarValue {}

extension ConfigLoader {
  static func applyFields<Section>(
    _ fields: [ConfigField<Section>], from table: TOMLTable?, path: [String],
    locations: ConfigSourceLocationIndex, into config: inout Config,
    section keyPath: WritableKeyPath<Config, Section>
  ) {
    guard let table else { return }
    var value = config[keyPath: keyPath]
    applyFields(
      fields, from: table, path: path, locations: locations, into: &value, config: &config)
    config[keyPath: keyPath] = value
  }

  static func applyFields<Section>(
    _ fields: [ConfigField<Section>], from table: TOMLTable, path: [String],
    locations: ConfigSourceLocationIndex, into value: inout Section, config: inout Config
  ) {
    for field in fields {
      guard let raw = table[field.key] else { continue }
      let fullPath = path + [field.key]
      let dotted = fullPath.joined(separator: ".")
      let location = locations.location(for: fullPath)
      if field.apply(raw, dotted, location, &value, &config) {
        config.recordLocation(path: dotted, location: location)
      }
    }
  }

  static func encodeFields<Section>(_ fields: [ConfigField<Section>], from value: Section)
    -> [String: Any]
  {
    fields.reduce(into: [:]) { out, field in
      if let encoded = field.encodeJSON(value) { out[field.key] = encoded }
    }
  }

  static func envFields<Section>(_ prefix: String, _ fields: [ConfigField<Section>])
    -> [ConfigEnvField]
  {
    fields.compactMap { f in f.envKind.map { ConfigEnvField(path: "\(prefix).\(f.key)", kind: $0) }
    }
  }

  static func schemaTypes<Section>(_ prefix: String, _ fields: [ConfigField<Section>])
    -> [String: [String: Any]]
  {
    fields.reduce(into: [:]) { out, f in if let s = f.schema { out["\(prefix).\(f.key)"] = s } }
  }

  static func isValidHexColor(_ raw: String) -> Bool {
    var s = raw.trimmingCharacters(in: .whitespaces)
    if s.isEmpty { return false }
    if s.hasPrefix("#") { s.removeFirst() }
    return (s.count == 6 || s.count == 8) && s.allSatisfy(\.isHexDigit)
  }

  /// Allows either a plain identifier (`[a-zA-Z0-9_-]+`) or a plugin-scoped
  /// preset name (`<plugin_id>.<name>`, one dot joining two identifiers) so
  /// users can enable or override plugin-declared popups, widgets, and monitors.
  static func isValidConfigIdentifier(_ name: String) -> Bool {
    guard !name.isEmpty else { return false }
    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 1 || parts.count == 2 else { return false }
    return parts.allSatisfy { part in
      !part.isEmpty
        && part.unicodeScalars.allSatisfy {
          $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }
    }
  }

  static func applyValue<T: ConfigScalarValue>(
    _ value: (any TOMLValueConvertible)?, path: [String], message: String,
    locations: ConfigSourceLocationIndex, into config: inout Config,
    parse: (any TOMLValueConvertible) -> T?, assign: (T, inout Config) -> Void
  ) {
    guard let value else { return }
    let location = locations.location(for: path)
    guard let parsed = parse(value) else {
      config.addDiagnostic(message, location: location)
      return
    }
    assign(parsed, &config)
    config.recordLocation(path: path.joined(separator: "."), location: location)
  }

  static func stringArrayValue(_ value: any TOMLValueConvertible) -> [String]? {
    guard let array = value.array else { return nil }
    var result: [String] = []
    result.reserveCapacity(array.count)
    for item in array {
      guard let string = item.string else { return nil }
      result.append(string)
    }
    return result
  }

  static func stringTableValue(_ value: any TOMLValueConvertible) -> [String: String]? {
    guard let table = value.table else { return nil }
    var result: [String: String] = [:]
    for (key, value) in table {
      guard let string = value.string else { return nil }
      result[key] = string
    }
    return result
  }

  static func pluginConfigValue(_ value: any TOMLValueConvertible) -> PluginConfigValue? {
    if let bool = value.bool { return .bool(bool) }
    if let int = value.int { return .int(int) }
    if let double = value.double { return .double(double) }
    if let array = stringArrayValue(value) { return .stringArray(array) }
    if let string = value.string { return .string(string) }
    return nil
  }
}

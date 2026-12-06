import Foundation
import TOMLKit

/// Drops single-line assignments whose value still equals the bundled
/// default. Comments, blank lines, headers and multiline strings stay, and
/// nothing is written: the caller decides whether to save the result.
enum ConfigPurge {
  static func purgeDefaults(in source: String, defaults defaultsText: String) -> String {
    guard let defaults = try? TOMLTable(string: defaultsText) else { return source }
    var header: [String] = []
    var skippingArray = false
    var out = ""
    out.reserveCapacity(source.count)
    TOMLLineScanner.scan(source) { line, event in
      switch event {
      case .header(let isArray, let path):
        skippingArray = isArray
        if !isArray { header = path }
        out += line.text + line.ending
      case .assignment(let keyPath, let equals):
        let isMultiline =
          TOMLLineScanner.multilineOpener(in: line.text[line.text.index(after: equals)...]) != nil
        if isMultiline || skippingArray
          || !drops(line.text, parts: keyPath, header: header, defaults: defaults)
        {
          out += line.text + line.ending
        }
      case .other:
        out += line.text + line.ending
      }
    }
    return out
  }

  /// nil when `text` is empty or parses as TOML. The message is the parse
  /// error otherwise. A save uses this so a warning is not a rejection.
  static func tomlError(in text: String) -> String? {
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
    do {
      _ = try TOMLTable(string: text)
      return nil
    } catch {
      return String(describing: error)
    }
  }

  private static func drops(
    _ line: String, parts: [String], header: [String], defaults: TOMLTable
  ) -> Bool {
    guard let parsed = try? TOMLTable(string: line),
      let value = lookup(table: parsed, parts: parts),
      let expected = lookup(table: defaults, parts: header + parts)
    else { return false }
    return same(value, expected)
  }

  private static func lookup(
    table: TOMLTable, parts: [String]
  ) -> (any TOMLValueConvertible)? {
    var current: any TOMLValueConvertible = table
    for part in parts {
      guard let next = current.table?[part] else { return nil }
      current = next
    }
    return current
  }

  private static func same(_ lhs: any TOMLValueConvertible, _ rhs: any TOMLValueConvertible) -> Bool
  {
    if let left = lhs.bool, let right = rhs.bool { return left == right }
    if let left = lhs.int.map(Double.init) ?? lhs.double,
      let right = rhs.int.map(Double.init) ?? rhs.double
    {
      return left == right
    }
    if let left = lhs.string, let right = rhs.string { return left == right }
    if let left = lhs.array, let right = rhs.array {
      return left.count == right.count && zip(left, right).allSatisfy(same)
    }
    if let left = lhs.table, let right = rhs.table {
      let leftKeys = Set(left.keys)
      return leftKeys == Set(right.keys)
        && leftKeys.allSatisfy { key in
          guard let l = left[key], let r = right[key] else { return false }
          return same(l, r)
        }
    }
    return false
  }
}

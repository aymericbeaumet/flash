import Foundation

/// Pure pre-compilation expander for reusable status-format modules:
/// `#{module:<owner>.<name>}` (or bare `#{module:<name>}` for user modules
/// defined in `[statusbar.modules]`).
///
/// Expanding before `StatusFormatProgram.compile` guarantees that every
/// transitive `#{flash.<namespace>.<field>}`, `#{flash.source.*}`, `#{flash.otel.*}`,
/// `#()` job, and clock token inside a module participates automatically in
/// dependency tracking, two-tier status observation, and clock scheduling,
/// without altering the tmux-compatible format grammar.
enum StatusModuleExpander {
  static let maxDepth = 8

  struct Result: Equatable, Sendable {
    var text: String
    var diagnostics: [String]
  }

  /// Combines user `[statusbar.modules]` and plugin `status_modules` into one
  /// lookup table keyed by `"user.<name>"`, bare `"<name>"` (user shorthand),
  /// and `"<plugin_id>.<name>"`.
  static func lookupTable(
    userModules: [String: String],
    pluginModules: [String: String] = [:]
  ) -> [String: String] {
    var table = pluginModules
    for (name, template) in userModules {
      table["user.\(name)"] = template
      if table[name] == nil {
        table[name] = template
      }
    }
    return table
  }

  /// Expands all unescaped `#{module:<key>}` references in `source` using
  /// `modules`, diagnosing unknown module names and cycles deterministically.
  static func expand(_ source: String, modules: [String: String]) -> Result {
    guard source.contains("#{module:") else {
      return Result(text: source, diagnostics: [])
    }
    var diagnostics: [String] = []
    let expanded = expandRecursive(
      source, modules: modules, visiting: [], depth: 0, diagnostics: &diagnostics)
    return Result(text: expanded, diagnostics: diagnostics)
  }

  private static func expandRecursive(
    _ source: String,
    modules: [String: String],
    visiting: [String],
    depth: Int,
    diagnostics: inout [String]
  ) -> String {
    var output = ""
    output.reserveCapacity(source.count)
    var index = source.startIndex

    while index < source.endIndex {
      let ch = source[index]
      if ch == "#" {
        let next = source.index(after: index)
        if next < source.endIndex && source[next] == "#" {
          // Escaped literal `##`: copy both hashes verbatim so `##{module:x}` stays literal.
          output.append("##")
          index = source.index(after: next)
          continue
        }
        if source[index...].hasPrefix("#{module:") {
          let keyStart = source.index(index, offsetBy: "#{module:".count)
          if let close = source[keyStart...].firstIndex(of: "}") {
            let key = String(source[keyStart..<close]).trimmed
            if visiting.contains(key) {
              let chain = (visiting + [key]).joined(separator: " -> ")
              diagnostics.append("status module cycle: \(chain)")
            } else if depth >= maxDepth {
              diagnostics.append("status module nesting exceeds maximum depth \(maxDepth): \(key)")
            } else if let body = modules[key] {
              let nested = expandRecursive(
                body,
                modules: modules,
                visiting: visiting + [key],
                depth: depth + 1,
                diagnostics: &diagnostics)
              output.append(nested)
            } else {
              diagnostics.append("references undefined status module \(key)")
              // Keep unresolved `#{module:<owner>.<name>}` verbatim so a later
              // `PluginPresetMerger` pass can expand plugin-owned modules once
              // manifests load (an unresolved format variable renders empty).
              output.append(String(source[index...close]))
            }
            index = source.index(after: close)
            continue
          }
        }
      }
      output.append(ch)
      index = source.index(after: index)
    }

    return output
  }
}

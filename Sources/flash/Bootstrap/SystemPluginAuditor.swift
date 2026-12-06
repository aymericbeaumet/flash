import AppKit
import Darwin
import FlashCore
import Foundation

/// Audits the local machine against bundled plugin `detect` predicates (<20 ms,
/// zero TCC prompts, zero network I/O) and commits explicit flat
/// `[plugins] enabled = [...]` lists to `flash.toml`.
enum SystemPluginAuditor {
  /// Injectable zero-TCC system probe for deterministic testing and fast live audits.
  struct Probe: Sendable {
    let hasBundle: @Sendable (String) -> Bool
    let hasCLI: @Sendable (String) -> Bool
    let fileExists: @Sendable (String) -> Bool

    static func live(
      environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Probe {
      let home = environment["HOME"] ?? NSHomeDirectory()
      let searchDirs: [String] = {
        var dirs = (environment["PATH"] ?? FlashProcessEnvironment.fallbackPath)
          .split(separator: ":")
          .map(String.init)
        let extras = [
          "/opt/homebrew/bin",
          "/usr/local/bin",
          "\(home)/.local/bin",
          "\(home)/.cargo/bin",
          "\(home)/.local/share/mise/shims",
        ]
        for extra in extras where !dirs.contains(extra) {
          dirs.append(extra)
        }
        return dirs
      }()
      return Probe(
        hasBundle: { bundleID in
          NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
        },
        hasCLI: { cli in
          for dir in searchDirs where !dir.isEmpty {
            let candidate = "\(dir)/\(cli)"
            if Darwin.access(candidate, X_OK) == 0 {
              return true
            }
          }
          return false
        },
        fileExists: { rawPath in
          let expanded: String
          if rawPath == "~" {
            expanded = home
          } else if rawPath.hasPrefix("~/") {
            expanded = home + String(rawPath.dropFirst(1))
          } else {
            expanded = rawPath
          }
          return FileManager.default.fileExists(atPath: expanded)
        })
    }
  }

  struct DetectionResult: Equatable, Sendable {
    let detected: Bool
    let reason: String
  }

  struct Entry: Equatable, Sendable {
    let id: String
    let name: String
    let detected: Bool
    let reason: String
    let enabled: Bool
    let runtimeState: String
  }

  struct Report: Equatable, Sendable {
    let entries: [Entry]

    var recommendedIDs: [String] {
      entries.filter(\.detected).map(\.id)
    }

    var text: String {
      var lines: [String] = []
      lines.reserveCapacity(entries.count + 2)
      let idWidth = max(6, entries.map(\.id.count).max() ?? 6)
      lines.append(
        "\("PLUGIN".padding(toLength: idWidth, withPad: " ", startingAt: 0))  STATUS    DETECTED"
      )
      for entry in entries {
        let paddedID = entry.id.padding(toLength: idWidth, withPad: " ", startingAt: 0)
        let status = (entry.enabled ? entry.runtimeState : "disabled")
          .padding(toLength: 8, withPad: " ", startingAt: 0)
        lines.append("\(paddedID)  \(status)  \(entry.reason)")
      }
      return lines.joined(separator: "\n")
    }

    var jsonObject: [String: Any] {
      [
        "recommended": recommendedIDs,
        "plugins": entries.map { entry -> [String: Any] in
          [
            "id": entry.id,
            "name": entry.name,
            "detected": entry.detected,
            "reason": entry.reason,
            "enabled": entry.enabled,
            "state": entry.enabled ? entry.runtimeState : "disabled",
          ]
        },
      ]
    }
  }

  /// Evaluates a plugin's `detect` predicate against `probe`. Plugins with no
  /// explicit `detect` field default to universal (macOS built-in / general).
  static func evaluate(_ spec: PluginDetectSpec?, probe: Probe) -> DetectionResult {
    guard let spec else {
      return DetectionResult(detected: true, reason: "universal")
    }
    switch spec {
    case .universal:
      return DetectionResult(detected: true, reason: "universal")
    case .optIn:
      return DetectionResult(detected: false, reason: "opt-in (enable in [plugins] enabled)")
    case .bundle(let bundleID):
      return probe.hasBundle(bundleID)
        ? DetectionResult(detected: true, reason: "detected: app '\(bundleID)'")
        : DetectionResult(detected: false, reason: "not installed (app '\(bundleID)')")
    case .cli(let name):
      return probe.hasCLI(name)
        ? DetectionResult(detected: true, reason: "detected: cli '\(name)'")
        : DetectionResult(detected: false, reason: "not installed (cli '\(name)')")
    case .file(let path):
      return probe.fileExists(path)
        ? DetectionResult(detected: true, reason: "detected: file '\(path)'")
        : DetectionResult(detected: false, reason: "not installed (file '\(path)')")
    case .any(let children):
      for child in children {
        let result = evaluate(child, probe: probe)
        if result.detected { return result }
      }
      return DetectionResult(detected: false, reason: "not installed")
    case .all(let children):
      var reasons: [String] = []
      for child in children {
        let result = evaluate(child, probe: probe)
        if !result.detected { return result }
        reasons.append(result.reason)
      }
      return DetectionResult(detected: true, reason: reasons.joined(separator: " + "))
    }
  }

  /// Runs a full audit across `manifests` against `probe` and current config/live states.
  static func audit(
    manifests: [PluginManifest],
    enabledIDs: [String]?,
    runtimeStates: [String: String] = [:],
    probe: Probe = .live()
  ) -> Report {
    let enabledSet = enabledIDs.map(Set.init)
    let sorted = manifests.sorted { $0.id < $1.id }
    let entries = sorted.map { manifest -> Entry in
      let detection = evaluate(manifest.detect, probe: probe)
      let enabled = enabledSet.map { $0.contains(manifest.id) } ?? (manifest.detect != .optIn)
      let state = runtimeStates[manifest.id] ?? (enabled ? "dormant" : "disabled")
      return Entry(
        id: manifest.id,
        name: manifest.name,
        detected: detection.detected,
        reason: detection.reason,
        enabled: enabled,
        runtimeState: state)
    }
    return Report(entries: entries)
  }

  /// Collects all bundled manifests for CLI/starter audit.
  static func bundledManifests(
    bundleURL: URL = Bundle.main.bundleURL,
    resourceURL: URL? = Bundle.main.resourceURL
  ) -> [PluginManifest] {
    var byID: [String: PluginManifest] = [:]
    for root in PluginRepository.officialPluginRoots(
      bundleURL: bundleURL, resourceURL: resourceURL)
    {
      if let manifest = try? PluginManifest.load(from: root) {
        byID[manifest.id] = manifest
      }
    }
    return byID.values.sorted { $0.id < $1.id }
  }

  /// Formats an explicit flat `enabled = [...]` TOML assignment.
  static func formatEnabledArray(_ ids: [String]) -> String {
    let ordered = uniqueOrdered(ids)
    if ordered.isEmpty {
      return "enabled = []"
    }
    let body = ordered.map { "  \"\($0)\"," }.joined(separator: "\n")
    return "enabled = [\n\(body)\n]"
  }

  /// Updates or inserts `[plugins]\nenabled = [...]` in `configURL`, preserving
  /// user comments, formatting, and all other sections cleanly.
  static func writeEnabled(_ ids: [String], to configURL: URL) throws {
    let existing = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
    let updated = rewriteEnabled(in: existing, enabled: ids)
    let fm = FileManager.default
    try fm.createDirectory(
      at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(updated.utf8).write(to: configURL, options: .atomic)
  }

  /// Pure TOML text rewriter replacing or inserting `enabled = [...]` under
  /// `[plugins]` without disturbing comments or other tables.
  static func rewriteEnabled(in toml: String, enabled ids: [String]) -> String {
    let formatted = formatEnabledArray(ids)
    let lines = toml.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var pluginsHeaderIndex: Int?
    var pluginsSectionEnd = lines.count

    for (index, line) in lines.enumerated() {
      let trimmed = line.trimmed
      if trimmed.hasPrefix("[") && !trimmed.hasPrefix("[[") {
        let header =
          trimmed.split(separator: "#", maxSplits: 1).first.map { String($0).trimmed }
          ?? trimmed
        if header == "[plugins]" {
          pluginsHeaderIndex = index
        } else if pluginsHeaderIndex != nil {
          pluginsSectionEnd = index
          break
        }
      }
    }

    guard let sectionStart = pluginsHeaderIndex else {
      let prefix =
        toml.isEmpty
        ? "" : (toml.hasSuffix("\n\n") ? toml : toml.hasSuffix("\n") ? toml + "\n" : toml + "\n\n")
      return prefix + "[plugins]\n\(formatted)\n"
    }

    // Locate any existing `enabled = ...` (single-line or multi-line array) inside `[plugins]`.
    var existingRange: Range<Int>?
    var idx = sectionStart + 1
    while idx < pluginsSectionEnd {
      let trimmed = lines[idx].trimmed
      if trimmed.hasPrefix("enabled") {
        let afterKey = String(trimmed.dropFirst("enabled".count)).trimmed
        if afterKey.hasPrefix("=") {
          let start = idx
          let rhs = String(afterKey.dropFirst()).trimmed
          if rhs.hasPrefix("[") && !containsClosingBracketOutsideString(rhs) {
            idx += 1
            while idx < pluginsSectionEnd {
              if containsClosingBracketOutsideString(lines[idx]) {
                idx += 1
                break
              }
              idx += 1
            }
          } else {
            idx += 1
          }
          existingRange = start..<idx
          break
        }
      }
      idx += 1
    }

    var nextLines = lines
    let replacementLines = formatted.split(separator: "\n", omittingEmptySubsequences: false).map(
      String.init)
    if let range = existingRange {
      nextLines.replaceSubrange(range, with: replacementLines)
    } else {
      nextLines.insert(contentsOf: replacementLines, at: sectionStart + 1)
    }
    var result = nextLines.joined(separator: "\n")
    if !result.hasSuffix("\n") {
      result.append("\n")
    }
    return result
  }

  private static func containsClosingBracketOutsideString(_ line: String) -> Bool {
    var inQuotes = false
    var escaped = false
    for ch in line {
      if escaped {
        escaped = false
        continue
      }
      if ch == "\\" && inQuotes {
        escaped = true
        continue
      }
      if ch == "\"" {
        inQuotes.toggle()
        continue
      }
      if !inQuotes && ch == "#" { break }
      if !inQuotes && ch == "]" { return true }
    }
    return false
  }

  private static func uniqueOrdered(_ ids: [String]) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for raw in ids {
      let id = raw.trimmed.lowercased()
      guard !id.isEmpty, seen.insert(id).inserted else { continue }
      out.append(id)
    }
    return out
  }
}

import FlashCore
import Foundation

/// Pure, deterministic 3-gate namespace validator across all 15 Core & Plugin
/// resource surfaces.
///
/// Gate 1 (CI): mirrored by `Scripts/check-plugin-crates.py` across bundled manifests.
/// Gate 2 (Load-time): enforced by `PluginManager.reloadDesiredPlugins()` before
/// any plugin spawns or registers commands/bangs/sources/status/services.
/// Gate 3 (Runtime): complemented by scoped `Frame.sub` allowlist intersection
/// and `BangRegistry` automatic exact-bang exclusion from `*` wildcards.
enum NamespaceLedger {
  enum Namespace: String, CaseIterable, Sendable {
    case pluginID = "plugin_id"
    case commands
    case bangs
    case sources
    case resourceTypes = "resource_types"
    case queryPrefixes = "query_prefixes"
    case queryAliases = "query_aliases"
    case status
    case statusModules = "status_modules"
    case presets
    case bindings
    case browserEngines = "browser_engines"
    case terminalEmulators = "terminal_emulators"
    case services
    case emits
  }

  struct Entry: @unchecked Sendable {
    let manifest: PluginManifest
    let origin: PluginOrigin
  }

  struct Conflict: Equatable, Sendable, CustomStringConvertible {
    let namespace: Namespace
    let key: String
    let owners: [String]
    let reason: String

    var description: String {
      "[\(namespace.rawValue)] \(key): \(reason)"
    }
  }

  /// Top-level `flash.<namespace>.*` prefixes owned exclusively by the host
  /// that no plugin ID may claim as its status namespace.
  static let reservedStatusNamespaces: Set<String> = [
    "source", "history", "otel", "widget", "plugins", "plugin",
  ]

  /// Single-character query sigils owned by the flashlight grammar that a
  /// plugin `query.prefixes` entry may not claim.
  static let reservedQuerySigils: Set<String> = [
    "!", "@", ":", "/",
  ]

  /// Built-in CLI and command-line words that no plugin command may shadow.
  static let reservedBuiltinCommands: Set<String> = Set(
    NormalModeDispatcher.commandLineBuiltinWords
      + NormalModeDispatcher.commandLineArgumentCommands)

  /// Vim ex command names whose trailing grammar or exact word would conflict
  /// with a plugin command (`display` is explicitly yielded by `di[splay]`).
  static let reservedExCommands: Set<String> = {
    var reserved = Set<String>()
    for spec in NormalModeDispatcher.commandLineSpecs {
      for name in spec.names {
        let full = name.full.lowercased()
        if full == "display" || full == "help" { continue }
        reserved.insert(full)
      }
    }
    return reserved
  }()

  private static let serviceInterfaceRegex = try! NSRegularExpression(
    pattern: "^[a-z][a-z0-9_.-]*\\.v[0-9]+$")
  private static let presetNameAllowed = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-")

  static func isValidServiceInterface(_ name: String) -> Bool {
    let range = NSRange(name.startIndex..., in: name)
    return serviceInterfaceRegex.firstMatch(in: name, range: range) != nil
  }

  static func isValidPresetKey(_ key: String) -> Bool {
    !key.isEmpty && key == key.lowercased()
      && key.unicodeScalars.allSatisfy { presetNameAllowed.contains($0) }
  }

  /// Audits every entry across all 15 namespaces and returns every detected
  /// conflict in deterministic sorted order.
  static func validate(_ entries: [Entry]) -> [Conflict] {
    var conflicts: [Conflict] = []

    // 1. Plugin IDs (unique across all origins, never a reserved status namespace)
    var idCounts: [String: Int] = [:]
    for entry in entries {
      let id = entry.manifest.id
      idCounts[id, default: 0] += 1
      if reservedStatusNamespaces.contains(id) {
        conflicts.append(
          Conflict(
            namespace: .status,
            key: "flash.\(id).*",
            owners: [id],
            reason: "plugin id \"\(id)\" collides with a reserved Flash status namespace"))
      }
    }
    for (id, count) in idCounts.sorted(by: { $0.key < $1.key }) where count > 1 {
      conflicts.append(
        Conflict(
          namespace: .pluginID,
          key: id,
          owners: [id],
          reason: "plugin id \"\(id)\" is declared by \(count) plugins"))
    }

    // 2. Commands (unique non-topic words + no CLI builtin or Vim ex collision)
    var commandOwners: [String: Set<String>] = [:]
    for entry in entries {
      let id = entry.manifest.id
      var pairs = Set<String>()
      for cmd in entry.manifest.commands {
        let word = cmd.command.trimmed.lowercased()
        let sub = cmd.subcommand.trimmed.lowercased()
        if !pairs.insert("\(word)\u{1f}\(sub)").inserted {
          conflicts.append(
            Conflict(
              namespace: .commands,
              key: "\(word) \(sub)",
              owners: [id],
              reason: "plugin \(id) declares flash \(word) \(sub) more than once"))
        }
        guard !URLEventHandler.isTopic(word) else { continue }
        if reservedBuiltinCommands.contains(word) {
          conflicts.append(
            Conflict(
              namespace: .commands,
              key: word,
              owners: [id],
              reason: "plugin command \"\(word)\" collides with Flash command-line builtin"))
        } else if reservedExCommands.contains(word) {
          conflicts.append(
            Conflict(
              namespace: .commands,
              key: word,
              owners: [id],
              reason: "plugin command \"\(word)\" collides with Flash command-line ex command"))
        }
        commandOwners[word, default: []].insert(id)
      }
    }
    for (word, owners) in commandOwners.sorted(by: { $0.key < $1.key }) where owners.count > 1 {
      let sorted = owners.sorted()
      conflicts.append(
        Conflict(
          namespace: .commands,
          key: word,
          owners: sorted,
          reason:
            "command \"\(word)\" is declared by multiple plugins: \(sorted.joined(separator: ", "))"
        ))
    }

    // 3. Bangs (exact bang collisions across plugins; CoreBangs.all protected)
    var bangOwners: [String: Set<String>] = [:]
    for entry in entries {
      let id = entry.manifest.id
      var seenInManifest = Set<String>()
      for bang in entry.manifest.bangs {
        let token = bang.token.trimmed.lowercased()
        if CoreBangs.bang(token: token) != nil {
          conflicts.append(
            Conflict(
              namespace: .bangs,
              key: "!\(token)",
              owners: [id],
              reason: "bang !\(token) is owned by Flash core"))
          continue
        }
        if !seenInManifest.insert(token).inserted {
          conflicts.append(
            Conflict(
              namespace: .bangs,
              key: "!\(token)",
              owners: [id],
              reason: "plugin \(id) declares bang !\(token) more than once"))
        }
        guard token != "*" else { continue }
        bangOwners[token, default: []].insert(id)
      }
    }
    for (token, owners) in bangOwners.sorted(by: { $0.key < $1.key }) where owners.count > 1 {
      let sorted = owners.sorted()
      conflicts.append(
        Conflict(
          namespace: .bangs,
          key: "!\(token)",
          owners: sorted,
          reason:
            "bang !\(token) is declared by multiple plugins: \(sorted.joined(separator: ", "))"
        ))
    }

    // 4. Sources (unique lowercased source name across all plugins)
    var sourceOwners: [String: Set<String>] = [:]
    for entry in entries {
      for source in entry.manifest.sources {
        let key = source.name.trimmed.lowercased()
        if !key.isEmpty {
          sourceOwners[key, default: []].insert(entry.manifest.id)
        }
      }
    }
    for (name, owners) in sourceOwners.sorted(by: { $0.key < $1.key }) where owners.count > 1 {
      let sorted = owners.sorted()
      conflicts.append(
        Conflict(
          namespace: .sources,
          key: name,
          owners: sorted,
          reason:
            "source \"\(name)\" is declared by multiple plugins: \(sorted.joined(separator: ", "))"
        ))
    }

    // 5. Resource types (custom type kind agreement)
    let typeFailures = ResourceTypes.claimFailures(entries.map(\.manifest))
    if !typeFailures.isEmpty {
      for (pluginID, reason) in typeFailures.sorted(by: { $0.key < $1.key }) {
        conflicts.append(
          Conflict(
            namespace: .resourceTypes,
            key: pluginID,
            owners: [pluginID],
            reason: reason))
      }
    }

    // 6. query.prefixes (no reserved sigils, no cross-plugin overlap)
    var prefixOwners: [String: Set<String>] = [:]
    for entry in entries {
      let id = entry.manifest.id
      for prefix in entry.manifest.query?.prefixes ?? [] {
        if reservedQuerySigils.contains(prefix) {
          conflicts.append(
            Conflict(
              namespace: .queryPrefixes,
              key: prefix,
              owners: [id],
              reason: "query prefix \"\(prefix)\" collides with a reserved flashlight sigil"))
          continue
        }
        prefixOwners[prefix, default: []].insert(id)
      }
    }
    for (prefix, owners) in prefixOwners.sorted(by: { $0.key < $1.key }) where owners.count > 1 {
      let sorted = owners.sorted()
      conflicts.append(
        Conflict(
          namespace: .queryPrefixes,
          key: prefix,
          owners: sorted,
          reason:
            "query prefix \"\(prefix)\" is declared by multiple plugins: \(sorted.joined(separator: ", "))"
        ))
    }

    // 7. query_aliases (no silent first-wins cross-plugin token collisions)
    var aliasOwners: [String: Set<String>] = [:]
    for entry in entries {
      for token in entry.manifest.queryAliases.aliases.keys {
        aliasOwners[token, default: []].insert(entry.manifest.id)
      }
    }
    for (token, owners) in aliasOwners.sorted(by: { $0.key < $1.key }) where owners.count > 1 {
      let sorted = owners.sorted()
      conflicts.append(
        Conflict(
          namespace: .queryAliases,
          key: token,
          owners: sorted,
          reason:
            "query alias \"\(token)\" is declared by multiple plugins: \(sorted.joined(separator: ", "))"
        ))
    }

    // 8 & 9. status_modules & presets (popups, widgets, monitors) syntax validation
    for entry in entries {
      let id = entry.manifest.id
      for name in entry.manifest.statusModules.keys.sorted() where !isValidPresetKey(name) {
        conflicts.append(
          Conflict(
            namespace: .statusModules,
            key: "\(id).\(name)",
            owners: [id],
            reason: "status_modules key \"\(name)\" must be lowercase [a-z0-9_-]"))
      }
      for name in entry.manifest.popups.keys.sorted() where !isValidPresetKey(name) {
        conflicts.append(
          Conflict(
            namespace: .presets,
            key: "popup.\(id).\(name)",
            owners: [id],
            reason: "popup preset key \"\(name)\" must be lowercase [a-z0-9_-]"))
      }
      for name in entry.manifest.widgets.keys.sorted() where !isValidPresetKey(name) {
        conflicts.append(
          Conflict(
            namespace: .presets,
            key: "widget.\(id).\(name)",
            owners: [id],
            reason: "widget preset key \"\(name)\" must be lowercase [a-z0-9_-]"))
      }
      for name in entry.manifest.monitors.keys.sorted() where !isValidPresetKey(name) {
        conflicts.append(
          Conflict(
            namespace: .presets,
            key: "monitor.\(id).\(name)",
            owners: [id],
            reason: "monitor preset key \"\(name)\" must be lowercase [a-z0-9_-]"))
      }
    }

    // 10. Bindings (reject identical (commandKey, bundleID, selector, priority) ties)
    struct BindingSlot: Hashable {
      let commandKey: String
      let bundleID: String
      let selectorBundleIDs: [String]
      let selectorTerminals: Bool
      let priority: Int
    }
    var bindingSlots: [BindingSlot: Set<String>] = [:]
    for entry in entries {
      let m = entry.manifest
      let selBundles = m.selector.onlyBundleIDs.sorted()
      for (key, byBundle) in m.bindings {
        for bundleID in byBundle.keys {
          let slot = BindingSlot(
            commandKey: key.description,
            bundleID: bundleID,
            selectorBundleIDs: selBundles,
            selectorTerminals: m.selector.onlyTerminals,
            priority: m.priority)
          bindingSlots[slot, default: []].insert(m.id)
        }
      }
    }
    for (slot, owners) in bindingSlots where owners.count > 1 {
      let sorted = owners.sorted()
      let scope = slot.bundleID.isEmpty ? "*" : slot.bundleID
      conflicts.append(
        Conflict(
          namespace: .bindings,
          key: "\(slot.commandKey)@\(scope)",
          owners: sorted,
          reason:
            "ambiguous binding tie at priority \(slot.priority) between \(sorted.joined(separator: ", "))"
        ))
    }

    // 11. browser_engines (official only + unique bundle ID across official plugins)
    var browserOwners: [String: Set<String>] = [:]
    for entry in entries where !entry.manifest.browserEngines.engines.isEmpty {
      guard entry.origin == .official else {
        conflicts.append(
          Conflict(
            namespace: .browserEngines,
            key: entry.manifest.id,
            owners: [entry.manifest.id],
            reason: "only official plugins may declare browser_engines"))
        continue
      }
      for bundleID in entry.manifest.browserEngines.engines.keys {
        browserOwners[bundleID, default: []].insert(entry.manifest.id)
      }
    }
    for (bundleID, owners) in browserOwners.sorted(by: { $0.key < $1.key }) where owners.count > 1 {
      let sorted = owners.sorted()
      conflicts.append(
        Conflict(
          namespace: .browserEngines,
          key: bundleID,
          owners: sorted,
          reason:
            "browser_engines bundle \"\(bundleID)\" is declared by multiple plugins: \(sorted.joined(separator: ", "))"
        ))
    }

    // 12. terminal_emulators (valid bundle IDs)
    for entry in entries {
      for bundleID in entry.manifest.terminalEmulators
      where !SecureInputRelease.isBundleID(bundleID) {
        conflicts.append(
          Conflict(
            namespace: .terminalEmulators,
            key: bundleID,
            owners: [entry.manifest.id],
            reason: "terminal_emulators entry \"\(bundleID)\" is not a valid bundle identifier"))
      }
    }

    // 13. services (valid <name>.v<N> interface, unique per plugin)
    for entry in entries {
      let id = entry.manifest.id
      var seen = Set<String>()
      for service in entry.manifest.services {
        if !isValidServiceInterface(service.interface) {
          conflicts.append(
            Conflict(
              namespace: .services,
              key: "\(id):\(service.interface)",
              owners: [id],
              reason: "service interface \"\(service.interface)\" must match <name>.v<N>"))
        }
        if !seen.insert(service.interface).inserted {
          conflicts.append(
            Conflict(
              namespace: .services,
              key: "\(id):\(service.interface)",
              owners: [id],
              reason: "plugin \(id) declares service \(service.interface) more than once"))
        }
      }
    }

    // 14. emits (every emitted event MUST stay strictly inside "<plugin_id>:")
    for entry in entries {
      let id = entry.manifest.id
      let requiredPrefix = "\(id):"
      for eventName in entry.manifest.emits {
        if !eventName.hasPrefix(requiredPrefix) || eventName.count == requiredPrefix.count {
          conflicts.append(
            Conflict(
              namespace: .emits,
              key: eventName,
              owners: [id],
              reason:
                "plugin \(id) emitted event \"\(eventName)\" must start with \"\(requiredPrefix)\""
            ))
        }
      }
    }

    return conflicts.sorted {
      if $0.namespace.rawValue != $1.namespace.rawValue {
        return $0.namespace.rawValue < $1.namespace.rawValue
      }
      if $0.key != $1.key { return $0.key < $1.key }
      return $0.reason < $1.reason
    }
  }

  /// Collapses `validate(_:)` conflicts into a map of `pluginID -> diagnostic`
  /// for every plugin that must be rejected at Gate 2 load time.
  static func rejectedPlugins(_ entries: [Entry]) -> [String: String] {
    let conflicts = validate(entries)
    var failures: [String: [String]] = [:]
    for conflict in conflicts {
      for owner in conflict.owners {
        failures[owner, default: []].append(conflict.description)
      }
    }
    return failures.mapValues { $0.joined(separator: "; ") }
  }
}

import FlashCore
import Foundation
import TOMLKit

/// `[plugins]` and each `[plugins.<id>]` settings table.
extension ConfigLoader {
  static func applyPlugins(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, sourceURL: URL?,
    into config: inout Config
  ) {
    guard let table else { return }
    applyFields(
      pluginsScalarFields, from: table, path: ["plugins"], locations: locations, into: &config,
      section: \.plugins)

    if let value = table["enabled"] {
      let location = locations.location(for: ["plugins", "enabled"])
      if let parsed = stringArrayValue(value) {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")
        var enabled: [String] = []
        var seen = Set<String>()
        var groupEntries: [String] = []
        var invalid: [String] = []
        for raw in parsed {
          let trimmed = raw.trimmed
          if trimmed.hasPrefix("@") {
            groupEntries.append(raw)
            continue
          }
          let id = trimmed.lowercased()
          if !id.isEmpty, id.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            if seen.insert(id).inserted {
              enabled.append(id)
            }
          } else {
            invalid.append(raw)
          }
        }
        if !groupEntries.isEmpty {
          config.addDiagnostic(
            "plugins.enabled lists explicit plugin ids; plugin groups are not supported "
              + "(run 'flash plugins audit --write'): \(groupEntries.joined(separator: ", "))",
            location: location)
        } else if invalid.isEmpty {
          config.plugins.enabled = enabled
          config.recordLocation(path: "plugins.enabled", location: location)
        } else {
          config.addDiagnostic(
            "plugins.enabled entries must be lowercase [a-z0-9._-]: \(invalid.joined(separator: ", "))",
            location: location)
        }
      } else {
        config.addDiagnostic("plugins.enabled must be an array of plugin ids", location: location)
      }
    }

    if let value = table["third_party"] {
      let location = locations.location(for: ["plugins", "third_party"])
      guard let parsed = stringArrayValue(value) else {
        config.addDiagnostic("plugins.third_party must be an array of strings", location: location)
        return
      }
      var refs: [PluginReference] = []
      var invalid: [String] = []
      for raw in parsed {
        if let ref = PluginReference.parse(raw, sourceURL: sourceURL) {
          refs.append(ref)
        } else {
          invalid.append(raw)
        }
      }
      if invalid.isEmpty {
        config.plugins.thirdParty = refs
        config.recordLocation(path: "plugins.third_party", location: location)
      } else {
        config.addDiagnostic(
          "plugins.third_party entries must be github:user/project or file:<path>: \(invalid.joined(separator: ", "))",
          location: location)
      }
    }
  }

  static func applyPluginSettings(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex,
    catalog loadCatalog: () -> PluginSettingsCatalog?, into config: inout Config
  ) {
    guard let table else { return }
    let allowedIDChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")
    for (pluginID, value) in table where !pluginsSettingKeys.contains(pluginID) {
      guard let settings = value.table else { continue }
      guard !pluginID.isEmpty,
        pluginID.unicodeScalars.allSatisfy({ allowedIDChars.contains($0) })
      else {
        config.addDiagnostic(
          "[plugins.\(pluginID)] plugin ids must be lowercase [a-z0-9._-]",
          location: locations.location(for: ["plugins", pluginID]))
        continue
      }
      let catalog = loadCatalog()
      let declared = catalog?.declared[pluginID]
      if let catalog, declared == nil, config.plugins.thirdParty.isEmpty {
        let suggestion = closestKnownKey(to: pluginID, in: Set(catalog.declared.keys))
          .map { " — did you mean '\($0)'?" }
        config.addDiagnostic(
          "[plugins.\(pluginID)] names no bundled plugin\(suggestion ?? "")",
          location: locations.location(for: ["plugins", pluginID]))
        continue
      }
      for (key, settingValue) in settings where !key.isEmpty {
        let location = locations.location(for: ["plugins", pluginID, key])
        guard let parsed = pluginConfigValue(settingValue) else {
          config.addDiagnostic(
            "plugins.\(pluginID).\(key) must be a string, number, boolean, or array of strings",
            location: location)
          continue
        }
        if let declared,
          let problem = PluginSettings.problem(key: key, value: parsed, declared: declared)
        {
          config.addDiagnostic(
            problem.message(path: "plugins.\(pluginID).\(key)"), location: location)
          continue
        }
        config.plugins.settings[pluginID, default: [:]][key] = parsed
        config.recordLocation(path: "plugins.\(pluginID).\(key)", location: location)
      }
    }
  }
}

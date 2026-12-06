import FlashCore
import Foundation
import TOMLKit

/// `[flashlight]`: its sources, the app catalog and user bangs.
extension ConfigLoader {
  static func applyFlashlight(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, into config: inout Config
  ) {
    guard let table else { return }
    applyFields(
      flashlightFields, from: table, path: ["flashlight"], locations: locations, into: &config,
      section: \.flashlight)

    if let aliases = sectionTable(
      table["aliases"], name: "flashlight.aliases", locations: locations, into: &config)
    {
      for (key, value) in aliases {
        let trimmedKey = key.trimmingCharacters(in: .whitespaces)
        let location = locations.location(for: ["flashlight", "aliases", key])
        guard let parsed = value.string, !parsed.isEmpty, !trimmedKey.isEmpty else {
          config.addDiagnostic(
            "flashlight.aliases.\(key) must be a non-empty quoted string", location: location)
          continue
        }
        if let invalid = ResourceTypes.firstInvalidToken(in: parsed) {
          config.addDiagnostic(
            "flashlight.aliases.\(key): \(ResourceTypes.invalidTokenMessage(invalid))",
            location: location)
          continue
        }
        config.flashlight.aliases[trimmedKey] = parsed
        config.recordLocation(path: "flashlight.aliases.\(trimmedKey)", location: location)
      }
    }

    if let bangs = sectionTable(
      table["bangs"], name: "flashlight.bangs", locations: locations, into: &config)
    {
      for (name, value) in bangs {
        let location = locations.location(for: ["flashlight", "bangs", name])
        if let bang = parseUserBang(
          name: name, value, dotted: "flashlight.bangs.\(name)", location: location, into: &config)
        {
          config.flashlight.bangs[name] = bang
          config.recordLocation(path: "flashlight.bangs.\(name)", location: location)
        }
      }
    }

    if let precedence = sectionTable(
      table["precedence"], name: "flashlight.precedence", locations: locations, into: &config)
    {
      for (key, value) in precedence {
        let trimmedKey = key.trimmingCharacters(in: .whitespaces).lowercased()
        let location = locations.location(for: ["flashlight", "precedence", key])
        guard ResourceTypes.isValidName(trimmedKey) else {
          config.addDiagnostic(
            "flashlight.precedence.\(key): "
              + ResourceTypes.invalidTokenMessage(trimmedKey)
              .replacingOccurrences(of: "@\(trimmedKey) is", with: "\(trimmedKey) is"),
            location: location)
          continue
        }
        if let parsed = value.int, !trimmedKey.isEmpty,
          (-Self.precedenceBound...Self.precedenceBound).contains(parsed)
        {
          config.flashlight.precedence[trimmedKey] = parsed
          config.recordLocation(path: "flashlight.precedence.\(trimmedKey)", location: location)
        } else {
          config.addDiagnostic(
            "flashlight.precedence.\(key) must be an integer between -10000 and 10000",
            location: location)
        }
      }
    }
  }

  private static func parseUserBang(
    name: String, _ value: any TOMLValueConvertible, dotted: String,
    location: ConfigLocation?, into config: inout Config
  ) -> Config.Flashlight.Bang? {
    var bang: Config.Flashlight.Bang
    if let url = value.string {
      bang = Config.Flashlight.Bang(url: url)
    } else if let table = value.table {
      let keys = ["url", "description"]
      var valid = true
      for key in table.keys.sorted() where !keys.contains(key) {
        config.addDiagnostic(
          "\(dotted): unknown key '\(key)'; known keys: \(keys.joined(separator: ", "))",
          location: location)
        valid = false
      }
      guard let url = table["url"]?.string else {
        config.addDiagnostic(
          "\(dotted) needs url = \"https://…\", with {query} where the query goes",
          location: location)
        return nil
      }
      bang = Config.Flashlight.Bang(url: url)
      if let description = table["description"] {
        if let text = description.string {
          bang.description = text
        } else {
          config.addDiagnostic("\(dotted).description must be a string", location: location)
          valid = false
        }
      }
      guard valid else { return nil }
    } else {
      config.addDiagnostic(
        "\(dotted) must be a URL string or a table { url = \"https://…\", description = \"…\" }",
        location: location)
      return nil
    }
    guard UserBangs.isValidName(name) else {
      config.addDiagnostic(
        "\(dotted): a bang name is lowercase letters and digits (jira, gh2)", location: location)
      return nil
    }
    if let problem = UserBangs.templateProblem(bang.url) {
      config.addDiagnostic(
        "\(dotted) \(problem) (\"https://example.com/search?q={query}\")", location: location)
      return nil
    }
    if CoreBangs.bang(token: name) != nil {
      let own = CoreBangs.all.map { "!\($0.token)" }.joined(separator: ", ")
      config.addDiagnostic("\(dotted) is one of Flash's own bangs (\(own))", location: location)
      return nil
    }
    if let owner = PluginRepository.declaredBangOwners[name] {
      config.addDiagnostic("\(dotted) is the \(owner) plugin's bang", location: location)
      return nil
    }
    return bang
  }
}

import FlashCore
import Foundation
import TOMLKit

/// `[dictation]`: native local speech-to-text configuration.
extension ConfigLoader {
  static func applyDictation(
    _ table: TOMLTable?, locations: ConfigSourceLocationIndex, into config: inout Config
  ) {
    guard let table else { return }
    applyFields(
      dictationScalarFields, from: table, path: ["dictation"], locations: locations, into: &config,
      section: \.dictation)

    if let raw = table["replacements"] {
      let location = locations.location(for: ["dictation", "replacements"])
      if let replacements = stringTableValue(raw) {
        var valid = true
        for key in replacements.keys.sorted() {
          guard !key.trimmed.isEmpty else {
            config.addDiagnostic(
              "dictation.replacements keys must be non-empty strings",
              location: locations.location(for: ["dictation", "replacements", key]) ?? location)
            valid = false
            continue
          }
        }
        if valid {
          config.dictation.replacements = replacements
          config.recordLocation(path: "dictation.replacements", location: location)
        }
      } else {
        config.addDiagnostic(
          "dictation.replacements must be a table of string replacements", location: location)
      }
    }
  }
}

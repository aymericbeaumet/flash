import FlashCore
import Foundation
import TOMLKit

/// `[[window_rules]]`.
extension ConfigLoader {
  static func isValidBundleID(_ value: String) -> Bool {
    let parts = value.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }) else { return false }
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
    return value.unicodeScalars.allSatisfy { $0 == "." || allowed.contains($0) }
  }

  static func applyWindowRules(
    _ value: (any TOMLValueConvertible)?, locations: ConfigSourceLocationIndex,
    into config: inout Config
  ) {
    guard let value else { return }
    guard let rules = value.array else {
      config.addDiagnostic(
        "window_rules must be an array of tables ([[window_rules]])",
        location: locations.location(for: ["window_rules"]))
      return
    }
    let known = windowRuleKeys
    for (index, value) in rules.enumerated() {
      let path = ["window_rules", String(index)]
      guard let rule = value.table else {
        config.addDiagnostic(
          "window_rules[\(index)] must be a table", location: locations.location(for: path))
        continue
      }
      for (key, _) in rule where !known.contains(key) {
        config.addDiagnostic(
          "window_rules[\(index)]: unknown key '\(key)'",
          location: locations.location(for: path + [key]))
      }

      // Match criteria (at least one required).
      var entry = WindowRule()
      var valid = true

      if let rawBundle = rule["bundle_id"] {
        guard let bundleID = rawBundle.string, isValidBundleID(bundleID) else {
          config.addDiagnostic(
            "window_rules[\(index)].bundle_id must be an exact bundle ID",
            location: locations.location(for: path + ["bundle_id"]) ?? locations.location(for: path)
          )
          valid = false
          continue
        }
        entry.bundleID = bundleID
      }

      if let rawApp = rule["app"] {
        guard let app = rawApp.string, !app.isEmpty else {
          config.addDiagnostic(
            "window_rules[\(index)].app must be a non-empty string",
            location: locations.location(for: path + ["app"]))
          valid = false
          continue
        }
        entry.app = app
      }

      if let rawTitle = rule["title_contains"] {
        guard let title = rawTitle.string, !title.isEmpty else {
          config.addDiagnostic(
            "window_rules[\(index)].title_contains must be a non-empty string",
            location: locations.location(for: path + ["title_contains"]))
          valid = false
          continue
        }
        entry.titleContains = title
      }

      if let rawRole = rule["role"] {
        guard let role = rawRole.string, !role.isEmpty else {
          config.addDiagnostic(
            "window_rules[\(index)].role must be a non-empty string",
            location: locations.location(for: path + ["role"]))
          valid = false
          continue
        }
        entry.role = role
      }

      if let rawSubrole = rule["subrole"] {
        guard let subrole = rawSubrole.string, !subrole.isEmpty else {
          config.addDiagnostic(
            "window_rules[\(index)].subrole must be a non-empty string",
            location: locations.location(for: path + ["subrole"]))
          valid = false
          continue
        }
        entry.subrole = subrole
      }

      guard entry.hasMatchCriteria else {
        config.addDiagnostic(
          "window_rules[\(index)] requires at least one match key "
            + "(bundle_id, app, title_contains, role, or subrole)",
          location: locations.location(for: path))
        continue
      }

      // Placement actions (optional).
      let screen: Int?
      if let rawScreen = rule["screen"] {
        guard let parsed = rawScreen.int else {
          config.addDiagnostic(
            "window_rules[\(index)].screen must be a relative integer",
            location: locations.location(for: path + ["screen"]))
          continue
        }
        screen = parsed
      } else {
        screen = nil
      }

      let frameNames = ["x", "y", "width", "height"]
      let hasFrame = frameNames.contains { rule[$0] != nil }
      let placementLayout: WindowLayout?
      if let position = rule["position"] {
        guard !hasFrame, let raw = position.string,
          let parsed = WindowPosition(rawValue: raw.lowercased())
        else {
          config.addDiagnostic(
            "window_rules[\(index)].position must be a named window position and cannot be combined with percentages",
            location: locations.location(for: path + ["position"]))
          continue
        }
        placementLayout = .position(parsed)
      } else if hasFrame {
        let percentages = frameNames.map { name -> Double? in
          guard let value = rule[name] else { return nil }
          return value.double ?? value.int.map(Double.init)
        }
        guard percentages.allSatisfy({ $0 != nil }),
          let x = percentages[0], let y = percentages[1],
          let width = percentages[2], let height = percentages[3],
          [x, y, width, height].allSatisfy({ $0.isFinite && (0...100).contains($0) }),
          width > 0, height > 0, x + width <= 100, y + height <= 100
        else {
          config.addDiagnostic(
            "window_rules[\(index)] requires valid x, y, width, and height percentages within the screen",
            location: locations.location(for: path))
          continue
        }
        placementLayout = .proportional(
          ProportionalWindowFrame(
            xPercent: x, yPercent: y, widthPercent: width, heightPercent: height))
      } else {
        placementLayout = nil
      }

      if let placementLayout {
        entry.move = MoveWindowParams(layout: placementLayout, screen: screen ?? 0)
      } else if let screen, screen != 0 {
        entry.move = MoveWindowParams(layout: nil, screen: screen)
      }

      // Tiling actions (optional).
      if let rawFloat = rule["float"] {
        guard let flag = rawFloat.bool else {
          config.addDiagnostic(
            "window_rules[\(index)].float must be true or false",
            location: locations.location(for: path + ["float"]))
          valid = false
          continue
        }
        entry.floats = flag
      }

      if let rawWorkspace = rule["workspace"] {
        guard let name = rawWorkspace.string ?? rawWorkspace.int.map(String.init),
          WindowRule.isValidWorkspaceName(name)
        else {
          config.addDiagnostic(
            "window_rules[\(index)].workspace must be a workspace name without spaces",
            location: locations.location(for: path + ["workspace"]))
          valid = false
          continue
        }
        entry.workspace = name
      }

      if let rawLayout = rule["layout"] {
        guard let text = rawLayout.string, let kind = WindowRuleTilingLayout(rawValue: text) else {
          config.addDiagnostic(
            "window_rules[\(index)].layout must be \"tiles\" or \"accordion\"",
            location: locations.location(for: path + ["layout"]))
          valid = false
          continue
        }
        entry.layout = kind
      }

      guard valid else { continue }
      guard entry.hasPlacementAction || entry.hasTilingAction else {
        config.addDiagnostic(
          "window_rules[\(index)] requires a placement (position, x/y/width/height, or screen) "
            + "or tiling action (float, workspace, or layout)",
          location: locations.location(for: path))
        continue
      }

      config.windowRules.append(entry)
    }
  }
}

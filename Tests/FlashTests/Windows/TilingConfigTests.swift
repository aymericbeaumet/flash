import XCTest

@testable import flash

/// Unified `[[window_rules]]` parsing and rejection of retired `[tiling]`
/// core section (replaced by `[plugins.tiling]` in `Plugins/tiling`).
final class TilingConfigTests: XCTestCase {
  func testWindowRulesParseWithPlacementAndTilingActions() {
    let config = ConfigLoader.parse(
      """
      [[window_rules]]
      bundle_id = "com.apple.finder"
      float = true
      position = "centered"

      [[window_rules]]
      bundle_id = "com.example.Chat"
      title_contains = "Inbox"
      workspace = 3
      layout = "accordion"

      [[window_rules]]
      app = "System Settings"
      role = "AXWindow"
      subrole = "AXDialog"
      float = true
      """)
    XCTAssertEqual(config.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(
      config.windowRules,
      [
        WindowRule(
          bundleID: "com.apple.finder",
          move: MoveWindowParams(layout: .position(.centered), screen: 0),
          floats: true),
        WindowRule(
          bundleID: "com.example.Chat",
          titleContains: "Inbox",
          workspace: "3",
          layout: .accordion),
        WindowRule(
          app: "System Settings",
          role: "AXWindow",
          subrole: "AXDialog",
          floats: true),
      ])
  }

  func testInvalidWindowRulesAndRetiredCoreTilingSectionAreReported() {
    let config = ConfigLoader.parse(
      """
      [tiling]
      enabled = true

      [[window_rules]]
      bundle_id = "com.example.App"

      [[window_rules]]
      bundle_id = "com.example.App"
      float = "yes"

      [[window_rules]]
      bundle_id = "com.example.App"
      layout = "bsp"

      [[window_rules]]
      float = true
      """)
    let messages = config.loadingDiagnostics.map(\.message)
    for expected in [
      "unknown config key 'tiling'",
      "window_rules[0] requires a placement (position, x/y/width/height, or screen) or tiling action (float, workspace, or layout)",
      "window_rules[1].float must be true or false",
      "window_rules[2].layout must be \"tiles\" or \"accordion\"",
      "window_rules[3] requires at least one match key",
    ] {
      XCTAssertTrue(
        messages.contains { $0.hasPrefix(expected) }, "missing: \(expected)\n\(messages)")
    }
    XCTAssertTrue(config.loadingDiagnostics.allSatisfy { $0.location != nil }, "located")
  }
}

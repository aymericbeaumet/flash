import Foundation
import XCTest

@testable import flash

final class SystemPluginAuditorTests: XCTestCase {
  func testEvaluatesAllDetectPredicateVariantsDeterministically() {
    let probe = SystemPluginAuditor.Probe(
      hasBundle: { $0 == "com.anthropic.claudefordesktop" || $0 == "org.mozilla.firefox" },
      hasCLI: { $0 == "tmux" || $0 == "codex" },
      fileExists: { $0 == "~/.config/wezterm/wezterm.lua" })

    XCTAssertTrue(SystemPluginAuditor.evaluate(nil, probe: probe).detected)
    XCTAssertTrue(SystemPluginAuditor.evaluate(.universal, probe: probe).detected)
    XCTAssertTrue(
      SystemPluginAuditor.evaluate(.bundle("com.anthropic.claudefordesktop"), probe: probe).detected
    )
    XCTAssertFalse(SystemPluginAuditor.evaluate(.bundle("com.missing.app"), probe: probe).detected)
    XCTAssertTrue(SystemPluginAuditor.evaluate(.cli("tmux"), probe: probe).detected)
    XCTAssertFalse(SystemPluginAuditor.evaluate(.cli("nonexistent-cli"), probe: probe).detected)
    XCTAssertTrue(
      SystemPluginAuditor.evaluate(.file("~/.config/wezterm/wezterm.lua"), probe: probe).detected)
    XCTAssertFalse(SystemPluginAuditor.evaluate(.file("~/no/such/file"), probe: probe).detected)

    let anySpec: PluginDetectSpec = .any([.bundle("com.missing.app"), .cli("codex")])
    let anyResult = SystemPluginAuditor.evaluate(anySpec, probe: probe)
    XCTAssertTrue(anyResult.detected)
    XCTAssertTrue(anyResult.reason.contains("codex"))

    let allPass: PluginDetectSpec = .all([.bundle("org.mozilla.firefox"), .cli("tmux")])
    XCTAssertTrue(SystemPluginAuditor.evaluate(allPass, probe: probe).detected)

    let allFail: PluginDetectSpec = .all([.bundle("org.mozilla.firefox"), .cli("missing")])
    XCTAssertFalse(SystemPluginAuditor.evaluate(allFail, probe: probe).detected)
  }

  func testRewriteEnabledPreservesCommentsAndOtherSections() {
    let original = """
      # Top comment
      [hints]
      min_length = 2

      [plugins]
      # User comment inside plugins
      watching_enabled = false
      enabled = [
        "old_one",
        "old_two",
      ]

      [statusbar]
      enabled = true
      """
    let rewritten = SystemPluginAuditor.rewriteEnabled(
      in: original, enabled: ["defaults", "sysinfo", "defaults"])
    XCTAssertTrue(rewritten.contains("# Top comment"))
    XCTAssertTrue(rewritten.contains("# User comment inside plugins"))
    XCTAssertTrue(rewritten.contains("watching_enabled = false"))
    XCTAssertTrue(rewritten.contains("[statusbar]"))
    XCTAssertFalse(rewritten.contains("old_one"))
    XCTAssertFalse(rewritten.contains("old_two"))

    let parsed = ConfigLoader.parse(rewritten)
    XCTAssertEqual(parsed.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(parsed.plugins.enabled, ["defaults", "sysinfo"])
    XCTAssertFalse(parsed.plugins.watchingEnabled)
    XCTAssertTrue(parsed.statusBar.enabled)
  }

  func testRewriteEnabledInsertsPluginsSectionWhenAbsent() {
    let original = "[hints]\nmin_length = 1\n"
    let rewritten = SystemPluginAuditor.rewriteEnabled(in: original, enabled: ["defaults"])
    let parsed = ConfigLoader.parse(rewritten)
    XCTAssertEqual(parsed.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(parsed.plugins.enabled, ["defaults"])
    XCTAssertEqual(parsed.hints.minLength, 1)
  }

  func testCLIPluginsAuditWriteCommitsFlatEnabledList() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-audit-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let configFile = root.appendingPathComponent("flash.toml")
    try "[hints]\nmin_length = 2\n".write(to: configFile, atomically: true, encoding: .utf8)

    let manifests = [
      PluginManifest(
        id: "defaults", name: "Defaults", version: "1.0.0", description: "Defaults",
        detect: .universal),
      PluginManifest(
        id: "firefox", name: "Firefox", version: "1.0.0", description: "Firefox",
        detect: .bundle("org.mozilla.firefox")),
      PluginManifest(
        id: "grok", name: "Grok", version: "1.0.0", description: "Grok",
        detect: .cli("grok")),
    ]
    let probe = SystemPluginAuditor.Probe(
      hasBundle: { $0 == "org.mozilla.firefox" }, hasCLI: { _ in false }, fileExists: { _ in false }
    )

    let result = FlashCLI.runPluginsAudit(
      ["write": "1", "file": configFile.path], manifests: manifests, probe: probe)
    XCTAssertEqual(result.exitCode, 0)
    let saved = try String(contentsOf: configFile, encoding: .utf8)
    let parsed = ConfigLoader.parse(saved)
    XCTAssertEqual(parsed.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(parsed.plugins.enabled, ["defaults", "firefox"])
    XCTAssertEqual(parsed.hints.minLength, 2)
  }
}

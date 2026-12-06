import Foundation
import XCTest

@testable import flash

final class StarterConfigTests: XCTestCase {
  func testStarterParsesCleanlyAndBindsHints() throws {
    let config = try loadAsUserFile(StarterConfig.text)
    XCTAssertEqual(config.loadingDiagnostics.map(\.logMessage), [])
    XCTAssertEqual(config.mode.all.map(\.key), [key("cmd+shift+space")])
    let mapping = config.mode.all.first { $0.key == key("cmd+shift+space") }
    XCTAssertEqual(mapping?.action.command, .mouseTarget(.click(.leftClick, modifiers: [])))
    XCTAssertNotNil(mapping?.nativeHotkey)
    // Advanced mode stays opt-in until the user adds a mode-switch shortcut.
    XCTAssertFalse(config.mode.containsAdvancedModeMapping)
  }

  /// The commented suggestions are copied verbatim by users, so each must
  /// stay valid: uncommenting every one still loads without a diagnostic.
  func testEverySuggestionParsesWhenUncommented() throws {
    var uncommented = 0
    let text = StarterConfig.text
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { line -> String in
        guard line.hasPrefix("# \"") else { return String(line) }
        uncommented += 1
        return String(line.dropFirst(2))
      }
      .joined(separator: "\n")
    XCTAssertEqual(uncommented, 4)

    let config = try loadAsUserFile(text)
    XCTAssertEqual(config.loadingDiagnostics.map(\.logMessage), [])
    XCTAssertEqual(config.mode.all.count, 5)
    // Every mapping is a single modified chord Carbon can register.
    for mapping in config.mode.all {
      XCTAssertNotNil(mapping.nativeHotkey, mapping.key)
    }
    XCTAssertEqual(
      command(config, "cmd+shift+alt+space"), .mouseGrid(.init(.click(.leftClick, modifiers: []))))
    XCTAssertEqual(command(config, "cmd+ctrl+["), .normalMode)
    XCTAssertEqual(command(config, "cmd+ctrl+i"), .insertMode)
    XCTAssertEqual(
      command(config, "cmd+ctrl+alt+space"), .flashlight(query: nil, restoreMode: false))
    // It opens on the flashlight's search, not on command completion.
    XCTAssertEqual(
      NormalModeDispatcher.commandLineCandidateQuery(":" + URLCommand.flashlightInput(query: nil)),
      "")
  }

  func testSeedsOnlyWithoutFlashConfigOrAnExistingFile() {
    XCTAssertTrue(StarterConfig.shouldSeed(environment: [:], configExists: false))
    XCTAssertTrue(
      StarterConfig.shouldSeed(environment: ["XDG_CONFIG_HOME": "/tmp/xdg"], configExists: false))
    XCTAssertFalse(StarterConfig.shouldSeed(environment: [:], configExists: true))
    XCTAssertFalse(
      StarterConfig.shouldSeed(
        environment: ["FLASH_CONFIG": "/tmp/flash.toml"], configExists: false))
    XCTAssertFalse(StarterConfig.shouldSeed(environment: ["FLASH_CONFIG": ""], configExists: false))
  }

  func testSeedCreatesDirectoriesAndNeverTouchesAnExistingFile() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-starter-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    let fresh = root.appendingPathComponent("flash/flash.toml")
    let sampleManifests = [
      PluginManifest(
        id: "defaults", name: "Defaults", version: "1.0.0", description: "Defaults",
        detect: .universal),
      PluginManifest(
        id: "terminals", name: "Terminals", version: "1.0.0", description: "Terminals",
        detect: .cli("tmux")),
    ]
    let stubProbe = SystemPluginAuditor.Probe(
      hasBundle: { _ in false }, hasCLI: { $0 == "tmux" }, fileExists: { _ in false })
    XCTAssertEqual(
      StarterConfig.seedIfNeeded(
        at: fresh, environment: [:], manifests: sampleManifests, probe: stubProbe), fresh)
    let written = try String(contentsOf: fresh, encoding: .utf8)
    XCTAssertEqual(written, StarterConfig.render(enabledPlugins: ["defaults", "terminals"]))
    let parsed = try loadAsUserFile(written)
    XCTAssertEqual(parsed.loadingDiagnostics.map(\.logMessage), [])
    XCTAssertEqual(parsed.plugins.enabled, ["defaults", "terminals"])

    let empty = root.appendingPathComponent("empty.toml")
    XCTAssertTrue(FileManager.default.createFile(atPath: empty.path, contents: Data()))
    XCTAssertNil(StarterConfig.seedIfNeeded(at: empty, environment: [:]))
    XCTAssertEqual(try Data(contentsOf: empty), Data())

    let explicit = root.appendingPathComponent("explicit/flash.toml")
    XCTAssertNil(
      StarterConfig.seedIfNeeded(at: explicit, environment: ["FLASH_CONFIG": explicit.path]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: explicit.path))
  }

  /// The layers `ConfigLoader.load` builds on a first run: the bundled
  /// defaults, then the starter as the user's file.
  private func loadAsUserFile(_ text: String) throws -> Config {
    let defaultsURL = TestPaths.repoRoot
      .appendingPathComponent("config.default.toml")
    let defaults = try String(contentsOf: defaultsURL, encoding: .utf8)
    return ConfigLoader.parseLayers([
      ConfigLoader.Layer(
        text: defaults, sourceURL: defaultsURL, diagnosticLabel: "config.default.toml"),
      ConfigLoader.Layer(
        text: text, sourceURL: URL(fileURLWithPath: "/tmp/flash-starter/flash.toml")),
    ])
  }

  private func command(_ config: Config, _ rawKey: String) -> URLCommand? {
    config.mode.all.first { $0.key == key(rawKey) }?.action.command
  }

  private func key(_ raw: String) -> String {
    NormalModeInterpreter.canonicalizeMappingKey(raw)!
  }
}

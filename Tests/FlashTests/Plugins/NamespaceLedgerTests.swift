import FlashCore
import Foundation
import XCTest

@testable import flash

final class NamespaceLedgerTests: XCTestCase {
  private func manifest(
    id: String,
    commands: [PluginCommandRegistration] = [],
    bangs: [PluginBangRegistration] = [],
    sources: [CandidateSourceDescriptor] = [],
    query: PluginQuery? = nil,
    queryAliases: QueryAliasTable = QueryAliasTable(),
    statusModules: [String: String] = [:],
    popups: [String: PluginPopupPreset] = [:],
    widgets: [String: PluginWidgetPreset] = [:],
    monitors: [String: PluginMonitorPreset] = [:],
    bindings: [CommandBindingKey: [String: CommandBindingSpec]] = [:],
    browserEngines: BrowserEngineTable = BrowserEngineTable(),
    terminalEmulators: [String] = [],
    services: [PluginServiceDeclaration] = [],
    emits: [String] = [],
    priority: Int = 25,
    selector: PluginSelector = PluginSelector()
  ) -> PluginManifest {
    PluginManifest(
      id: id,
      name: id.capitalized,
      version: "1.0.0",
      description: "Test plugin \(id)",
      binary: "flash-plugin-\(id)",
      query: query,
      commands: commands,
      bangs: bangs,
      bindings: bindings,
      terminalEmulators: terminalEmulators,
      browserEngines: browserEngines,
      queryAliases: queryAliases,
      priority: priority,
      selector: selector,
      sources: sources,
      statusModules: statusModules,
      popups: popups,
      widgets: widgets,
      monitors: monitors,
      services: services,
      emits: emits)
  }

  func testAllBundledOfficialManifestsPassLedgerCleanly() throws {
    var entries: [NamespaceLedger.Entry] = []
    for root in PluginRepository.officialPluginRoots() {
      let m = try PluginManifest.load(from: root)
      entries.append(NamespaceLedger.Entry(manifest: m, origin: .official))
    }
    let conflicts = NamespaceLedger.validate(entries)
    XCTAssertEqual(conflicts, [], "bundled plugins must have zero namespace conflicts")
  }

  func testDetectsDuplicatePluginIDAndReservedStatusNamespaces() {
    let entries = [
      NamespaceLedger.Entry(manifest: manifest(id: "alpha"), origin: .official),
      NamespaceLedger.Entry(manifest: manifest(id: "alpha"), origin: .file("/tmp/a")),
      NamespaceLedger.Entry(manifest: manifest(id: "plugins"), origin: .file("/tmp/p")),
      NamespaceLedger.Entry(manifest: manifest(id: "source"), origin: .file("/tmp/s")),
    ]
    let conflicts = NamespaceLedger.validate(entries)
    XCTAssertTrue(conflicts.contains { $0.namespace == .pluginID && $0.key == "alpha" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .status && $0.key == "flash.plugins.*" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .status && $0.key == "flash.source.*" })
  }

  func testDetectsCommandBuiltinExAndCrossPluginConflicts() {
    let entries = [
      NamespaceLedger.Entry(
        manifest: manifest(
          id: "p1",
          commands: [
            PluginCommandRegistration(command: "doctor", subcommand: "run"),
            PluginCommandRegistration(command: "quit", subcommand: "now"),
            PluginCommandRegistration(command: "foo", subcommand: "bar"),
            PluginCommandRegistration(command: "display", subcommand: "sleep"),
          ]),
        origin: .official),
      NamespaceLedger.Entry(
        manifest: manifest(
          id: "p2",
          commands: [PluginCommandRegistration(command: "foo", subcommand: "baz")]),
        origin: .official),
    ]
    let conflicts = NamespaceLedger.validate(entries)
    XCTAssertTrue(conflicts.contains { $0.namespace == .commands && $0.key == "doctor" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .commands && $0.key == "quit" })
    XCTAssertTrue(
      conflicts.contains {
        $0.namespace == .commands && $0.key == "foo" && $0.owners == ["p1", "p2"]
      })
    // `display` is explicitly yielded by Vim `di[splay]`.
    XCTAssertFalse(conflicts.contains { $0.key == "display" })
  }

  func testDetectsBangSourceQueryPrefixAndAliasCollisions() {
    let src = CandidateSourceDescriptor(name: "shared.items", type: "custom_items")
    let entries = [
      NamespaceLedger.Entry(
        manifest: manifest(
          id: "a",
          bangs: [
            PluginBangRegistration(token: "f"),
            PluginBangRegistration(token: "gh"),
            PluginBangRegistration(token: "*"),
          ],
          sources: [src],
          query: PluginQuery(prefixes: ["!", "="]),
          queryAliases: QueryAliasTable(["->": "arrow"])),
        origin: .official),
      NamespaceLedger.Entry(
        manifest: manifest(
          id: "b",
          bangs: [
            PluginBangRegistration(token: "gh"),
            PluginBangRegistration(token: "*"),
          ],
          sources: [src],
          query: PluginQuery(prefixes: ["="]),
          queryAliases: QueryAliasTable(["->": "right"])),
        origin: .official),
    ]
    let conflicts = NamespaceLedger.validate(entries)
    XCTAssertTrue(conflicts.contains { $0.namespace == .bangs && $0.key == "!f" })
    XCTAssertTrue(
      conflicts.contains { $0.namespace == .bangs && $0.key == "!gh" && $0.owners == ["a", "b"] })
    // Multiple wildcard `*` bang providers do not trigger exact-bang collision.
    XCTAssertFalse(conflicts.contains { $0.namespace == .bangs && $0.key == "!*" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .sources && $0.key == "shared.items" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .queryPrefixes && $0.key == "!" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .queryPrefixes && $0.key == "=" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .queryAliases && $0.key == "->" })
  }

  func testDetectsPresetsBindingsBrowsersTerminalsServicesAndEmitsConflicts() throws {
    let key = try XCTUnwrap(CommandBindingKey("tab new"))
    let binding = CommandBindingSpec.chords(["cmd+t"])
    let entries = [
      NamespaceLedger.Entry(
        manifest: manifest(
          id: "alpha",
          statusModules: ["BadKey": "x"],
          popups: ["BadPopup": PluginPopupPreset(text: "hi")],
          widgets: ["BadWidget": PluginWidgetPreset(lines: ["a"])],
          monitors: ["BadMon": PluginMonitorPreset(value: "1")],
          bindings: [key: ["": binding]],
          browserEngines: BrowserEngineTable(["com.google.Chrome": .chromium]),
          terminalEmulators: ["not a bundle"],
          services: [
            PluginServiceDeclaration(interface: "bad_iface"),
            PluginServiceDeclaration(interface: "llm.v1"),
            PluginServiceDeclaration(interface: "llm.v1"),
          ],
          emits: ["core:focus.changed", "alpha:"],
          priority: 25),
        origin: .file("/tmp/alpha")),
      NamespaceLedger.Entry(
        manifest: manifest(
          id: "beta",
          bindings: [key: ["": binding]],
          browserEngines: BrowserEngineTable(["com.google.Chrome": .chromium]),
          emits: ["beta:ready"],
          priority: 25),
        origin: .official),
      NamespaceLedger.Entry(
        manifest: manifest(
          id: "gamma",
          browserEngines: BrowserEngineTable(["com.google.Chrome": .chromium])),
        origin: .official),
    ]
    let conflicts = NamespaceLedger.validate(entries)
    XCTAssertTrue(conflicts.contains { $0.namespace == .statusModules })
    XCTAssertTrue(
      conflicts.contains { $0.namespace == .presets && $0.key == "popup.alpha.BadPopup" })
    XCTAssertTrue(
      conflicts.contains { $0.namespace == .presets && $0.key == "widget.alpha.BadWidget" })
    XCTAssertTrue(
      conflicts.contains { $0.namespace == .presets && $0.key == "monitor.alpha.BadMon" })
    XCTAssertTrue(
      conflicts.contains {
        $0.namespace == .bindings && $0.owners == ["alpha", "beta"]
      })
    XCTAssertTrue(
      conflicts.contains {
        $0.namespace == .browserEngines && $0.owners == ["alpha"]
      })
    XCTAssertTrue(
      conflicts.contains {
        $0.namespace == .browserEngines && $0.key == "com.google.Chrome"
          && $0.owners == ["beta", "gamma"]
      })
    XCTAssertTrue(conflicts.contains { $0.namespace == .terminalEmulators })
    XCTAssertTrue(conflicts.contains { $0.namespace == .services && $0.key == "alpha:bad_iface" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .services && $0.key == "alpha:llm.v1" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .emits && $0.key == "core:focus.changed" })
    XCTAssertTrue(conflicts.contains { $0.namespace == .emits && $0.key == "alpha:" })
    XCTAssertFalse(conflicts.contains { $0.namespace == .emits && $0.key == "beta:ready" })

    let rejected = NamespaceLedger.rejectedPlugins(entries)
    XCTAssertNotNil(rejected["alpha"])
    XCTAssertNotNil(rejected["beta"])
    XCTAssertNotNil(rejected["gamma"])
  }
}

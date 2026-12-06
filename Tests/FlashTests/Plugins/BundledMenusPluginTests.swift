import ApplicationServices
import FlashCore
import XCTest

@testable import flash

/// The native in-process `menus` plugin, driven through a real `PluginManager`:
/// an `@menus` query reads the host's Accessibility broker and comes back as
/// rows, and a picked row presses its item through the broker. The broker's
/// trees are a fixture (`MenuBarFixture`), wired before any plugin starts: no
/// test here reads or presses a menu of a real app.
final class BundledMenusPluginTests: XCTestCase {
  private var manager: PluginManager!
  private var registry: SourceRegistry!
  private var dataDir: URL!
  private let fixture = MenuBarFixture()

  private static func config(disabling extra: Set<String> = []) -> Config {
    var config = Config()
    config.plugins.enabled = extra.contains("menus") ? [] : ["menus"]
    config.plugins.watchingEnabled = false
    return config
  }

  override func setUpWithError() throws {
    let config = Self.config()
    // Apple, File (New Tab, a disabled item, Export with a submenu) and
    // View, which opens nothing.
    fixture.set(fixture.bar, "AXMenuBar", nil, enabled: nil, [900_001, 900_002, 900_003])
    fixture.set(900_001, "AXMenuBarItem", "Apple", [900_010])
    fixture.set(900_002, "AXMenuBarItem", "File", [900_020])
    fixture.set(900_003, "AXMenuBarItem", "View")
    fixture.set(900_010, "AXMenu", nil, [900_011])
    fixture.set(900_011, "AXMenuItem", "About This Mac")
    fixture.set(900_020, "AXMenu", nil, [900_021, 900_022, 900_023])
    fixture.set(900_021, "AXMenuItem", "New Tab")
    fixture.set(900_022, "AXMenuItem", "Close All", enabled: false)
    fixture.set(900_023, "AXMenuItem", " Export ", [900_030])
    fixture.set(900_030, "AXMenu", nil, [900_031, 900_032])
    fixture.set(900_031, "AXMenuItem", "PDF…")
    fixture.set(900_032, "AXMenuItem", "PNG…")

    dataDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-menus-plugin-\(UUID().uuidString)")
    manager = PluginManager(baseDataDir: dataDir)
    // The seam, before anything can call through it.
    manager.hostRPC.axBroker = fixture.broker()
    manager.start(config: config)
    waitUntilTrue("menus loaded") { self.status != nil }
    let manager = try XCTUnwrap(self.manager)
    registry = SourceRegistry(
      descriptors: [], runningApplications: [], pluginSourcesProvider: { manager.sources })
  }

  override func tearDown() {
    manager?.stop()
    if let dataDir { try? FileManager.default.removeItem(at: dataDir) }
  }

  private var status: PluginStatus? {
    manager.pluginStatuses().first { $0.id == "menus" }
  }

  /// The rows one `@menus` scope pulls.
  private func pull() throws -> [Candidate] {
    let source = try XCTUnwrap(registry.liveCandidateSources(matching: .type("menus")).first)
    let listed = expectation(description: "rows")
    var rows: [Candidate] = []
    source.liveCandidates(matching: "exp", in: registry.environment, scope: .all) {
      rows = CandidateFinder.prepare($0)
      listed.fulfill()
    }
    wait(for: [listed], timeout: 15)
    return rows
  }

  private func resolve(_ row: Candidate) -> CandidateResolution {
    let resolved = expectation(description: "resolve \(row.title)")
    var resolution = CandidateResolution.unresolved
    registry.resolveCandidate(row) {
      resolution = $0
      resolved.fulfill()
    }
    wait(for: [resolved], timeout: 15)
    return resolution
  }

  /// The menu-bar items are the plugin's: one live source of the shared
  /// `menus` type, running as a sandboxed on-demand binary with no command,
  /// event or status.
  func testTheManifestDeclaresOneLiveSource() throws {
    let root = try XCTUnwrap(
      PluginRepository.officialPluginRoots().first { $0.lastPathComponent == "menus" })
    let manifest = try PluginManifest.load(from: root)
    XCTAssertEqual(manifest.liveSources, .perScope)
    XCTAssertEqual(manifest.sources.map(\.name), ["menus.items"])
    XCTAssertEqual(manifest.sources.map(\.type), ["menus"])
    XCTAssertEqual(manifest.candidateSourceDescriptors.map(\.priority), [.high])
    XCTAssertEqual(ResourceTypes.byName["menus"]?.owner, .shared)
    XCTAssertEqual(manifest.pluginCommands.count, 0)
    XCTAssertEqual(manifest.sourceCommands, [], "it performs no core command")
    XCTAssertEqual(manifest.listen, [])
    XCTAssertEqual(manifest.status, [])
    XCTAssertEqual(manifest.activation, .onDemand, "no work until a query names it")
  }

  /// `@menus` is a live source of an on-demand sandboxed plugin: dormant until
  /// queried, one snapshot per scope, and rows that never enter the catalog.
  func testMenuRowsArePulledLiveFromTheAppThatOwnsTheMenuBar() throws {
    XCTAssertEqual(status?.activation, "on_demand")
    let source = try XCTUnwrap(registry.liveCandidateSources(matching: .type("menus")).first)
    XCTAssertFalse(source.liveCandidatesDependOnText, "pulled once per scope")
    XCTAssertNil(status?.pid, "dormant before first @menus query")
    XCTAssertEqual(fixture.reads, [], "listing the type reads no menu")

    let rows = try pull()
    XCTAssertNotNil(status?.pid, "spawns sandboxed flash-plugin-menus on first @menus query")
    XCTAssertEqual(manager.catalogStore.publishedPluginIDs(), [], "live rows are never stored")
    XCTAssertEqual(
      rows.map(\.title),
      ["Apple › About This Mac", "File › New Tab", "File › Export › PDF…", "File › Export › PNG…"],
      "in menu order: Apple menu included, disabled item and bar item without a menu left out")
    XCTAssertEqual(rows.map(\.displayTitle).first, "[menus.items] Apple › About This Mac")
    XCTAssertTrue(
      rows.allSatisfy {
        $0.source == "menus.items" && $0.sourceID == "plugin:menus" && $0.pid == fixture.owner
          && $0.effect == nil && $0.confirm == nil && $0.finishesCommand
      })
    XCTAssertEqual(registry.resourceTypesBySource()["menus.items"], "menus")
    XCTAssertEqual(
      fixture.reads.sorted(),
      [
        fixture.bar, 900_001, 900_002, 900_003, 900_010, 900_011, 900_020, 900_021, 900_022,
        900_023, 900_030, 900_031, 900_032,
      ], "one round trip per element, the query's text aside")
  }

  /// Picking a row presses the element its snapshot read, and raises the
  /// app the menu belongs to.
  func testPickingARowPressesItsMenuItem() throws {
    let rows = try pull()
    let export = try XCTUnwrap(rows.first { $0.title == "File › Export › PNG…" })
    let resolution = resolve(export)
    XCTAssertTrue(resolution.didResolve)
    XCTAssertEqual(resolution.targetPID, fixture.owner)
    XCTAssertEqual(fixture.presses.map(\.element), [900_032])
    XCTAssertEqual(fixture.presses.map(\.action), ["AXPress"])
  }

  /// A row outlived by a newer snapshot fails in the plugin's words and
  /// presses nothing: no other element, no key, no pointer.
  func testARowOfAnEarlierSnapshotFailsAndPressesNothing() throws {
    let earlier = try pull()
    let later = try pull()
    XCTAssertEqual(earlier.map(\.title), later.map(\.title))
    XCTAssertNotEqual(
      earlier.map(\.sourcePayload), later.map(\.sourcePayload), "handles are never reused")

    let stale = resolve(try XCTUnwrap(earlier.first { $0.title == "File › New Tab" }))
    XCTAssertFalse(stale.didResolve)
    XCTAssertEqual(stale.failureReason, "menu item is gone: search @menus again")
    XCTAssertNil(stale.targetPID)
    XCTAssertEqual(fixture.presses.count, 0)

    XCTAssertTrue(
      resolve(try XCTUnwrap(later.first { $0.title == "File › New Tab" })).didResolve)
    XCTAssertEqual(fixture.presses.map(\.element), [900_021])
  }

  /// An item that opens a modal dialog is pressed, but the app answers the
  /// press only when the dialog closes: no failure is shown for it.
  func testAPressTheAppDoesNotConfirmIsNoFailure() throws {
    let rows = try pull()
    fixture.answerPresses(with: .cannotComplete)
    let resolution = resolve(try XCTUnwrap(rows.first { $0.title == "File › New Tab" }))
    XCTAssertFalse(resolution.didResolve)
    XCTAssertNil(resolution.failureReason, "nothing to tell the user")
    XCTAssertNil(resolution.targetPID)
    XCTAssertEqual(fixture.presses.map(\.element), [900_021], "pressed once")
  }

  /// Status-bar extras (`AXExtrasMenuBar`) are enumerated alongside the menu bar.
  func testStatusBarExtrasAreIncludedInMenusSnapshot() throws {
    let extrasBar: pid_t = 900_500
    fixture.set(extrasBar, "AXMenuBar", nil, enabled: nil, [900_501, 900_502])
    fixture.set(900_501, "AXMenuBarItem", nil, description: "Wi-Fi", enabled: true)
    fixture.set(900_502, "AXMenuBarItem", "Battery", enabled: true, [900_510])
    fixture.set(900_510, "AXMenu", nil, [900_511])
    fixture.set(900_511, "AXMenuItem", "Show Percentage")

    manager.stop()
    manager = PluginManager(baseDataDir: dataDir)
    manager.hostRPC.axBroker = fixture.broker(extrasBars: [extrasBar])
    manager.start(config: Self.config())
    waitUntilTrue("menus reloaded") { self.status != nil }
    let manager = try XCTUnwrap(self.manager)
    registry = SourceRegistry(
      descriptors: [], runningApplications: [], pluginSourcesProvider: { manager.sources })

    let rows = try pull()
    XCTAssertTrue(rows.map(\.title).contains("Status Bar › Wi-Fi"))
    XCTAssertTrue(rows.map(\.title).contains("Status Bar › Battery › Show Percentage"))
  }

  /// With no app but Flash owning the menu bar there is nothing to list.
  func testNoOwnerListsNothing() throws {
    manager.stop()
    manager = PluginManager(baseDataDir: dataDir)
    manager.hostRPC.axBroker = fixture.broker(owner: { getpid() })
    manager.start(config: Self.config())
    waitUntilTrue("menus loaded") { self.status != nil }
    let manager = try XCTUnwrap(self.manager)
    registry = SourceRegistry(
      descriptors: [], runningApplications: [], pluginSourcesProvider: { manager.sources })
    XCTAssertEqual(try pull().map(\.title), [])
    XCTAssertEqual(fixture.reads, [], "Flash's own menus are never read")
  }

  /// `[plugins] disabled = ["menus"]` leaves `@menus` with no source.
  func testDisabledThePluginServesNoMenus() throws {
    manager.stop()
    manager = PluginManager(baseDataDir: dataDir)
    manager.hostRPC.axBroker = fixture.broker()
    manager.start(config: Self.config(disabling: ["menus"]))
    let manager = try XCTUnwrap(self.manager)
    registry = SourceRegistry(
      descriptors: [], runningApplications: [], pluginSourcesProvider: { manager.sources })
    XCTAssertTrue(registry.liveCandidateSources(matching: .type("menus")).isEmpty)
    XCTAssertEqual(fixture.reads, [])
  }
}

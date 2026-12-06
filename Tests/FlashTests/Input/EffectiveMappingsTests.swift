import XCTest

@testable import flash

final class EffectiveMappingsTests: XCTestCase {
  func testAppMappingsOverridePluginsAndRemoveOnlyInMatchingApp() {
    var base = mode(normal: [ModeMapping(key: "u", action: .flashCommand(.undo))])
    var overrides = Config.Mode.AppMappings()
    overrides.normal = [ModeMapping(key: "q", action: .flashCommand(.tabNext))]
    overrides.unmapped[.normal] = ["u"]
    base.appMappings["com.apple.Safari"] = overrides
    let plugin = [
      (
        priority: 25, scope: ModeScope.normal,
        mapping: ModeMapping(key: "q", action: .flashCommand(.redo))
      )
    ]
    let safari = EffectiveMappings.merge(base: base, plugin: plugin, bundleID: "com.apple.Safari")
    let other = EffectiveMappings.merge(base: base, plugin: plugin, bundleID: "com.apple.TextEdit")
    XCTAssertEqual(safari.compiledNormal.mapping(for: "q")?.action.command, .tabNext)
    XCTAssertNil(safari.compiledNormal.mapping(for: "u"))
    XCTAssertEqual(other.compiledNormal.mapping(for: "q")?.action.command, .redo)
    XCTAssertEqual(other.compiledNormal.mapping(for: "u")?.action.command, .undo)
  }

  /// Plugin mappings reach every table a config can fill: HYPER, HOLD and
  /// COMMAND included.
  func testPluginMappingsMergeIntoHyperDragAndCommand() throws {
    let chord = try XCTUnwrap(ModeMapping.parseNativeHotkey("cmd+k"))
    let plugin: [(priority: Int, scope: ModeScope, mapping: ModeMapping)] = [
      (25, .hyper, ModeMapping(key: "q", action: .flashCommand(.tabNext))),
      (25, .hold, ModeMapping(key: "q", action: .flashCommand(.redo))),
      (25, .command, ModeMapping(key: "cmd+k", action: .flashCommand(.undo))),
    ]
    let merged = EffectiveMappings.merge(base: mode(), plugin: plugin)
    XCTAssertEqual(merged.compiledHyper.mapping(for: "q")?.action.command, .tabNext)
    XCTAssertEqual(merged.compiledHold.mapping(for: "q")?.action.command, .redo)
    XCTAssertNil(merged.compiledNormal.mapping(for: "q"))
    XCTAssertEqual(
      MappingsCoordinator.activeMappingTable(in: merged, scope: .command)[chord]?.action.command,
      .undo)
  }

  func testAppFocusChangesNativeHotkeyTable() {
    var base = mode()
    var overrides = Config.Mode.AppMappings()
    overrides.all = [ModeMapping(key: "cmd+shift+]", action: .flashCommand(.tabNext))]
    base.appMappings["com.apple.Safari"] = overrides
    let safari = EffectiveMappings.merge(base: base, plugin: [], bundleID: "com.apple.Safari")
    let other = EffectiveMappings.merge(base: base, plugin: [], bundleID: "com.apple.TextEdit")
    let chord = try! XCTUnwrap(ModeMapping.parseNativeHotkey("cmd+shift+]"))
    XCTAssertEqual(
      MappingsCoordinator.activeMappingTable(in: safari, scope: .normal)[chord]?.action.command,
      .tabNext)
    XCTAssertNil(MappingsCoordinator.activeMappingTable(in: other, scope: .normal)[chord])
    XCTAssertEqual(MappingsCoordinator.nativeMappings(in: safari, scope: .insert).count, 1)
    XCTAssertTrue(MappingsCoordinator.nativeMappings(in: other, scope: .insert).isEmpty)
  }

  func testAppRemovalSuppressesPluginChordAliasOnlyForThatApp() {
    var base = mode()
    var overrides = Config.Mode.AppMappings()
    overrides.unmapped[.normal] = ["cmd+shift+]"]
    base.appMappings["com.apple.Safari"] = overrides
    let plugin = [
      (
        priority: 25, scope: ModeScope.normal,
        mapping: ModeMapping(key: "cmd+shift+}", action: .flashCommand(.tabNext))
      )
    ]
    let chord = try! XCTUnwrap(ModeMapping.parseNativeHotkey("cmd+shift+]"))
    let safari = EffectiveMappings.merge(base: base, plugin: plugin, bundleID: "com.apple.Safari")
    let other = EffectiveMappings.merge(base: base, plugin: plugin, bundleID: "com.apple.TextEdit")
    XCTAssertNil(MappingsCoordinator.activeMappingTable(in: safari, scope: .normal)[chord])
    XCTAssertEqual(
      MappingsCoordinator.activeMappingTable(in: other, scope: .normal)[chord]?.action.command,
      .tabNext)
  }
  /// A `Config.Mode` carrying only the supplied scope arrays — the default
  /// normal mappings are cleared so each case asserts on exactly what it sets.
  /// The cache resolves a selector's tables once, skips a focus change that
  /// lands on the selector already applied, and reports whether the tables
  /// handed to the coordinator changed.
  func testTheCacheResolvesOnceAndAppliesOnlyChangedTables() {
    var cache = EffectiveMappingCache()
    var resolved = 0
    let plain = mode()
    let mapped = mode(normal: [ModeMapping(key: "u", action: .flashCommand(.undo))])
    let resolve: (Config.Mode) -> () -> Config.Mode = { mode in
      {
        resolved += 1
        return mode
      }
    }
    XCTAssertEqual(cache.mode(for: "a", resolve: resolve(plain)), plain)
    XCTAssertEqual(cache.mode(for: "a", resolve: resolve(mapped)), plain, "resolved once per key")
    XCTAssertEqual(resolved, 1)

    XCTAssertTrue(cache.select("a"))
    XCTAssertTrue(cache.select("a"), "nothing was applied yet: the refresh still runs")
    XCTAssertTrue(cache.apply(plain))
    XCTAssertFalse(cache.select("a"), "the applied selector has nothing to refresh")
    XCTAssertTrue(cache.select("b"))
    XCTAssertFalse(cache.apply(plain), "same tables: the coordinator keeps its registrations")
    XCTAssertTrue(cache.select("c"))
    XCTAssertTrue(cache.apply(mapped))
    XCTAssertEqual(cache.applied, mapped)

    cache.invalidate()
    XCTAssertNil(cache.applied)
    XCTAssertEqual(cache.mode(for: "a", resolve: resolve(mapped)), mapped)
    XCTAssertTrue(cache.select("c"))
    XCTAssertTrue(cache.apply(mapped), "an invalidation re-applies even unchanged tables")
  }

  /// App-scoped overrides in `[mode.text]` or `[mode.visual]` must mark the
  /// cached tables as changed so `cache.applied` updates on focus switches.
  func testTheCacheDetectsTextAndVisualTableChanges() {
    var cache = EffectiveMappingCache()
    let base = mode()
    var withText = base
    withText.text = [ModeMapping(key: "w", action: .flashCommand(.undo))]
    withText.recompileMappings()
    var withVisual = withText
    withVisual.visual = [ModeMapping(key: "y", action: .flashCommand(.redo))]
    withVisual.recompileMappings()

    XCTAssertTrue(cache.apply(base))
    XCTAssertFalse(cache.apply(base))
    XCTAssertTrue(cache.apply(withText), "text table change must update applied mode")
    XCTAssertEqual(cache.applied, withText)
    XCTAssertFalse(cache.apply(withText))
    XCTAssertTrue(cache.apply(withVisual), "visual table change must update applied mode")
    XCTAssertEqual(cache.applied, withVisual)
  }

  private func mode(
    all: [ModeMapping] = [],
    normal: [ModeMapping] = [],
    insert: [ModeMapping] = [],
    command: [ModeMapping] = []
  ) -> Config.Mode {
    var mode = Config().mode
    mode.all = all
    mode.normal = normal
    mode.insert = insert
    mode.command = command
    mode.recompileMappings()
    return mode
  }

  func testPluginPriorityOverridesBuiltinDefault() {
    let base = mode(normal: [ModeMapping(key: "q", action: .flashCommand(.undo))])
    let effective = EffectiveMappings.merge(
      base: base,
      plugin: [
        (priority: 25, scope: .normal, mapping: ModeMapping(key: "q", action: .flashCommand(.redo)))
      ])
    XCTAssertEqual(effective.compiledNormal.mapping(for: "q")?.action.command, .redo)
    XCTAssertEqual(
      NormalModeDispatcher.mappingsJSON(mode: effective).filter { $0["scope"] == "normal" },
      [
        [
          "scope": "normal", "key": "q", "action": URLCommand.redo.diagnosticDescription,
          "origin": "default", "explanation": URLCommand.redo.explanation,
        ]
      ])
    XCTAssertEqual(
      NormalModeDispatcher.mappingsJSON(mode: base).first { $0["scope"] == "normal" },
      [
        "scope": "normal", "key": "q", "action": URLCommand.undo.diagnosticDescription,
        "origin": "default", "explanation": URLCommand.undo.explanation,
      ])
  }

  func testMappingReferenceKeepsTheWinningOrigin() {
    let base = mode(normal: [
      ModeMapping(key: "q", action: .flashCommand(.undo), origin: "config:flash.toml")
    ])
    let effective = EffectiveMappings.merge(
      base: base,
      plugin: [
        (
          priority: 25, scope: .normal,
          mapping: ModeMapping(key: "q", action: .flashCommand(.redo), origin: "plugin:tmux")
        )
      ])
    let row = NormalModeDispatcher.mappingsJSON(mode: effective).first { $0["key"] == "q" }
    XCTAssertEqual(row?["origin"], "plugin:tmux")
    XCTAssertEqual(row?["action"], URLCommand.redo.diagnosticDescription)
    let configured = NormalModeDispatcher.mappingsJSON(mode: base).first { $0["key"] == "q" }
    XCTAssertEqual(configured?["origin"], "config:flash.toml")
  }

  func testMappingReferenceShowsOnlyTheWinningPhysicalChord() {
    let base = mode(normal: [
      ModeMapping(key: "cmd+shift+]", action: .flashCommand(.tabPrev))
    ])
    let effective = EffectiveMappings.merge(
      base: base,
      plugin: [
        (
          priority: 25, scope: .normal,
          mapping: ModeMapping(key: "cmd+shift+}", action: .flashCommand(.tabNext))
        )
      ])
    let rows = NormalModeDispatcher.mappingsJSON(mode: effective)
      .filter { $0["scope"] == "normal" }
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?["action"], URLCommand.tabNext.diagnosticDescription)
  }

  func testPluginMappingOnAKeyTheConfigRemovedIsDropped() {
    var base = mode(normal: [ModeMapping(key: "q", action: .flashCommand(.undo))])
    base.unmapped[.normal] = ["t", "cmd+shift+]"]
    let effective = EffectiveMappings.merge(
      base: base,
      plugin: [
        (
          priority: 25, scope: .normal, mapping: ModeMapping(key: "t", action: .flashCommand(.redo))
        ),
        // The same physical chord spelled another way is the same key.
        (
          priority: 25, scope: .normal,
          mapping: ModeMapping(key: "cmd+shift+}", action: .flashCommand(.tabNext))
        ),
        // A removal is per table: the insert scope keeps its plugin mapping.
        (
          priority: 25, scope: .insert, mapping: ModeMapping(key: "t", action: .flashCommand(.redo))
        ),
      ])
    XCTAssertNil(effective.compiledNormal.mapping(for: "t"))
    XCTAssertTrue(effective.normal.allSatisfy { $0.key != "cmd+shift+}" })
    XCTAssertEqual(effective.compiledNormal.mapping(for: "q")?.action.command, .undo)
    XCTAssertEqual(effective.compiledInsert.mapping(for: "t")?.action.command, .redo)
  }

  func testNegativePriorityDefersToBuiltinDefault() {
    let base = mode(normal: [ModeMapping(key: "q", action: .flashCommand(.undo))])
    let effective = EffectiveMappings.merge(
      base: base,
      plugin: [
        (priority: -1, scope: .normal, mapping: ModeMapping(key: "q", action: .flashCommand(.redo)))
      ])
    XCTAssertEqual(effective.compiledNormal.mapping(for: "q")?.action.command, .undo)
  }

  func testEmptyPluginListReturnsBaseUnchanged() {
    let base = mode(
      all: [ModeMapping(key: "x", action: .flashCommand(.tabClose))],
      normal: [ModeMapping(key: "q", action: .flashCommand(.undo))],
      insert: [ModeMapping(key: "z", action: .flashCommand(.insertMode))])
    let effective = EffectiveMappings.merge(base: base, plugin: [])
    XCTAssertEqual(effective.all, base.all)
    XCTAssertEqual(effective.normal, base.normal)
    XCTAssertEqual(effective.insert, base.insert)
  }

  func testConfigNormalOverridesAllAmongPriorityZeroEntries() {
    // Same lhs in `all` and `normal`; an unrelated plugin entry forces the
    // merge path so this exercises mergeScope, not the empty-plugin shortcut.
    let base = mode(
      all: [ModeMapping(key: "q", action: .flashCommand(.undo))],
      normal: [ModeMapping(key: "q", action: .flashCommand(.redo))])
    let effective = EffectiveMappings.merge(
      base: base,
      plugin: [
        (
          priority: 25, scope: .normal,
          mapping: ModeMapping(key: "z", action: .flashCommand(.insertMode))
        )
      ])
    // A mode-specific binding overrides the all-mode fallback.
    XCTAssertEqual(effective.compiledNormal.mapping(for: "q")?.action.command, .redo)
    XCTAssertEqual(effective.compiledNormal.mapping(for: "z")?.action.command, .insertMode)
  }

  func testInsertOverridesAllWhileNormalInheritsFallback() {
    let config = mode(
      all: [ModeMapping(key: "q", action: .flashCommand(.undo))],
      insert: [ModeMapping(key: "q", action: .flashCommand(.redo))])
    XCTAssertEqual(config.compiledNormal.mapping(for: "q")?.action.command, .undo)
    XCTAssertEqual(config.compiledInsert.mapping(for: "q")?.action.command, .redo)
  }

  func testEqualPriorityTieFavorsPlugin() {
    // A plugin entry at the same priority as another plugin entry for the same
    // key resolves to whichever was placed first; config sits at priority 0, so
    // a priority-0 plugin entry still beats the config default (tie → plugin).
    let base = mode(normal: [ModeMapping(key: "q", action: .flashCommand(.undo))])
    let effective = EffectiveMappings.merge(
      base: base,
      plugin: [
        (priority: 0, scope: .normal, mapping: ModeMapping(key: "q", action: .flashCommand(.redo)))
      ])
    XCTAssertEqual(effective.compiledNormal.mapping(for: "q")?.action.command, .redo)
  }

  func testNativeScopeOverridesAllUsingPhysicalChordAliases() {
    let config = mode(
      all: [ModeMapping(key: "cmd+shift+]", action: .flashCommand(.undo))],
      normal: [ModeMapping(key: "cmd+shift+}", action: .flashCommand(.redo))],
      command: [ModeMapping(key: "cmd+shift+]", action: .flashCommand(.insertMode))])
    XCTAssertEqual(
      MappingsCoordinator.nativeMappings(in: config, scope: .normal).map(\.action.command), [.redo])
    XCTAssertEqual(
      MappingsCoordinator.nativeMappings(in: config, scope: .insert).map(\.action.command), [.undo])
    XCTAssertEqual(
      MappingsCoordinator.nativeMappings(in: config, scope: .command).map(\.action.command),
      [.insertMode])
    XCTAssertEqual(config.compiledNormal.ordered.count, 1)
    XCTAssertEqual(config.compiledNormal.ordered.first?.action.command, .redo)
    for scope in [MappingScope.normal, .insert, .command] {
      XCTAssertTrue(
        MappingsCoordinator.scopedNativeMappings(in: config, scope: scope).isEmpty,
        "The existing all-mode registration serves every scoped override")
    }
  }

  func testCommandOnlyChordIsRegisteredOnlyForCommandScope() {
    let mapping = ModeMapping(key: "cmd+ctrl+i", action: .flashCommand(.insertMode))
    let config = mode(command: [mapping])
    XCTAssertEqual(MappingsCoordinator.scopedNativeMappings(in: config, scope: .command), [mapping])
    XCTAssertTrue(MappingsCoordinator.nativeMappings(in: config, scope: .normal).isEmpty)
    XCTAssertTrue(MappingsCoordinator.nativeMappings(in: config, scope: .insert).isEmpty)
  }

  /// Off-main pre-warming deduplicates generic apps onto the compiled default
  /// table, keeps app-specific overrides isolated, and drops batches from an
  /// invalidated generation.
  func testPrewarmBatchDeduplicatesGenericAppsAndRespectsGeneration() {
    var base = mode(normal: [ModeMapping(key: "u", action: .flashCommand(.undo))])
    var safariOverrides = Config.Mode.AppMappings()
    safariOverrides.normal = [ModeMapping(key: "q", action: .flashCommand(.tabNext))]
    base.appMappings["com.apple.Safari"] = safariOverrides

    let bundleIDs = EffectiveMappingCache.prewarmableBundleIDs(
      base: base,
      terminals: ["org.alacritty"],
      running: ["com.apple.TextEdit", "com.apple.Safari", ""])
    XCTAssertEqual(bundleIDs, ["com.apple.Safari", "com.apple.TextEdit", "org.alacritty"])

    let batch = EffectiveMappingCache.resolveBatch(
      base: base, bundleIDs: bundleIDs,
      pluginMappings: { context in
        context.bundleID == "org.alacritty"
          ? [(25, .normal, ModeMapping(key: "t", action: .flashCommand(.redo)))] : []
      })
    XCTAssertEqual(
      batch["com.apple.Safari"]?.compiledNormal.mapping(for: "q")?.action.command, .tabNext)
    XCTAssertEqual(batch["org.alacritty"]?.compiledNormal.mapping(for: "t")?.action.command, .redo)
    XCTAssertEqual(batch["com.apple.TextEdit"], batch[""])

    var cache = EffectiveMappingCache()
    let gen0 = cache.generation
    cache.storePrewarmed(batch, generation: gen0)
    XCTAssertNotNil(cache.cachedMode(for: "com.apple.Safari"))
    XCTAssertNotNil(cache.cachedMode(for: ""))

    cache.invalidate()
    XCTAssertNil(cache.cachedMode(for: "com.apple.Safari"))
    cache.storePrewarmed(batch, generation: gen0)
    XCTAssertNil(cache.cachedMode(for: "com.apple.Safari"), "stale generation must be discarded")
    cache.storePrewarmed(batch, generation: cache.generation)
    XCTAssertNotNil(cache.cachedMode(for: "com.apple.Safari"))
  }

}

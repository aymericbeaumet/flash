/// The effective mapping tables per focused app (config defaults plus the
/// plugin mappings that apply to it), and which of them the Carbon
/// `MappingsCoordinator` last received. A focus change that lands on the
/// selector already applied costs one string compare; one that lands on
/// another selector with the same tables registers no hotkey.
struct EffectiveMappingCache {
  /// Keyed by `PluginSelectorContext.cacheKey` ("" for none/unknown).
  private var modes: [String: Config.Mode] = [:]
  /// Monotonic counter bumped on `invalidate()` so off-main pre-warm batches
  /// from an older config/plugin generation are discarded.
  private(set) var generation: UInt64 = 0
  /// The effective mode last handed to `MappingsCoordinator`.
  private(set) var applied: Config.Mode?
  /// The selector key `applied` was resolved for.
  private var appliedKey: String?

  /// Cached tables for `key` without resolving on a miss.
  func cachedMode(for key: String) -> Config.Mode? {
    modes[key]
  }

  /// The tables of `key`, resolved once until the next `invalidate`.
  mutating func mode(for key: String, resolve: () -> Config.Mode) -> Config.Mode {
    if let cached = modes[key] { return cached }
    let mode = resolve()
    modes[key] = mode
    return mode
  }

  /// Cache a pre-resolved table for `key` directly (e.g. reusing the compiled
  /// default mode for an app with no overrides or custom plugin mappings).
  mutating func store(_ mode: Config.Mode, for key: String) {
    modes[key] = mode
  }

  /// Merge a batch of off-main pre-warmed effective modes if their generation
  /// still matches the cache's current generation.
  mutating func storePrewarmed(_ resolved: [String: Config.Mode], generation: UInt64) {
    guard generation == self.generation else { return }
    for (key, mode) in resolved where modes[key] == nil {
      modes[key] = mode
    }
  }

  /// Make `key` the applied selector. False when it already is and its
  /// tables were applied: the caller has nothing to refresh.
  mutating func select(_ key: String) -> Bool {
    guard appliedKey != key || applied == nil else { return false }
    appliedKey = key
    return true
  }

  /// Record `mode` as applied. False when its tables are the ones already
  /// applied, so the coordinator keeps its registrations.
  mutating func apply(_ mode: Config.Mode) -> Bool {
    guard Self.tablesDiffer(applied, mode) else { return false }
    applied = mode
    return true
  }

  /// Drop every resolved mode and force the next refresh to re-apply the
  /// coordinator: the base config or a plugin's mappings changed.
  mutating func invalidate() {
    generation &+= 1
    modes.removeAll()
    applied = nil
    appliedKey = nil
  }

  /// Unique candidate bundle IDs worth pre-compiling off the main thread at
  /// config/plugin reload: explicit `[mode.apps.*]` overrides, declared
  /// terminals, and currently running apps.
  static func prewarmableBundleIDs(
    base: Config.Mode,
    terminals: Set<String>,
    running: [String]
  ) -> [String] {
    var ids = Set(base.appMappings.keys)
    ids.formUnion(terminals)
    ids.formUnion(running)
    ids.remove("")
    return ids.sorted()
  }

  /// Resolve the default `""` table plus every bundle ID in `bundleIDs`.
  /// Apps that have no `[mode.apps.*]` override and match the exact same
  /// plugin mappings as the default context share the compiled default mode
  /// without running `EffectiveMappings.merge` / `recompileMappings()` again.
  static func resolveBatch(
    base: Config.Mode,
    bundleIDs: [String],
    pluginMappings: (PluginSelectorContext) -> [(
      priority: Int, scope: ModeScope, mapping: ModeMapping
    )]
  ) -> [String: Config.Mode] {
    let defaultPlugin = pluginMappings(PluginSelectorContext(bundleID: nil))
    let defaultMode = EffectiveMappings.merge(base: base, plugin: defaultPlugin, bundleID: nil)
    var resolved: [String: Config.Mode] = ["": defaultMode]
    resolved.reserveCapacity(bundleIDs.count + 1)
    for bundleID in bundleIDs {
      let plugin = pluginMappings(PluginSelectorContext(bundleID: bundleID))
      if base.appMappings[bundleID] == nil,
        EffectiveMappings.pluginMappingsEqual(plugin, defaultPlugin)
      {
        resolved[bundleID] = defaultMode
      } else {
        resolved[bundleID] = EffectiveMappings.merge(
          base: base, plugin: plugin, bundleID: bundleID)
      }
    }
    return resolved
  }

  private static func tablesDiffer(_ old: Config.Mode?, _ new: Config.Mode) -> Bool {
    guard let old else { return true }
    return old.all != new.all || old.normal != new.normal || old.insert != new.insert
      || old.command != new.command || old.terminal != new.terminal || old.hyper != new.hyper
      || old.hold != new.hold || old.text != new.text || old.visual != new.visual
      || old.layers != new.layers
  }
}

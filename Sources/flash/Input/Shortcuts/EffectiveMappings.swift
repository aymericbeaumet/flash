import Foundation

/// Merges built-in (config) mappings with plugin-registered mappings for the
/// focused app into an effective `Config.Mode`.
///
/// Config mappings sit at baseline priority 0; plugin mappings carry the
/// priority that decides collisions (manifest default 25, so they override
/// defaults; a negative priority defers to them). Within each scope the
/// entries are stable-sorted by priority descending, so `CompiledMappings`'
/// first-writer-wins hands each key to the highest-priority claimant.
///
/// The merge is per scope, every scope a config can fill. Mode-specific
/// mappings override `all` fallbacks; plugin priority resolves collisions
/// within each scope. A key the config removed
/// from a scope (`"<key>" = false`) stays removed: plugin mappings on it are
/// dropped.
enum EffectiveMappings {
  static func merge(
    base: Config.Mode,
    plugin: [(priority: Int, scope: ModeScope, mapping: ModeMapping)],
    bundleID: String? = nil
  ) -> Config.Mode {
    let plugin = plugin.filter { !base.removes($0.mapping, in: $0.scope) }
    var effective = base
    if !plugin.isEmpty {
      effective.all = mergeScope(base: base.all, plugin: plugin, scope: .all)
      effective.normal = mergeScope(base: base.normal, plugin: plugin, scope: .normal)
      effective.insert = mergeScope(base: base.insert, plugin: plugin, scope: .insert)
      effective.command = mergeScope(base: base.command, plugin: plugin, scope: .command)
      effective.terminal = mergeScope(base: base.terminal, plugin: plugin, scope: .terminal)
      effective.hyper = mergeScope(base: base.hyper, plugin: plugin, scope: .hyper)
      effective.hold = mergeScope(base: base.hold, plugin: plugin, scope: .hold)
      effective.text = mergeScope(base: base.text, plugin: plugin, scope: .text)
      effective.visual = mergeScope(base: base.visual, plugin: plugin, scope: .visual)
    }
    if let bundleID, let app = base.appMappings[bundleID] {
      effective.all = apply(app: app, scope: .all, to: effective.all)
      effective.normal = apply(app: app, scope: .normal, to: effective.normal)
      effective.insert = apply(app: app, scope: .insert, to: effective.insert)
      effective.terminal = apply(app: app, scope: .terminal, to: effective.terminal)
      effective.command = apply(app: app, scope: .command, to: effective.command)
      effective.hyper = apply(app: app, scope: .hyper, to: effective.hyper)
      effective.hold = apply(app: app, scope: .hold, to: effective.hold)
      effective.text = apply(app: app, scope: .text, to: effective.text)
      effective.visual = apply(app: app, scope: .visual, to: effective.visual)
    }
    effective.recompileMappings()
    return effective
  }

  /// Compare two resolved plugin mapping slices without compiling them.
  static func pluginMappingsEqual(
    _ lhs: [(priority: Int, scope: ModeScope, mapping: ModeMapping)],
    _ rhs: [(priority: Int, scope: ModeScope, mapping: ModeMapping)]
  ) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for (a, b) in zip(lhs, rhs) {
      if a.priority != b.priority || a.scope != b.scope || a.mapping != b.mapping {
        return false
      }
    }
    return true
  }

  private static func apply(
    app: Config.Mode.AppMappings, scope: ModeScope, to inherited: [ModeMapping]
  ) -> [ModeMapping] {
    let removed = app.unmapped[scope] ?? []
    let removedChords = Set(removed.compactMap(ModeMapping.parseNativeHotkey))
    let remaining = inherited.filter {
      !removed.contains($0.key)
        && ($0.nativeHotkey.map { !removedChords.contains($0) } ?? true)
    }
    return app.mappings(for: scope) + remaining
  }

  private static func mergeScope(
    base: [ModeMapping],
    plugin: [(priority: Int, scope: ModeScope, mapping: ModeMapping)],
    scope: ModeScope
  ) -> [ModeMapping] {
    let pluginForScope = plugin.filter { $0.scope == scope }
    guard !pluginForScope.isEmpty else { return base }
    // Plugin entries first so an equal-priority tie favors the plugin; config
    // entries follow at priority 0. The `enumerated()` offset is a stable
    // tiebreaker (Swift's `sorted` isn't guaranteed stable), preserving each
    // group's internal order.
    let tagged: [(priority: Int, mapping: ModeMapping)] =
      pluginForScope.map { ($0.priority, $0.mapping) } + base.map { (0, $0) }
    return
      tagged
      .enumerated()
      .sorted { lhs, rhs in
        if lhs.element.priority != rhs.element.priority {
          return lhs.element.priority > rhs.element.priority
        }
        return lhs.offset < rhs.offset
      }
      .map { $0.element.mapping }
  }
}

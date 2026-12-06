import AppKit
import FlashCore

extension AppDelegate {
  /// Background serial queue that pre-compiles effective mapping tables for
  /// known bundle IDs after config/plugin reloads so key-path focus
  /// reconciliation inside the synchronous tap callback stays O(1).
  static let effectiveMappingPrewarmQueue = DispatchQueue(
    label: "com.flash.effective-mappings-prewarm", qos: .userInitiated)

  /// Recompute the effective mapping tables for the active-window selector
  /// context (config defaults + the plugin mappings applicable to that app)
  /// and hand them to the two consumers: the overlay's normal-mode interpreter
  /// (`normalModeMappings`) and the Carbon `MappingsCoordinator`. The
  /// coordinator is re-applied only when the effective mappings actually
  /// changed, so an ordinary app switch doesn't churn global-hotkey
  /// registrations.
  ///
  /// When `allowSynchronousCompile` is `false` (inside the synchronous tap
  /// callback), a cache miss never runs `EffectiveMappings.merge` +
  /// `recompileMappings()` synchronously for all 8 scopes: un-overridden apps
  /// reuse the pre-compiled default `""` table directly, and any cold custom
  /// bundle compiles off-main while applying the cached fallback immediately.
  func refreshEffectiveMappings(
    for bundleID: String?, allowSynchronousCompile: Bool = true
  ) {
    MainThreadActivity.note("effective_mappings")
    let context = pluginSelectorContext(fallbackBundleID: bundleID)
    let effective: Config.Mode
    if allowSynchronousCompile {
      effective = effectiveMode(for: context)
    } else if let cached = effectiveMappingCache.cachedMode(for: context.cacheKey) {
      effective = cached
    } else if let reused = reuseDefaultEffectiveModeIfEquivalent(for: context) {
      effective = reused
    } else {
      scheduleOffMainEffectiveMappingCompile(for: context)
      effective =
        effectiveMappingCache.cachedMode(for: "") ?? effectiveMappingCache.applied ?? config.mode
      let targetOverlay = overlay
      let table = Self.interpreterTable(for: mappingScope(for: modeStore.mode), in: effective)
      let hyper = effective.compiledHyper
      MainActor.assumeIsolated {
        targetOverlay?.normalModeMappings = table
        targetOverlay?.hyperModeMappings = hyper
      }
      return
    }
    let targetOverlay = overlay
    let table = Self.interpreterTable(for: mappingScope(for: modeStore.mode), in: effective)
    let hyper = effective.compiledHyper
    MainActor.assumeIsolated {
      targetOverlay?.normalModeMappings = table
      targetOverlay?.hyperModeMappings = hyper
    }
    // The cache hands back one value per selector key, so a focus change
    // that lands on the key already applied skips the six-table compare.
    guard effectiveMappingCache.select(context.cacheKey) else { return }
    // A half-typed sequence and the timeout armed for it were resolved
    // against the table this replaces; neither may complete against this one.
    resetPendingNormalSequence(reason: "mappings_refreshed")
    if effectiveMappingCache.apply(effective) {
      terminalInputMappings?.replaceMappings(
        effective.compiledTerminal,
        timeoutMs: config.mode.sequenceTimeoutMs)
      mappings.apply(mode: effective)
      debugStateDidChange()
    }
  }

  /// The NORMAL interpreter's table for `scope`: HOLD's entries over
  /// NORMAL's while a button is held, a layer's own in a layer, NORMAL's
  /// otherwise. A half-typed
  /// sequence belongs to the table it was typed against, so a switch drops it.
  func applyInterpreterTable(for scope: MappingScope) {
    guard let overlay, let effective = effectiveMappingCache.applied else { return }
    let table = Self.interpreterTable(for: scope, in: effective)
    let changed = MainActor.assumeIsolated {
      guard overlay.normalModeMappings != table else { return false }
      overlay.normalModeMappings = table
      return true
    }
    guard changed else { return }
    resetPendingNormalSequence(reason: "mapping_scope")
  }

  /// The table `mode` reads (`Self.mappingScope(for:textEngaged:)`).
  func mappingScope(for mode: Mode) -> MappingScope {
    Self.mappingScope(for: mode, textEngaged: textScope.isEngaged)
  }

  /// The table `mode` reads: its own scope's, except that NORMAL reads the
  /// text table while a field is engaged (`TextScope`). Only the engagement
  /// decides, never a focus reading, so focus noise never swaps the table
  /// under a half-typed sequence.
  static func mappingScope(for mode: Mode, textEngaged: Bool) -> MappingScope {
    let scope = mode.mappingScope
    guard scope == .normal, textEngaged else { return scope }
    return .text
  }

  /// A focus region read landed: VISUAL ends when the focus left its field,
  /// and the engagement follows the reading (`TextScope.focusSettled`).
  func focusRegionSettled() {
    guard let pid = focusRegionTracker.pid,
      let reading = focusRegionTracker.cachedReading(for: pid)
    else { return }
    visualFocusSettled(pid: pid, reading: reading)
    let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    updateTextScope { $0.focusSettled(pid: pid, bundle: bundle, reading: reading) }
  }

  /// NORMAL's table follows a change of the engagement. Scope-only: Carbon
  /// reconciles only the chords that differ, and a half-typed sequence of
  /// the old table drops.
  func applyTextScopeTable() {
    let scope = mappingScope(for: modeStore.mode)
    guard scope != mappings.appliedScope else { return }
    mappings.apply(scope: scope)
    applyInterpreterTable(for: scope)
  }

  /// HOLD's and each layer's own table; NORMAL's for every other scope.
  static func interpreterTable(for scope: MappingScope, in mode: Config.Mode) -> CompiledMappings {
    switch scope {
    case .hold: return mode.compiledHold
    case .text: return mode.compiledText
    case .visual: return mode.compiledVisual
    case .layer(let name): return mode.compiledLayer(name)
    case .normal, .insert, .command, .terminal: return mode.compiledNormal
    }
  }

  /// Drop cached effective modes, bump the cache generation, and pre-compile
  /// known app-override, terminal and running-app tables off the main thread.
  /// Called when the base config or any plugin's mappings change.
  func invalidateEffectiveMappings() {
    effectiveMappingCache.invalidate()
    prewarmEffectiveMappings()
  }

  /// Pre-compile effective tables off-main for the default context, explicit
  /// `[mode.apps.*]` overrides, declared terminals, and (outside tests)
  /// currently running regular applications.
  func prewarmEffectiveMappings() {
    let generation = effectiveMappingCache.generation
    let base = config.mode
    let running: [String] =
      NSClassFromString("XCTestCase") == nil
      ? NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular }
        .compactMap(\.bundleIdentifier)
      : []
    let bundleIDs = EffectiveMappingCache.prewarmableBundleIDs(
      base: base, terminals: TerminalEmulators.declared.all, running: running)
    let manager = pluginManager
    let deliver = MainQueueCompletion<[String: Config.Mode]> { [weak self] resolved in
      self?.effectiveMappingCache.storePrewarmed(resolved, generation: generation)
    }
    Self.effectiveMappingPrewarmQueue.async {
      let resolved = EffectiveMappingCache.resolveBatch(
        base: base, bundleIDs: bundleIDs,
        pluginMappings: { manager.mappings(in: $0) })
      deliver.deliver { resolved }
    }
  }

  /// Reuse the cached default `""` effective mode when `context` has no app
  /// override and receives the exact same plugin mappings as the default
  /// context, avoiding `EffectiveMappings.merge` and `recompileMappings()`.
  private func reuseDefaultEffectiveModeIfEquivalent(
    for context: PluginSelectorContext
  ) -> Config.Mode? {
    guard let defaultMode = effectiveMappingCache.cachedMode(for: "") else { return nil }
    if let bundleID = context.bundleID, config.mode.appMappings[bundleID] != nil {
      return nil
    }
    let contextPlugin = pluginManager.mappings(in: context)
    let defaultPlugin = pluginManager.mappings(in: PluginSelectorContext(bundleID: nil))
    guard EffectiveMappings.pluginMappingsEqual(contextPlugin, defaultPlugin) else { return nil }
    effectiveMappingCache.store(defaultMode, for: context.cacheKey)
    return defaultMode
  }

  private func scheduleOffMainEffectiveMappingCompile(for context: PluginSelectorContext) {
    let generation = effectiveMappingCache.generation
    let base = config.mode
    let manager = pluginManager
    let key = context.cacheKey
    let deliver = MainQueueCompletion<Config.Mode> { [weak self] compiled in
      guard let self else { return }
      self.effectiveMappingCache.storePrewarmed([key: compiled], generation: generation)
      if let frontBundle = self.cachedFocusedAppIdentity?.bundleIdentifier
        ?? self.currentNonFlashRunningApplication()?.bundleIdentifier,
        frontBundle == context.bundleID
      {
        self.refreshEffectiveMappings(for: frontBundle)
      }
    }
    Self.effectiveMappingPrewarmQueue.async {
      let compiled = EffectiveMappings.merge(
        base: base, plugin: manager.mappings(in: context), bundleID: context.bundleID)
      deliver.deliver { compiled }
    }
  }

  /// Selectors only need a bundle id. A caller that already knows the
  /// frontmost app passes it as `fallbackBundleID` and skips the WindowServer
  /// snapshot behind `currentNonFlashContext()`; Flash's own bundle still
  /// resolves through the non-Flash context so the About window or a terminal
  /// popup never becomes the selector target.
  func pluginSelectorContext(
    for context: AppContext? = nil,
    fallbackBundleID: String? = nil
  ) -> PluginSelectorContext {
    if let context { return PluginSelectorContext(bundleID: context.bundleIdentifier) }
    if let fallbackBundleID, fallbackBundleID != Bundle.main.bundleIdentifier {
      return PluginSelectorContext(bundleID: fallbackBundleID)
    }
    return PluginSelectorContext(
      bundleID: currentNonFlashRunningApplication()?.bundleIdentifier ?? fallbackBundleID)
  }

  func effectiveMode(for context: PluginSelectorContext) -> Config.Mode {
    if let cached = effectiveMappingCache.cachedMode(for: context.cacheKey) {
      return cached
    }
    if let reused = reuseDefaultEffectiveModeIfEquivalent(for: context) {
      return reused
    }
    return effectiveMappingCache.mode(for: context.cacheKey) {
      EffectiveMappings.merge(
        base: config.mode, plugin: pluginManager.mappings(in: context),
        bundleID: context.bundleID)
    }
  }
}

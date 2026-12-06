import AppKit
import Carbon.HIToolbox
import Darwin
import FlashCore
import Foundation
import os

/// `@unchecked Sendable`: hot-path reads go through `hotSnapshotLock`, desired
/// state through `desiredState`, running apps through `runningApplicationsLock`,
/// and lifecycle / event dispatch are confined to `queue`, `materializeQueue`,
/// and `eventQueue`.
final class PluginManager: @unchecked Sendable {
  private struct CommandKey: Hashable {
    let command: String
    let subcommand: String
  }

  /// A resolved command target: the owning plugin. `selector` carries the
  /// plugin root gate, applied at lookup against the focused app; `confirm`
  /// is the question its registration asks first and `arguments` what it
  /// declares it takes (nil for a `*` wildcard, whose words are its own).
  private struct CommandTarget {
    let plugin: any ManagedPlugin
    let selector: PluginSelectorStack
    var confirm: String? = nil
    var arguments: DeclaredArguments? = nil

    func specificity(in context: PluginSelectorContext) -> Int? {
      selector.specificity(in: context)
    }
  }

  /// A completion-row registration prepared at plugin reload time. Runtime
  /// completion only filters these rows by selector specificity.
  private struct CommandRegistrationTarget {
    let selector: PluginSelectorStack
    let order: Int
    let registration: PluginCommandRegistration
  }

  /// A resolved flashlight bang target: the owning plugin, whose id is the
  /// command its `perform {kind: "command"}` carries. Dispatched with the
  /// typed bang as the subcommand — so `bangs` needs no matching `commands`
  /// entry. A bang is typed in the flashlight, whatever app is focused, so
  /// its selector is always the empty stack: an owner scoped to its apps
  /// (browsers' `!fh`) still resolves from Terminal.
  private struct BangTarget {
    let plugin: any ManagedPlugin
    let token: String
    let description: String
    let selector: PluginSelectorStack
    /// Scope declared on the bang entry (`source:` or `type:`). When set, the
    /// flashlight pool swaps to candidates matching that scope while the bang
    /// is confirmed (e.g. `!fh ` → `firefox.history`, `!pkill ` → `processes.processes`).
    let candidateScope: SourceScope?
    let icon: CandidateIcon?
    let bypassesInitialBarrier: Bool

    func specificity(in context: PluginSelectorContext) -> Int? {
      selector.specificity(in: context)
    }
  }

  /// Static bang candidate prepared from manifest bangs. Dynamic bang
  /// candidates come from published catalogs.
  private struct BangCandidateTarget {
    let selector: PluginSelectorStack
    let candidate: Candidate
  }

  /// A plugin mapping with its `key`/`command` already canonicalized and
  /// parsed (the work done once at index-rebuild time, not per focus-change).
  /// `selector` applies the plugin root selector plus any entry-level selector.
  private struct ResolvedPluginMapping {
    let selector: PluginSelectorStack
    let priority: Int
    let scope: ModeScope
    let mapping: ModeMapping
  }

  /// Everything the main thread reads on a hot path (flashlight open,
  /// focus-change mapping refresh, per-AX-notification listener checks, the
  /// status-bar publish tick, command/bang dispatch, command bindings,
  /// `:plugins show`), captured immutably. Hot readers take this behind a plain lock instead
  /// of `queue.sync` — the manager queue runs reconciliation, which
  /// stops/starts child processes and must never gate the main thread.
  private struct HotSnapshot {
    var sourceAdapters: [PluginFlashSource] = []
    var plugins: [any ManagedPlugin] = []
    var loadFailureStatuses: [PluginStatus] = []
    var mappingIndex: [ResolvedPluginMapping] = []
    var eventListenPatterns: [PluginPattern] = []
    var commandIndex: [CommandKey: [CommandTarget]] = [:]
    var wildcardCommandIndex: [String: [CommandTarget]] = [:]
    var commandRegistrationIndex: [CommandRegistrationTarget] = []
    var bangIndex: [String: [BangTarget]] = [:]
    var bangCandidateIndex: [BangCandidateTarget] = []
    var wildcardBangTargets: [BangTarget] = []
    var pluginExactBangs: [(pluginID: String, registration: PluginBangRegistration)] = []
    var wildcardBangPluginIDs: [String] = []
    var commandBindings = CommandBindingIndex()
    var commandConfirmations = CommandConfirmationIndex()
    var helpTopics: [HelpTopic] = []
    var presets = PluginPresetMerger.Presets()
  }

  private let queue = DispatchQueue(label: "flash.plugins", qos: .utility)
  /// Third-party materialization (git fetch, up to 60 s per call) runs here,
  /// never on `queue`: dispatch paths read the hot snapshot from user actions.
  private let materializeQueue = DispatchQueue(
    label: "flash.plugins.materialize", qos: .utility)
  private let hotSnapshotLock = NSLock()
  private var hotSnapshot = HotSnapshot()
  private var hotSnapshotVersion: UInt64 = 0
  /// The plugins listening to each event name seen since the snapshot was
  /// published, so a storm of one event (`core:ax.changed`) never re-walks
  /// every plugin's listen globs. Guarded by `hotSnapshotLock`.
  private var listenersByEventName: [String: [any ManagedPlugin]] = [:]
  /// Desired configuration and pending restarts change as one locked value.
  /// A restart cannot replay a caller's older config.
  struct DesiredState {
    enum Request {
      case configure(Config)
      case restart(Set<String>)
    }

    struct Reconciliation {
      let config: Config
      let generation: Int
    }

    private(set) var config: Config?
    private var generation = 0
    private var restartIDs: Set<String> = []

    mutating func request(_ request: Request) -> Reconciliation? {
      switch request {
      case .configure(let config):
        self.config = config
      case .restart(let ids):
        guard config != nil else { return nil }
        restartIDs.formUnion(ids)
      }
      guard let config else { return nil }
      generation += 1
      return Reconciliation(config: config, generation: generation)
    }

    mutating func stop() {
      generation += 1
      config = nil
      restartIDs.removeAll()
    }

    func isCurrent(_ generation: Int) -> Bool {
      self.generation == generation && config != nil
    }

    mutating func takeRestarts(for generation: Int) -> Set<String>? {
      guard isCurrent(generation) else { return nil }
      let pending = restartIDs
      restartIDs.removeAll()
      return pending
    }
  }

  /// Monotonic config generation. A reload that finished materializing for a
  /// superseded config (or after `stop()`) must not clobber newer state.
  private let desiredState = OSAllocatedUnfairLock(initialState: DesiredState())
  private let baseDataDir: URL
  private let repository: PluginRepository
  private let manifestCache: ManifestIndexCache
  /// The host-owned push catalog store every plugin's validated `publish`
  /// lands in; PluginFlashSource reads it synchronously.
  let catalogStore = PluginCatalogStore()
  /// Manifest load/validate failures from the last reconcile, surfaced as
  /// `failed` rows in `:plugins show`/the inspector/the status bar error count
  /// instead of the plugin silently not existing.
  private var loadFailureStatuses: [PluginStatus] = []
  private var pluginsByID: [String: any ManagedPlugin] = [:]
  private var logLevelObserverID: UUID?
  /// Desktop widgets fully covered for at least `hiddenWidgetGraceMs`: they no
  /// longer observe plugin segments. Queue-confined, as is `pendingHides`.
  private var hiddenWidgets: Set<String> = []
  /// Plugin id → the status segments a surface shows now, as the status
  /// controller last reported them (`setShownStatusSegments`). Queue-confined.
  private var shownStatusSegments: [String: Set<String>]?
  /// One grace deadline per covered widget on the shared clock.
  private var pendingHides: [String: PollDeadline] = [:]
  static let hiddenWidgetGraceMs = 30_000
  /// Demand-driven plugin dormancy & `idle_ttl_ms` eviction state machine.
  /// Queue-confined; read-only snapshots publish into `latestDemands` behind
  /// `hotSnapshotLock` for lock-free `plugins status` queries.
  private var demandGraph = DemandGraph()
  private var hasRunningAppsSnapshot = false
  private var latestDemands: [String: DemandGraph.PluginDemand] = [:]
  private lazy var idleEvictDeadline = PollDeadline(
    "core:plugin_idle_evict", priority: .low, on: queue)
  private var sourceAdaptersByID: [String: PluginFlashSource] = [:]
  /// Latest host-owned running-app snapshot, behind its own lock so each
  /// plugin's post-initialize `core:apps.changed` reads it from the plugin
  /// queue without touching the manager queue.
  private let runningApplicationsLock = NSLock()
  private var latestRunningApplicationsSnapshot: [[String: Any]] = []
  /// The plugin→host RPC router + implementations (AX broker, activation,
  /// input synthesis, fetch, CoreAudio, AppleScript). The manager only wires
  /// each plugin's `onHostRequest` to it with that plugin's frozen
  /// authorization. Tests swap its seams before any plugin starts.
  let hostRPC = PluginHostRPC()
  /// Host-mediated plugin-to-plugin `service.call` router and security enforcer.
  let serviceRegistry = ServiceRegistry()
  private let emitRateLock = NSLock()
  private var emitRateWindows: [String: (startNs: UInt64, count: Int)] = [:]
  static let maxPluginEmitPayloadBytes = 65_536
  static let maxPluginEmitsPerWindow = 200
  static let emitRateWindowNs: UInt64 = 10_000_000_000

  /// `pid` quit: drop the Accessibility handles plugins hold into it.
  func appTerminated(pid: pid_t) {
    hostRPC.appTerminated(pid: pid)
  }

  var onStateChanged: (() -> Void)?
  /// Called whenever a plugin emits a validated `<plugin>:<event>` via `host.emit`.
  var onPluginEmittedEvent: ((PluginEvent) -> Void)?
  /// Called on main when an async plugin `perform(.rowAction)` fails or returns an alert.
  var onRowActionAlert: ((StatusAlert) -> Void)?
  /// Called on the plugin's queue whenever a plugin pushes `StateSetPayload.raw(key, value)`.
  var onPluginRawState: ((_ pluginID: String, _ key: String, _ value: ProtocolV1Value) -> Void)?
  /// Private data directory (`FLASH_PLUGIN_DATA_DIR`) for `pluginID`.
  func dataDir(for pluginID: String) -> URL {
    baseDataDir.appendingPathComponent(pluginID, isDirectory: true)
  }
  /// A running plugin said the rows of one of its live sources changed
  /// (`changed`): called on main with the plugin's id and the manifest
  /// source name, only for a plugin this manager still runs.
  var onLiveSourceChanged: ((_ pluginID: String, _ source: String) -> Void)?
  /// Main-thread notification after a changed `own_text_editing` union is published.
  var onOwnTextEditingAppsChanged: (() -> Void)?
  /// Coalesced (≤1/s) "catalogs changed" tick from the store — lossless,
  /// consumers re-read the store. Replaces the old per-plugin invalidation
  /// chain.
  var onCatalogsChanged: (() -> Void)? {
    get { catalogStore.onCatalogsChanged }
    set { catalogStore.onCatalogsChanged = newValue }
  }
  /// See `PluginHostRPC.onNormalModeTargetRequested`; forwarded so
  /// AppDelegate wiring stays on the manager.
  var onNormalModeTargetRequested: (() -> PluginHostRPC.NormalModeTarget?)? {
    get { hostRPC.onNormalModeTargetRequested }
    set { hostRPC.onNormalModeTargetRequested = newValue }
  }

  /// See `PluginHostRPC.wifiInfoProvider`; forwarded so AppDelegate owns the
  /// system authorization provider while the manager owns RPC routing.
  var wifiInfoProvider: WiFiInfoProviding? {
    get { hostRPC.wifiInfoProvider }
    set { hostRPC.wifiInfoProvider = newValue }
  }

  /// See `PluginHostRPC.onSyntheticKeysRequested`; forwarded likewise.
  var onSyntheticKeysRequested:
    ((pid_t, [(key: CGKeyCode, flags: CGEventFlags)], Int, @escaping () -> Bool) -> Void)?
  {
    get { hostRPC.onSyntheticKeysRequested }
    set { hostRPC.onSyntheticKeysRequested = newValue }
  }

  init(
    baseDataDir: URL = PluginRepository.defaultDataDir(),
    manifestCacheURL: URL = ManifestIndexCache.defaultCacheURL()
  ) {
    self.baseDataDir = baseDataDir
    self.repository = PluginRepository(baseDataDir: baseDataDir)
    self.manifestCache = ManifestIndexCache(cacheURL: manifestCacheURL)
    self.logLevelObserverID = FlashLog.addLevelObserver { [weak self] level in
      self?.broadcastLogLevel(PluginProtocol.wireLogLevel(level))
    }
    self.hostRPC.onServiceCall = { [weak self] callerID, capabilities, params, scope, reply in
      guard let self else {
        reply(.error(PluginProtocol.hostClosedError))
        return
      }
      self.handlePluginServiceCall(
        callerID: callerID, callerCapabilities: capabilities, params: params, scope: scope,
        reply: reply)
    }
    self.hostRPC.onPluginEmit = { [weak self] callerID, allowedEmits, params, reply in
      guard let self else {
        reply(.error(PluginProtocol.hostClosedError))
        return
      }
      self.handlePluginEmit(
        callerID: callerID, allowedEmits: allowedEmits, params: params, reply: reply)
    }
    self.hostRPC.onStatusRead = { [weak self] key in
      self?.readCachedStatusValue(for: key)
    }
  }

  deinit {
    if let id = logLevelObserverID {
      FlashLog.removeLevelObserver(id)
    }
  }

  private func broadcastLogLevel(_ level: ProtocolV1.LogLevel) {
    queue.async { [weak self] in
      guard let self else { return }
      for plugin in self.pluginsByID.values {
        plugin.setLogLevel(level)
      }
    }
  }

  private func invalidateListenerCache() {
    hotSnapshotLock.lock()
    listenersByEventName.removeAll(keepingCapacity: true)
    hotSnapshotLock.unlock()
  }

  /// The selector of every flashlight bang: the flashlight is one surface
  /// in every app, so a bang never depends on the focused app.
  private static let flashlightSelector = PluginSelectorStack()

  private static func bestTarget<T>(
    _ targets: [T],
    in context: PluginSelectorContext,
    specificity: (T, PluginSelectorContext) -> Int?
  ) -> T? {
    var best: (target: T, score: Int)?
    for target in targets {
      guard let score = specificity(target, context) else { continue }
      if best == nil || score > best!.score {
        best = (target, score)
      }
    }
    return best?.target
  }

  private func readHotSnapshot() -> HotSnapshot {
    hotSnapshotLock.lock()
    defer { hotSnapshotLock.unlock() }
    return hotSnapshot
  }

  /// Whether `plugin` is still one this manager runs, not a replaced or
  /// unloaded instance whose callback was already on its way.
  private func isLoaded(_ plugin: any ManagedPlugin) -> Bool {
    readHotSnapshot().plugins.contains { $0 === plugin }
  }

  /// The plugins whose manifests listen to `name`, resolved once per name
  /// per published snapshot.
  private func listeners(for name: String) -> [any ManagedPlugin] {
    hotSnapshotLock.lock()
    defer { hotSnapshotLock.unlock() }
    if let cached = listenersByEventName[name] { return cached }
    let listeners = hotSnapshot.plugins.filter { $0.listens(to: name) }
    if listenersByEventName.count < 256 { listenersByEventName[name] = listeners }
    return listeners
  }

  /// Runs on `queue` after any mutation of the plugin set.
  private func publishHotSnapshot() {
    let plugins = pluginsByID.values.sorted { $0.identifier < $1.identifier }
    var mappingIndex: [ResolvedPluginMapping] = []
    var eventPatterns: [PluginPattern] = []
    var commandIndex: [CommandKey: [CommandTarget]] = [:]
    var wildcardCommandIndex: [String: [CommandTarget]] = [:]
    var registrationRows: [CommandRegistrationTarget] = []
    var bangIndex: [String: [BangTarget]] = [:]
    var bangCandidates: [BangCandidateTarget] = []
    var wildcardBangs: [BangTarget] = []
    var pluginExactBangs: [(pluginID: String, registration: PluginBangRegistration)] = []
    var wildcardBangPluginIDs: [String] = []
    var commandBindings = CommandBindingIndex()
    var commandConfirmations = CommandConfirmationIndex()
    var terminalEmulators: Set<String> = []
    var onDemandHintApps: Set<String> = []
    var ownTextEditingApps: Set<String> = []
    var browserEngines = BrowserEngineTable()
    var queryAliases = QueryAliasTable()
    var helpTopics: [HelpTopic] = []
    var order = 0
    for plugin in plugins {
      let manifest = plugin.manifest
      let rootSelector = PluginSelectorStack([manifest.selector])
      eventPatterns.append(contentsOf: manifest.listen.map(PluginPattern.init))

      // Only the plugin's own commands register for dispatch and completion:
      // a core command it performs is a claim on the source chain.
      for registration in manifest.pluginCommands {
        let command = registration.command.lowercased()
        let subcommand = registration.subcommand.lowercased()
        let target = CommandTarget(
          plugin: plugin, selector: rootSelector, confirm: registration.prompt,
          arguments: registration.arguments)
        registrationRows.append(
          CommandRegistrationTarget(
            selector: rootSelector,
            order: order,
            registration: registration))
        order += 1
        if subcommand == "*" {
          wildcardCommandIndex[command, default: []].append(target)
          continue
        }
        commandIndex[CommandKey(command: command, subcommand: subcommand), default: []]
          .append(target)
      }

      for registration in manifest.bangs {
        let token = registration.token.lowercased()
        guard !token.isEmpty else { continue }
        let resolvedIcon = registration.icon ?? manifest.defaultBangIcon
        let target = BangTarget(
          plugin: plugin,
          token: token,
          description: registration.description,
          selector: Self.flashlightSelector,
          candidateScope: registration.candidateScope,
          icon: resolvedIcon,
          bypassesInitialBarrier: registration.bypassesInitialBarrier)
        if token == "*" {
          wildcardBangs.append(target)
          wildcardBangPluginIDs.append(plugin.identifier)
          continue
        }
        pluginExactBangs.append((pluginID: plugin.identifier, registration: registration))
        bangCandidates.append(
          BangCandidateTarget(
            selector: Self.flashlightSelector,
            candidate: Candidate(
              kind: CandidateFinder.bangKind,
              sourceID: "bang:\(plugin.identifier)",
              source: "bang",
              title: "!\(registration.token)",
              subtitle: registration.description,
              sourcePayload: registration.token,
              icon: resolvedIcon)))
        bangIndex[token, default: []].append(target)
      }

      terminalEmulators.formUnion(manifest.terminalEmulators)
      onDemandHintApps.formUnion(manifest.onDemandHints)
      ownTextEditingApps.formUnion(manifest.ownTextEditing)
      // Security invariant: third-party plugins may never widen the host's
      // `browser_engines` allowlist (which governs host.ae browser targets).
      if plugin.origin == .official {
        browserEngines.merge(manifest.browserEngines)
      }
      queryAliases.merge(manifest.queryAliases)

      commandBindings.add(manifest)
      commandConfirmations.add(manifest)

      for registration in manifest.mappings {
        guard let canonical = NormalModeInterpreter.canonicalizeMappingKey(registration.key) else {
          FlashLog.warn(
            "[plugins] mapping key \"\(registration.key)\" from \(manifest.id) "
              + "failed canonicalization")
          continue
        }
        guard let action = parseMappingCommand(argv: registration.command) else {
          FlashLog.warn(
            "[plugins] mapping command \(registration.command) from \(manifest.id) "
              + "is not a valid argv array (`flash <topic> <action> [--k=v]...`)")
          continue
        }
        if case .shellCommand = action {
          FlashLog.warn(
            "[plugins] mapping command \(registration.command) from \(manifest.id) "
              + "refused: plugin mappings may never run shell commands")
          continue
        }
        mappingIndex.append(
          ResolvedPluginMapping(
            selector: PluginSelectorStack([manifest.selector, registration.selector]),
            priority: registration.priority ?? manifest.priority,
            scope: registration.scope,
            mapping: ModeMapping(
              key: canonical, action: action,
              repeatsOnFinalKey: registration.repeatsOnFinalKey,
              origin: ModeMapping.pluginOrigin(id: manifest.id, name: manifest.name))))
      }

      // Topic names collide on a first-wins basis with the host's topics
      // (see `HelpDocs.allTopics`), so a plugin claiming `flashlight` is
      // shadowed by the host's own topic.
      helpTopics.append(
        contentsOf: manifest.help.topics.map { topic in
          HelpTopic(
            name: topic.name,
            title: topic.title.isEmpty ? topic.name : topic.title,
            summary: topic.summary,
            body: topic.body)
        })
    }

    let snapshot = HotSnapshot(
      sourceAdapters: sourceAdaptersByID.keys.sorted().compactMap { sourceAdaptersByID[$0] },
      plugins: plugins,
      loadFailureStatuses: loadFailureStatuses,
      mappingIndex: mappingIndex,
      eventListenPatterns: eventPatterns,
      commandIndex: commandIndex,
      wildcardCommandIndex: wildcardCommandIndex,
      commandRegistrationIndex: registrationRows,
      bangIndex: bangIndex,
      bangCandidateIndex: bangCandidates,
      wildcardBangTargets: wildcardBangs,
      pluginExactBangs: pluginExactBangs,
      wildcardBangPluginIDs: wildcardBangPluginIDs,
      commandBindings: commandBindings,
      commandConfirmations: commandConfirmations,
      helpTopics: helpTopics,
      presets: PluginPresetMerger.collect(from: plugins.map(\.manifest)))
    // Declared before the snapshot is visible, so every selector resolved
    // against it already sees these apps as terminals.
    TerminalEmulators.declared.declare(terminalEmulators)
    OnDemandHintApps.declared.declare(onDemandHintApps)
    BrowserEngines.declared.declare(browserEngines)
    QueryAliases.declared.declare(queryAliases)
    let ownTextEditingChanged = OwnTextEditingApps.declared.all != ownTextEditingApps
    OwnTextEditingApps.declared.declare(ownTextEditingApps)
    serviceRegistry.updateProviders(from: plugins.map(\.manifest))
    hotSnapshotLock.lock()
    hotSnapshot = snapshot
    hotSnapshotVersion &+= 1
    listenersByEventName.removeAll(keepingCapacity: true)
    hotSnapshotLock.unlock()
    if ownTextEditingChanged {
      DispatchQueue.main.async { [weak self] in self?.onOwnTextEditingAppsChanged?() }
    }
  }

  private func isCurrentGeneration(_ generation: Int) -> Bool {
    desiredState.withLock { $0.isCurrent(generation) }
  }

  var sources: [FlashSource] {
    readHotSnapshot().sourceAdapters
  }

  func start(config: Config) {
    updateConfig(config)
  }

  /// Stops every active plugin for live module deactivation while keeping
  /// manager observers, `onCatalogsChanged`, and `hostRPC` intact so a later
  /// `start(config:)` restarts cleanly without blocking main.
  func suspend() {
    desiredState.withLock { $0.stop() }
    queue.async { [weak self] in
      guard let self else { return }
      for grace in self.pendingHides.values { grace.cancel() }
      self.pendingHides.removeAll()
      self.idleEvictDeadline.cancel()
      let pluginSnapshot = Array(self.pluginsByID.values)
      self.pluginsByID.removeAll()
      self.sourceAdaptersByID.removeAll()
      self.loadFailureStatuses.removeAll()
      self.publishHotSnapshot()
      self.catalogStore.removeAll()
      for plugin in pluginSnapshot {
        plugin.onStatusChanged = nil
        plugin.onLiveSourceChanged = nil
        if let process = plugin as? PluginProcess {
          process.onHostRequest = nil
          process.runningApplicationsProvider = nil
          process.onSubscriptionsChanged = nil
          process.onFilesChanged = nil
        }
      }
      guard !pluginSnapshot.isEmpty else { return }
      DispatchQueue.global(qos: .userInitiated).async {
        Self.stopInParallel(plugins: pluginSnapshot, reason: "module_suspended")
      }
    }
  }

  func stop() {
    if let id = logLevelObserverID {
      FlashLog.removeLevelObserver(id)
      logLevelObserverID = nil
    }
    desiredState.withLock { $0.stop() }
    catalogStore.onCatalogsChanged = nil
    let plugins = queue.sync { () -> [any ManagedPlugin] in
      for grace in pendingHides.values { grace.cancel() }
      pendingHides.removeAll()
      idleEvictDeadline.cancel()
      let pluginSnapshot = Array(pluginsByID.values)
      pluginsByID.removeAll()
      sourceAdaptersByID.removeAll()
      loadFailureStatuses.removeAll()
      publishHotSnapshot()
      return pluginSnapshot
    }
    // Parallel teardown across standalone children and native plugins bounds
    // total shutdown latency to a single grace+kill window (<= 1.5 s).
    Self.stopInParallel(plugins: plugins, reason: "manager_stop")
    for plugin in plugins {
      plugin.onStatusChanged = nil
      plugin.onLiveSourceChanged = nil
      if let process = plugin as? PluginProcess {
        process.onHostRequest = nil
        process.runningApplicationsProvider = nil
        process.onSubscriptionsChanged = nil
        process.onFilesChanged = nil
      }
    }
    hostRPC.shutdown()
    catalogStore.removeAll()
  }

  private static func stopInParallel(
    plugins: [any ManagedPlugin],
    reason: String
  ) {
    let group = DispatchGroup()
    let teardownQueue = DispatchQueue.global(qos: .userInitiated)
    for plugin in plugins {
      group.enter()
      teardownQueue.async {
        plugin.stopAndWait(reason: reason)
        group.leave()
      }
    }
    group.wait()
  }

  func hasListener(for eventName: String) -> Bool {
    !listeners(for: eventName).isEmpty
  }

  func hasListener(for event: HostEvent) -> Bool {
    hasListener(for: event.rawValue)
  }

  private func runningApplicationsSnapshotValue() -> [[String: Any]] {
    runningApplicationsLock.lock()
    defer { runningApplicationsLock.unlock() }
    return latestRunningApplicationsSnapshot
  }

  /// Touched only on `eventQueue`.
  private var lastEmittedRunningApplicationsSignature: [String]?

  /// What identifies a running-apps list: each app's pid and bundle id.
  static func runningApplicationsSignature(_ applications: [[String: Any]]) -> [String] {
    applications.map { "\($0["pid"] as? Int ?? 0):\($0["bundle_id"] as? String ?? "")" }.sorted()
  }

  func cacheRunningApplicationsSnapshot(_ applications: [[String: Any]]) {
    runningApplicationsLock.lock()
    latestRunningApplicationsSnapshot = applications
    runningApplicationsLock.unlock()
    let bundleIDs = Set(
      applications.compactMap { $0["bundle_id"] as? String }.filter { !$0.isEmpty })
    queue.async { [weak self] in
      guard let self else { return }
      self.hasRunningAppsSnapshot = true
      guard self.demandGraph.runningBundleIDs != bundleIDs else { return }
      self.demandGraph.setRunningBundleIDs(bundleIDs)
      self.reconcileDemandOnQueue()
    }
  }

  /// Enumerating the running apps and encoding the full list is work for
  /// `eventQueue`, not the focus change on main that triggers it. The event
  /// fires only when the set of running apps changed: a focus change asks for
  /// it too, and resending an identical list made listeners re-walk every
  /// app on each Cmd-Tab.
  func emitRunningApplicationsChanged(snapshot: @escaping () -> [[String: Any]]) {
    // Runs on `eventQueue` alone; callers hand off a fresh snapshot closure.
    nonisolated(unsafe) let snapshot = snapshot
    eventQueue.async { [weak self] in
      guard let self else { return }
      let applications = snapshot()
      self.cacheRunningApplicationsSnapshot(applications)
      let signature = Self.runningApplicationsSignature(applications)
      guard signature != self.lastEmittedRunningApplicationsSignature else { return }
      self.lastEmittedRunningApplicationsSignature = signature
      self.emitOnEventQueue(.appsChanged(applications))
    }
  }

  func updateConfig(_ config: Config) {
    reconcile(.configure(config))
  }

  /// Restart `ids` under the configuration in effect, read with the request
  /// under one lock: a reconcile taken between a caller's snapshot and its
  /// request cannot drop the request, and a stopped manager drops it on
  /// purpose, having no configuration.
  private func requestRestarts(_ ids: Set<String>) {
    reconcile(.restart(ids))
  }

  private func reconcile(_ request: DesiredState.Request) {
    guard let reconciliation = desiredState.withLock({ $0.request(request) }) else { return }
    let config = reconciliation.config
    let generation = reconciliation.generation
    // Network materialization never occupies the manager or input queues.
    // Pending restart IDs survive superseded reloads, so simultaneous binary
    // changes cannot silently lose all but the final plugin's restart.
    materializeQueue.async { [weak self] in
      guard let self, self.isCurrentGeneration(generation) else { return }
      var thirdParty: [(root: URL, origin: PluginOrigin)] = []
      for ref in config.plugins.thirdParty {
        if let materialized = self.repository.materialize(ref) { thirdParty.append(materialized) }
      }
      let resolvedThirdParty = thirdParty
      self.queue.async {
        guard let restartIDs = self.desiredState.withLock({ $0.takeRestarts(for: generation) })
        else { return }
        self.reloadDesiredPlugins(
          config: config, thirdParty: resolvedThirdParty, restartIDs: restartIDs)
      }
    }
  }

  /// A desktop widget became visible or fully covered. A covered widget stops
  /// observing its plugins' segments after `hiddenWidgetGraceMs`; one shown
  /// again observes them at once.
  func setWidgetVisible(name: String, _ visible: Bool) {
    queue.async { [weak self] in
      guard let self else { return }
      self.pendingHides.removeValue(forKey: name)?.cancel()
      guard !visible else {
        if self.hiddenWidgets.remove(name) != nil { self.applyObservedStatus() }
        return
      }
      let grace = PollDeadline(
        "core:widget_hidden:\(name)", priority: .low, on: self.queue)
      self.pendingHides[name] = grace
      grace.arm(afterMs: Self.hiddenWidgetGraceMs) { [weak self] in
        guard let self else { return }
        self.pendingHides[name] = nil
        if self.hiddenWidgets.insert(name).inserted { self.applyObservedStatus() }
      }
    }
  }

  /// The plugin segments a status surface shows now, each `<plugin>.<segment>`:
  /// the status controller's required set, in which a covered widget and a
  /// closed text popup count for nothing. Each plugin hears its own part as
  /// `core:status.observed`; whether a status-bound plugin runs stays the
  /// configuration's (`applyObservedStatus`).
  func setShownStatusSegments(_ segments: Set<String>) {
    let shown = Self.statusSegmentsByPlugin(segments)
    // Runs on the manager's queue alone, which confines what it touches.
    nonisolated(unsafe) let apply: () -> Void = { [weak self] in
      guard let self, self.shownStatusSegments != shown else { return }
      self.shownStatusSegments = shown
      self.applyObservedStatus()
    }
    queue.async { apply() }
  }

  /// `<plugin>.<segment>` keys by plugin id. A key without a segment
  /// (`flash.plugins.loaded_count`) is no plugin's.
  static func statusSegmentsByPlugin(_ keys: Set<String>) -> [String: Set<String>] {
    var segments: [String: Set<String>] = [:]
    for key in keys {
      guard let dot = key.firstIndex(of: ".") else { continue }
      segments[String(key[..<dot]), default: []].insert(String(key[key.index(after: dot)...]))
    }
    return segments
  }

  /// Re-derive, without reloading any plugin, which segments the running
  /// plugins' surfaces show now (`shownStatusSegments`) and which
  /// status-bound plugins the configuration's surfaces keep running. The
  /// two differ on purpose: a value only a closed text popup reads is not
  /// observed, yet its plugin stays up, so opening the popup spawns nothing.
  private func applyObservedStatus() {
    guard let config = desiredState.withLock({ $0.config }) else { return }
    let read = config.statusSegmentsRead(hiddenWidgets: hiddenWidgets)
    for (id, plugin) in pluginsByID {
      // The segments first, as on reload: a plugin that becomes observed
      // spawns now and must hear the new set after its initialize.
      if let shownStatusSegments {
        plugin.setObservedStatusSegments(shownStatusSegments[id] ?? [])
      }
      plugin.setStatusObserved(read[id] != nil)
    }
    demandGraph.setObservedStatusSegments(shownStatusSegments ?? read)
    reconcileDemandOnQueue()
  }

  /// Evaluates `DemandGraph` across all loaded plugins on `queue`, updating
  /// app-scoped dormancy suppression, evicting expired idle plugins past their
  /// `idle_ttl_ms`, and arming the single idle-eviction `PollDeadline`.
  private func reconcileDemandOnQueue() {
    let nowNs = DispatchTime.now().uptimeNanoseconds
    let manifests = pluginsByID.values.map(\.manifest)
    let terminals = TerminalEmulators.declared.all
    let demands = demandGraph.evaluate(
      manifests: manifests, terminalBundleIDs: terminals, nowNs: nowNs)

    hotSnapshotLock.lock()
    latestDemands = demands
    hotSnapshotLock.unlock()

    for plugin in pluginsByID.values {
      guard let process = plugin as? PluginProcess else { continue }
      let manifest = process.manifest
      let isAppScoped =
        !manifest.selector.onlyBundleIDs.isEmpty || manifest.selector.onlyTerminals
        || !manifest.browserEngines.engines.isEmpty
      if hasRunningAppsSnapshot, isAppScoped, let demand = demands[manifest.id] {
        process.setDemandSuppressed(!demand.isDemanded)
      } else {
        process.setDemandSuppressed(false)
      }
    }

    let expired = demandGraph.expiredIdlePlugins(
      manifests: manifests, terminalBundleIDs: terminals, nowNs: nowNs)
    for id in expired {
      demandGraph.markEvicted(pluginID: id)
      (pluginsByID[id] as? PluginProcess)?.evictForIdle()
    }

    if let delayMs = demandGraph.nextEvictionDelayMs(
      manifests: manifests, terminalBundleIDs: terminals, nowNs: nowNs)
    {
      idleEvictDeadline.arm(afterMs: delayMs) { [weak self] in
        self?.reconcileDemandOnQueue()
      }
    } else {
      idleEvictDeadline.cancel()
    }
  }

  private func reloadDefinition(_ plugin: PluginProcess) {
    queue.async { [weak self, weak plugin] in
      guard let self, let plugin, self.pluginsByID[plugin.identifier] === plugin else { return }
      self.requestRestarts([plugin.identifier])
    }
  }

  /// Events leave the caller at once: with no listener nothing happens, and
  /// otherwise encoding (a full running-app list, clipboard text) and fan-out
  /// run on `eventQueue`, whose serial order keeps delivery in emit order.
  func emit(_ event: PluginEvent) {
    if event.name == HostEvent.appsChanged.rawValue,
      let apps = event.payload["running_applications"] as? [[String: Any]]
    {
      cacheRunningApplicationsSnapshot(apps)
    }
    guard hasListener(for: event.name) else { return }
    eventQueue.async { [weak self] in self?.emitOnEventQueue(event) }
  }

  /// Host-side predicated event filtering: evaluates every plugin's dynamic
  /// `EventRule`s (event glob, pid, bundle_id, notifications) BEFORE encoding
  /// any wire payload, encoding once only when at least one out-of-process
  /// plugin matched.
  private func emitOnEventQueue(_ event: PluginEvent) {
    let candidates = listeners(for: event.name)
    guard !candidates.isEmpty else { return }
    let matched = candidates.filter { $0.matchesEvent(event) }
    guard !matched.isEmpty else { return }
    var event = event
    if event.wireValue == nil, matched.contains(where: { $0 is PluginProcess }) {
      event.wireValue = PluginWireCodec.encodeAnyObject(event.wirePayload)
    }
    for plugin in matched {
      plugin.sendEvent(event)
    }
  }

  private let eventQueue = DispatchQueue(label: "flash.plugins.events", qos: .userInitiated)

  /// Returns true when a plugin owns `(command, subcommand)` and the
  /// invocation was dispatched (synchronous ownership check). The plugin
  /// runs asynchronously; `onResult` delivers how its `perform` settled.
  /// `count` is the NORMAL count typed before the command's key: the plugin
  /// gets it in one `perform`, never as that many. `confirmed` says the
  /// user answered a question first; the caller asks
  /// (`ownCommandConfirmation`), this only dispatches. A named command gets
  /// its arguments in the spelling its declaration gives them; words the
  /// declaration does not accept reach no plugin and settle as a failure.
  @discardableResult
  func invoke(
    command: String,
    subcommand: String,
    args: [String],
    count: Int = 1,
    confirmed: Bool = false,
    in context: PluginSelectorContext = PluginSelectorContext(),
    onResult: ((PluginCommandResult) -> Void)? = nil
  ) -> Bool {
    let snapshot = readHotSnapshot()
    let lcCommand = command.lowercased()
    let key = CommandKey(command: lcCommand, subcommand: subcommand.lowercased())
    // Exact `(command, subcommand)` first; on a miss, fall back to a wildcard
    // command that consumes the whole remainder (the parsed subcommand token
    // is really the first arg, e.g. `:calc 2 + 2`). An app-scoped command is
    // only owned here when its gate matches the focused app.
    let resolved: (target: CommandTarget, subcommand: String, args: [String])?
    if let target = Self.bestTarget(
      snapshot.commandIndex[key] ?? [],
      in: context,
      specificity: { $0.specificity(in: $1) })
    {
      // The registration matched case-insensitively; the plugin gets the
      // name it registered, not the typed case (`:tmux Session`).
      guard let declared = (target.arguments ?? .none).canonical(args) else {
        onResult?(
          PluginCommandResult(
            ok: false,
            error: Self.invalidArgumentsMessage(
              command: lcCommand, subcommand: key.subcommand, args: args)))
        return true
      }
      resolved = (target, key.subcommand, declared)
    } else if let target = Self.bestTarget(
      snapshot.wildcardCommandIndex[lcCommand] ?? [],
      in: context,
      specificity: { $0.specificity(in: $1) })
    {
      resolved = (target, "", [subcommand] + args)
    } else {
      resolved = nil
    }
    guard let resolved else { return false }
    performCommand(
      plugin: resolved.target.plugin,
      command: lcCommand,
      subcommand: resolved.subcommand,
      args: resolved.args,
      count: count,
      confirmed: confirmed,
      onResult: onResult)
    return true
  }

  /// The question a plugin's own command asks first (`confirm` on its
  /// `commands[]` entry), or nil when the plugin that would run the words
  /// here declares none. Resolved as `invoke` resolves its target; a `*`
  /// wildcard never carries one.
  func ownCommandConfirmation(
    command: String, subcommand: String,
    in context: PluginSelectorContext = PluginSelectorContext()
  ) -> String? {
    let key = CommandKey(command: command.lowercased(), subcommand: subcommand.lowercased())
    return Self.bestTarget(
      readHotSnapshot().commandIndex[key] ?? [], in: context,
      specificity: { $0.specificity(in: $1) })?.confirm
  }

  /// Why words the declaration refuses run nothing, in the words the
  /// command line and the CLI use for a core command's.
  static func invalidArgumentsMessage(command: String, subcommand: String, args: [String])
    -> String
  {
    "unknown command or invalid arguments: "
      + ([command, subcommand] + args).joined(separator: " ")
  }

  /// What a plugin's own command declares it takes (`args` on its
  /// `commands[]` entry; none without the key), resolved as `invoke`
  /// resolves its target. Nil when the words reach a `*` wildcard, which
  /// takes them as typed, or no plugin here.
  func ownCommandArguments(
    command: String, subcommand: String,
    in context: PluginSelectorContext = PluginSelectorContext()
  ) -> DeclaredArguments? {
    let key = CommandKey(command: command.lowercased(), subcommand: subcommand.lowercased())
    return Self.bestTarget(
      readHotSnapshot().commandIndex[key] ?? [], in: context,
      specificity: { $0.specificity(in: $1) })?.arguments
  }

  /// The params of one `perform {kind: "command"}` for a plugin's own
  /// command or a bang (`perform_command`): the two words and the argument
  /// words, and `count` only above 1.
  static func commandParams(
    command: String, subcommand: String, args: [String], count: Int = 1
  ) -> [String: Any] {
    var params: [String: Any] = ["command": command, "subcommand": subcommand, "args": args]
    let count = min(max(count, 1), PluginProtocol.maxCommandCount)
    if count > 1 { params["count"] = count }
    return params
  }

  /// Dispatch one `perform {kind: "command"}` and adapt the trichotomy to
  /// the result command callers consume.
  private func performCommand(
    plugin: any ManagedPlugin,
    command: String,
    subcommand: String,
    args: [String],
    count: Int = 1,
    confirmed: Bool = false,
    variant: CommandLineSubmitVariant? = nil,
    targetPID: pid_t? = nil,
    onResult: ((PluginCommandResult) -> Void)?
  ) {
    let clampedCount = min(max(count, 1), PluginProtocol.maxCommandCount)
    let request = ProtocolV1.PerformParams.command(
      command: command,
      subcommand: subcommand,
      args: args,
      context: nil,
      count: clampedCount > 1 ? UInt32(clampedCount) : nil,
      confirmed: confirmed ? true : nil,
      variant: PluginWireCodec.wireSubmitVariant(variant),
      targetPID: targetPID)
    let demandTag =
      command == plugin.identifier
      ? "bang:\(subcommand.lowercased())"
      : "command:\(command.lowercased())"
    let pluginID = plugin.identifier
    queue.async { [weak self] in
      guard let self else { return }
      self.demandGraph.beginDemand(pluginID: pluginID, tag: demandTag)
      self.reconcileDemandOnQueue()
    }
    plugin.perform(request) { [weak self] outcome in
      if let self {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        self.queue.async { [weak self] in
          guard let self else { return }
          self.demandGraph.endDemand(pluginID: pluginID, tag: demandTag, nowNs: nowNs)
          self.reconcileDemandOnQueue()
        }
      }
      switch outcome {
      case .performed(let pid, let navigationURL, let message, let alert):
        FlashLog.debug(
          "[plugin] command=\(command) subcommand=\(subcommand) ok=true "
            + "target_pid=\(pid.map(String.init) ?? "nil") "
            + "navigation_scheme=\(navigationURL?.scheme ?? "nil")")
        onResult?(
          PluginCommandResult(
            ok: true, targetPID: pid, navigationURL: navigationURL, message: message,
            alert: alert))
      case .unhandled:
        FlashLog.debug(
          "[plugin] command=\(command) subcommand=\(subcommand) unhandled")
        onResult?(.unhandled)
      case .failed(let error):
        FlashLog.plugin(
          .warn,
          pluginID: plugin.identifier,
          message: "[plugin] command failed command=\(command) subcommand=\(subcommand)",
          fields: [
            "command": command,
            "subcommand": subcommand,
            "error": error,
          ])
        onResult?(PluginCommandResult(ok: false, error: error))
      }
    }
  }

  /// Returns true when a plugin owns the flashlight bang `token` (an exact
  /// registration, or a `"*"` catch-all) and the bang was dispatched. `query`
  /// is the remainder after the bang; it is forwarded as whitespace-split
  /// `args`, with the plugin id as the command and the bang itself as the
  /// subcommand. The plugin runs asynchronously;
  /// `onResult` mirrors ``invoke(command:…)``.
  @discardableResult
  func invokeBang(
    token: String,
    query: String,
    in context: PluginSelectorContext = PluginSelectorContext(),
    variant: CommandLineSubmitVariant? = nil,
    targetPID: pid_t? = nil,
    onResult: ((PluginCommandResult) -> Void)? = nil
  ) -> Bool {
    let snapshot = readHotSnapshot()
    let lcToken = token.lowercased()
    let target =
      Self.bestTarget(
        snapshot.bangIndex[lcToken] ?? [],
        in: context,
        specificity: { $0.specificity(in: $1) })
      ?? Self.bestTarget(
        snapshot.wildcardBangTargets,
        in: context,
        specificity: { $0.specificity(in: $1) })
    guard let target else { return false }
    let args = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    performCommand(
      plugin: target.plugin,
      command: target.plugin.identifier,
      subcommand: token,
      args: args,
      variant: variant,
      targetPID: targetPID,
      onResult: onResult)
    return true
  }

  /// True when a loaded plugin declares `token` by name for this context,
  /// the `*` catch-all aside: such a bang keeps its owner over a user's.
  func declaresBang(
    token: String, in context: PluginSelectorContext = PluginSelectorContext()
  ) -> Bool {
    Self.bestTarget(
      readHotSnapshot().bangIndex[token.lowercased()] ?? [], in: context,
      specificity: { $0.specificity(in: $1) }) != nil
  }

  /// Whether the exact bang registration for `token` declares that submitting
  /// or locking it may bypass the initial catalog gather barrier.
  func bangBypassesInitialBarrier(
    token: String, in context: PluginSelectorContext = PluginSelectorContext()
  ) -> Bool {
    Self.bestTarget(
      readHotSnapshot().bangIndex[token.lowercased()] ?? [], in: context,
      specificity: { $0.specificity(in: $1) })?.bypassesInitialBarrier == true
  }

  /// The candidate scope declared by the bang registration matching `token`
  /// (`source:` or `type:`). Plugins share the exact same scope granularity as
  /// core bangs.
  func bangCandidateScope(
    token: String,
    in context: PluginSelectorContext = PluginSelectorContext()
  ) -> SourceScope? {
    let snapshot = readHotSnapshot()
    let lcToken = token.lowercased()
    return Self.bestTarget(
      snapshot.bangIndex[lcToken] ?? [],
      in: context,
      specificity: { $0.specificity(in: $1) })?.candidateScope
  }

  /// Every exact plugin bang bound to a candidate scope (`token` -> `scope`),
  /// used by speculative JIT preloading so plugin bangs preload identically to
  /// core bangs.
  func boundPluginBangs(
    in context: PluginSelectorContext = PluginSelectorContext()
  ) -> [(token: String, scope: SourceScope)] {
    let snapshot = readHotSnapshot()
    var result: [(token: String, scope: SourceScope)] = []
    for (token, targets) in snapshot.bangIndex {
      guard
        let best = Self.bestTarget(targets, in: context, specificity: { $0.specificity(in: $1) }),
        let scope = best.candidateScope
      else { continue }
      result.append((token, scope))
    }
    return result.sorted { $0.token < $1.token }
  }

  func invalidatePrewarmCache(pluginID: String? = nil, source: String? = nil) {
    nonisolated(unsafe) let adapters = readHotSnapshot().sourceAdapters
    DispatchQueue.main.async {
      for adapter in adapters {
        if let pluginID, adapter.identifier != "plugin:\(pluginID)" { continue }
        adapter.invalidatePrewarmCache(source: source)
      }
    }
  }

  /// Monotonic snapshot version incremented whenever plugin manifests/bangs
  /// reload, used to invalidate resident-level bang/completion caches in O(1).
  func hotSnapshotGeneration() -> UInt64 {
    hotSnapshotLock.lock()
    defer { hotSnapshotLock.unlock() }
    return hotSnapshotVersion
  }

  /// Synthetic flashlight rows for every exact-token bang registration
  /// (the `"*"` catch-all has no concrete token to list — typed `!<token>`
  /// queries surface it live instead). Two sources combine here:
  ///   * **Manifest bangs** — declared statically in `manifest.json`,
  ///     listed in every app (a bang never depends on the focused app). Used
  ///     by plugins with a small fixed set of bangs.
  ///   * **Published dynamic bangs** — kind="bang" rows the plugin keeps in
  ///     its pushed catalog (searchproviders: its DuckDuckGo and Kagi bang
  ///     rows). Those are *not* returned here; they
  ///     reach the flashlight pool through the catalog store and are
  ///     combined with the static rows in
  ///     `NormalModeCoordinator.bangListCandidates`.
  /// Plugins should not duplicate a token across both surfaces; if they
  /// do, both rows will appear.
  func bangCandidates(in context: PluginSelectorContext = PluginSelectorContext()) -> [Candidate] {
    readHotSnapshot().bangCandidateIndex
      .filter { $0.selector.matches(context) }
      .map(\.candidate)
  }

  /// Command registrations available for completion in the active-window
  /// context. More specific registrations are listed first.
  func commandRegistrations(in context: PluginSelectorContext = PluginSelectorContext())
    -> [PluginCommandRegistration]
  {
    var out: [(score: Int, order: Int, registration: PluginCommandRegistration)] = []
    for item in readHotSnapshot().commandRegistrationIndex {
      guard let score = item.selector.specificity(in: context) else { continue }
      out.append((score, item.order, item.registration))
    }
    return
      out
      .sorted {
        if $0.score != $1.score { return $0.score > $1.score }
        return $0.order < $1.order
      }
      .map(\.registration)
  }

  /// What the focused app does for the command `key` names when no source
  /// performs it there (manifest `bindings`), or nil when no plugin binds it.
  func commandBinding(
    _ key: CommandBindingKey, index: Int? = nil, in context: PluginSelectorContext
  ) -> CommandBinding? {
    readHotSnapshot().commandBindings.binding(key, index: index, in: context)
  }

  /// Builds the unified `BangRegistry` for the current plugin snapshot and user
  /// `[flashlight.bangs]` config so wildcard `*` providers automatically exclude
  /// every Core, Plugin exact, and User bang token.
  func bangRegistry(userBangs: [String: Config.Flashlight.Bang] = [:]) -> BangRegistry {
    let snapshot = readHotSnapshot()
    return BangRegistry(
      core: CoreBangs.all,
      pluginExact: snapshot.pluginExactBangs,
      user: userBangs,
      wildcardPluginIDs: snapshot.wildcardBangPluginIDs)
  }

  /// Filters out wildcard catalog bang rows shadowed by any Core, exact Plugin,
  /// or User bang token.
  func filterWildcardBangRows(
    _ rows: [Candidate],
    userBangs: [String: Config.Flashlight.Bang] = [:]
  ) -> [Candidate] {
    bangRegistry(userBangs: userBangs).filterWildcardRows(rows)
  }

  /// The question an applicable plugin asks before `name` in the focused app
  /// (`confirm` on its `commands[]` entry), tied to `handlerChain` when
  /// supplied, or nil when none gates it.
  func commandConfirmation(
    _ name: CommandName,
    in context: PluginSelectorContext,
    handlerChain: [String]? = nil
  ) -> String? {
    readHotSnapshot().commandConfirmations.prompt(
      for: name, in: context, handlerChain: handlerChain)
  }

  /// Every command a plugin binds in the focused app, with its winner.
  func commandBindingResolutions(
    in context: PluginSelectorContext
  ) -> [(CommandBindingKey, CommandBindingIndex.Resolution)] {
    readHotSnapshot().commandBindings.resolutions(in: context)
  }

  /// Whether some plugin binds `chord` for the focused app itself: the app
  /// runs it as a shortcut, so synthesizing it never types text.
  func declaresBinding(
    key: CGKeyCode, flags: CGEventFlags, in context: PluginSelectorContext
  ) -> Bool {
    readHotSnapshot().commandBindings.declares(key: key, flags: flags, in: context)
  }

  /// Plugin mappings applicable to `context`, as
  /// `(priority, scope, mapping)` tuples for `EffectiveMappings.merge`.
  func mappings(
    in context: PluginSelectorContext
  ) -> [(priority: Int, scope: ModeScope, mapping: ModeMapping)] {
    readHotSnapshot().mappingIndex
      .compactMap { item in
        guard let specificity = item.selector.specificity(in: context) else { return nil }
        return (item.priority + specificity, item.scope, item.mapping)
      }
  }

  /// Help topics every loaded plugin contributes via `manifest.help.topics`,
  /// flattened into the host's `HelpTopic` type at snapshot-publish time so
  /// `:help` never touches the manager queue.
  func pluginHelpTopics() -> [HelpTopic] {
    readHotSnapshot().helpTopics
  }

  /// Plugin-declared `status_modules`, `popups`, `widgets`, and `monitors`
  /// presets across all loaded plugins.
  func pluginPresets() -> PluginPresetMerger.Presets {
    readHotSnapshot().presets
  }

  func pluginStatuses() -> [PluginStatus] {
    let snapshot = readHotSnapshot()
    // statusSnapshot() hops onto each plugin's own queue — never the
    // manager queue, which may be mid-reconcile.
    return (snapshot.plugins.map { $0.statusSnapshot() } + snapshot.loadFailureStatuses)
      .sorted { $0.id < $1.id }
  }

  /// Live report for `flash plugins status [--json]`.
  struct PluginsStatusReport {
    struct Entry {
      let status: PluginStatus
      let demand: DemandGraph.PluginDemand?
    }

    let entries: [Entry]

    var text: String {
      let idWidth = max(6, entries.map { $0.status.id.count }.max() ?? 6)
      var lines: [String] = [
        "\("PLUGIN".padding(toLength: idWidth, withPad: " ", startingAt: 0))  STATE      ACTIVATION       PID     RSS       DEMAND"
      ]
      for entry in entries {
        let s = entry.status
        let id = s.id.padding(toLength: idWidth, withPad: " ", startingAt: 0)
        let state = s.state.padding(toLength: 9, withPad: " ", startingAt: 0)
        let activation = (s.activation.isEmpty ? "-" : s.activation).padding(
          toLength: 15, withPad: " ", startingAt: 0)
        let pid = (s.pid.map(String.init) ?? "-").padding(toLength: 6, withPad: " ", startingAt: 0)
        let rss: String = {
          guard let bytes = s.memoryBytes else { return "-" }
          let mib = Double(bytes) / (1024.0 * 1024.0)
          return String(format: "%.1f MiB", mib)
        }().padding(toLength: 8, withPad: " ", startingAt: 0)
        let demandSummary: String = {
          guard let d = entry.demand else { return "-" }
          if d.reasons.isEmpty {
            return d.idleTTLMs.map { "idle (ttl \($0)ms)" } ?? "dormant"
          }
          return d.reasons.map(\.description).sorted().joined(separator: ",")
        }()
        lines.append("\(id)  \(state)  \(activation)  \(pid)  \(rss)  \(demandSummary)")
      }
      return lines.joined(separator: "\n")
    }

    var jsonObject: [String: Any] {
      [
        "plugins": entries.map { entry -> [String: Any] in
          var row = entry.status.jsonObject
          if let d = entry.demand {
            row["demanded"] = d.isDemanded
            row["demand_reasons"] = d.reasons.map(\.description).sorted()
            row["active_modules"] = d.activeModules.sorted()
            row["idle_ttl_ms"] = d.idleTTLMs ?? NSNull()
          } else {
            row["demanded"] = false
            row["demand_reasons"] = []
            row["active_modules"] = []
            row["idle_ttl_ms"] = NSNull()
          }
          return row
        }
      ]
    }
  }

  func pluginsStatusReport() -> PluginsStatusReport {
    let statuses = pluginStatuses()
    hotSnapshotLock.lock()
    let demands = latestDemands
    hotSnapshotLock.unlock()
    return PluginsStatusReport(
      entries: statuses.map { PluginsStatusReport.Entry(status: $0, demand: demands[$0.id]) })
  }

  /// The status bar's per-publish read: id/state/error flag/segments only —
  /// no rusage syscall, no commands copy. Fires on the clock tick and every
  /// focus change, so it must stay allocation-light.
  /// Plugin id → the status names each loaded plugin's manifest declares.
  func declaredStatusSegments() -> [String: Set<String>] {
    Dictionary(
      readHotSnapshot().plugins.map { ($0.manifest.id, Set($0.manifest.status)) },
      uniquingKeysWith: { $0.union($1) })
  }

  /// The macOS grants loaded plugins declare (manifest `permissions`), each
  /// with the sorted ids of the plugins that declare it.
  func declaredPermissions() -> [PluginPermission: [String]] {
    Self.declaredPermissions(in: readHotSnapshot().plugins.map(\.manifest))
  }

  static func declaredPermissions(in manifests: [PluginManifest]) -> [PluginPermission: [String]] {
    var declared: [PluginPermission: [String]] = [:]
    for manifest in manifests {
      for permission in manifest.permissions {
        declared[permission, default: []].append(manifest.id)
      }
    }
    return declared.mapValues { $0.sorted() }
  }

  /// Non-blocking count of plugins that failed to load or parked in `.failed`
  /// (lock read only; no process sampling or IPC).
  var failedPluginCount: Int {
    let snapshot = readHotSnapshot()
    let runtimeFailed = snapshot.plugins.reduce(0) { count, plugin in
      count + (plugin.statusBarInfo().state == PluginRuntimeState.failed.rawValue ? 1 : 0)
    }
    return runtimeFailed + snapshot.loadFailureStatuses.count
  }

  func statusBarInfos() -> [PluginStatusBarInfo] {
    let snapshot = readHotSnapshot()
    // statusBarInfo() reads each process's own lock — no manager queue hop.
    return snapshot.plugins.map { $0.statusBarInfo() }
      + snapshot.loadFailureStatuses.map {
        PluginStatusBarInfo(id: $0.id, state: $0.state, hasError: true, statusSegments: [:])
      }
  }

  private func reloadDesiredPlugins(
    config: Config, thirdParty: [(root: URL, origin: PluginOrigin)], restartIDs: Set<String> = []
  ) {
    var desired: [(root: URL, origin: PluginOrigin)] = PluginRepository.officialPluginRoots().map {
      ($0, .official)
    }
    desired.append(contentsOf: thirdParty)

    // Load manifests through the binary index cache (zero JSON parsing on
    // unchanged files; immediate invalidation on mtime/size/inode/file changes).
    let cacheBatch = manifestCache.loadAll(roots: desired.map(\.root), pruneMissing: true)
    let loadedDesired: [(root: URL, origin: PluginOrigin, result: Result<PluginManifest, Error>)] =
      zip(desired, cacheBatch.results).map { item, loaded in
        (item.root, item.origin, loaded.result)
      }

    loadFailureStatuses.removeAll()
    var nextIDs = Set<String>()
    var replacements: [Replacement] = []
    let enabledWidgets = Set(config.enabledWidgets.keys)
    hiddenWidgets.formIntersection(enabledWidgets)
    for name in pendingHides.keys where !enabledWidgets.contains(name) {
      pendingHides.removeValue(forKey: name)?.cancel()
    }
    let statusRead = config.statusSegmentsRead(hiddenWidgets: hiddenWidgets)

    var ledgerEntries: [NamespaceLedger.Entry] = []
    var seenClaimIDs = Set<String>()
    for entry in loadedDesired {
      guard case .success(let manifest) = entry.result,
        config.plugins.isPluginEnabled(manifest, origin: entry.origin),
        seenClaimIDs.insert(manifest.id).inserted
      else { continue }
      ledgerEntries.append(NamespaceLedger.Entry(manifest: manifest, origin: entry.origin))
    }
    let ledgerFailures = NamespaceLedger.rejectedPlugins(ledgerEntries)

    func makeSourceAdapter(for plugin: any ManagedPlugin) -> PluginFlashSource {
      PluginFlashSource(
        plugin: plugin,
        store: catalogStore,
        hasGrantedAppItemsAccess: { [weak self] kinds, done in
          guard let self else {
            nonisolated(unsafe) let done = done
            DispatchQueue.main.async { done(false) }
            return
          }
          self.hostRPC.hasGrantedAppItemsAccess(for: kinds, completion: done)
        },
        onRowActionAlert: { [weak self] alert in
          self?.onRowActionAlert?(alert)
        })
    }

    for entry in loadedDesired {
      do {
        let manifest = try entry.result.get()
        if !config.plugins.isPluginEnabled(manifest, origin: entry.origin) {
          FlashLog.info(
            "[plugins] disabled plugin \(manifest.id) skipped",
            fields: ["id": manifest.id, "root": entry.root.path])
          continue
        }
        if nextIDs.contains(manifest.id) {
          FlashLog.warn(
            "[plugins] duplicate plugin id \(manifest.id) ignored",
            fields: ["id": manifest.id, "root": entry.root.path])
          continue
        }
        if let reason = ledgerFailures[manifest.id] {
          throw PluginError.commandConflict(reason)
        }
        nextIDs.insert(manifest.id)

        // Pure declarative data packs (e.g. `defaults`, `emojis`) never spawn a process.
        if manifest.isDataPack {
          let existing = pluginsByID[manifest.id]
          if let existingPack = existing as? PluginDataPack,
            existingPack.root == entry.root, existingPack.manifest == manifest
          {
            if restartIDs.contains(manifest.id) {
              existingPack.reload(reason: "definition_reload")
            }
            continue
          }
          let pack = PluginDataPack(
            root: entry.root, manifest: manifest, origin: entry.origin, catalogStore: catalogStore)
          pluginsByID[manifest.id] = pack
          if manifest.providesCandidates {
            sourceAdaptersByID[manifest.id] = makeSourceAdapter(for: pack)
          } else {
            sourceAdaptersByID.removeValue(forKey: manifest.id)
          }
          if existing != nil || manifest.providesCandidates {
            replacements.append(
              Replacement(previous: existing, dropsCatalog: existing != nil, plugin: pack))
          }
          continue
        }

        var authoredSettings = config.plugins.settings[manifest.id] ?? [:]
        if manifest.id == "telemetry" {
          // `[telemetry.receiver]` is the canonical user config for the loopback
          // OTLP receiver; project it onto the `telemetry` plugin's declared settings.
          let receiver = config.telemetry.receiver
          if authoredSettings["enabled"] == nil {
            authoredSettings["enabled"] = .bool(receiver.enabled)
          }
          if authoredSettings["port"] == nil { authoredSettings["port"] = .int(receiver.port) }
          if authoredSettings["token"] == nil {
            authoredSettings["token"] = .string(receiver.token)
          }
          if authoredSettings["max_series"] == nil {
            authoredSettings["max_series"] = .int(receiver.maxSeries)
          }
          if authoredSettings["max_points"] == nil {
            authoredSettings["max_points"] = .int(receiver.maxPoints)
          }
          if authoredSettings["max_logs"] == nil {
            authoredSettings["max_logs"] = .int(receiver.maxLogs)
          }
          if authoredSettings["max_spans"] == nil {
            authoredSettings["max_spans"] = .int(receiver.maxSpans)
          }
        }
        let resolved = PluginSettings.resolve(
          declared: manifest.settings, authored: authoredSettings)
        for (key, problem) in resolved.problems {
          FlashLog.warn(
            "[plugins] setting ignored: \(problem.message(path: "plugins.\(manifest.id).\(key)"))",
            fields: ["id": manifest.id, "setting": key])
        }
        let settings = resolved.values
        let observedSegments = shownStatusSegments.map { $0[manifest.id] ?? [] }
        let statusObserved = statusRead[manifest.id] != nil
        let existing = pluginsByID[manifest.id]
        if let existingProcess = existing as? PluginProcess,
          existingProcess.root == entry.root, existingProcess.manifest == manifest,
          existingProcess.watchesFiles == config.plugins.watchingEnabled
        {
          if existingProcess.settings == settings {
            if let observedSegments { existingProcess.setObservedStatusSegments(observedSegments) }
            existingProcess.setStatusObserved(statusObserved)
            if restartIDs.contains(manifest.id) {
              existingProcess.blueGreenReload(reason: "definition_reload")
            }
            continue
          }
          let fsReadSettingsChanged =
            (manifest.sandboxSpec?.fsReadSettings ?? []).contains {
              existingProcess.settings[$0] != settings[$0]
            }
          let listenSettingsChanged =
            [
              manifest.sandboxSpec?.loopbackListenPortSetting,
              manifest.sandboxSpec?.loopbackListenEnabledSetting,
            ].compactMap { $0 }.contains {
              existingProcess.settings[$0] != settings[$0]
            }
          if manifest.fetchSettings.isEmpty,
            !fsReadSettingsChanged,
            !listenSettingsChanged,
            existingProcess.settings["sandbox"] == settings["sandbox"]
          {
            if let observedSegments { existingProcess.setObservedStatusSegments(observedSegments) }
            existingProcess.setStatusObserved(statusObserved)
            existingProcess.updateSettings(settings)
            continue
          }
        }
        let isAppScoped =
          !manifest.selector.onlyBundleIDs.isEmpty || manifest.selector.onlyTerminals
          || !manifest.browserEngines.engines.isEmpty
        let initialDemandSuppressed: Bool = {
          guard hasRunningAppsSnapshot, isAppScoped else { return false }
          let demand = demandGraph.evaluateOne(
            manifest,
            terminalBundleIDs: TerminalEmulators.declared.all,
            nowNs: DispatchTime.now().uptimeNanoseconds)
          return !demand.isDemanded
        }()
        if baseDataDir == PluginRepository.defaultDataDir() {
          if manifest.id == "clipboard" {
            ClipboardHistoryMigration.migrateIfNeeded(
              into: baseDataDir.appendingPathComponent("clipboard", isDirectory: true))
          } else if manifest.id == "tiling" {
            TilingLayoutMigration.migrateIfNeeded(
              into: baseDataDir.appendingPathComponent("tiling", isDirectory: true))
          } else if manifest.id == "marks" {
            MarksMigration.migrateIfNeeded(
              into: baseDataDir.appendingPathComponent("marks", isDirectory: true))
          } else if manifest.id == "monitors" {
            MonitorRunsMigration.migrateIfNeeded(into: baseDataDir)
          }
        }
        let plugin = PluginProcess(
          root: entry.root,
          manifest: manifest,
          origin: entry.origin,
          baseDataDir: baseDataDir,
          watchFiles: config.plugins.watchingEnabled,
          settings: settings,
          statusObserved: statusObserved,
          demandSuppressed: initialDemandSuppressed,
          observedStatusSegments: observedSegments)
        plugin.catalogStore = catalogStore
        plugin.runningApplicationsProvider = { [weak self] in
          self?.runningApplicationsSnapshotValue() ?? []
        }
        plugin.onStatusChanged = { [weak self] in
          self?.notifyStateChanged()
        }
        plugin.onRawState = { [weak self, weak plugin] key, value in
          guard let self, let plugin, self.isLoaded(plugin) else { return }
          self.onPluginRawState?(plugin.identifier, key, value)
        }
        plugin.onLiveSourceChanged = { [weak self, weak plugin] source in
          guard let self, let plugin, self.isLoaded(plugin) else { return }
          self.invalidatePrewarmCache(pluginID: plugin.identifier, source: source)
          self.onLiveSourceChanged?(plugin.identifier, source)
        }
        plugin.onFilesChanged = { [weak self, weak plugin] in
          guard let plugin else { return }
          self?.reloadDefinition(plugin)
        }
        plugin.onSubscriptionsChanged = { [weak self] in
          self?.invalidateListenerCache()
        }
        plugin.onProcessTeardown = { [weak self] id in
          self?.hostRPC.pluginStopped(pluginID: id)
        }
        // Freeze per-plugin authorization with the session (enforced per
        // plugin_id even inside multiplexed workers).
        let capabilities = manifest.capabilities
        let fetchURLs = manifest.fetchAllowlist(settings: settings)
        let fetchLimits = manifest.effectiveFetchLimits
        let appleEventsTargets = manifest.appleEventsTargets
        let allowedAppItemKinds = manifest.appItemsKinds
        let allowedEmits = manifest.emits
        plugin.onHostRequest = { [weak self] method, params, pluginID, scope, reply in
          self?.hostRPC.handleHostRequest(
            method: method,
            params: params,
            pluginID: pluginID,
            capabilities: capabilities,
            fetchURLs: fetchURLs,
            fetchLimits: fetchLimits,
            appleEventsTargets: appleEventsTargets,
            allowedAppItemKinds: allowedAppItemKinds,
            allowedEmits: allowedEmits,
            scope: scope,
            reply: reply)
        }
        pluginsByID[manifest.id] = plugin
        sourceAdaptersByID[manifest.id] = makeSourceAdapter(for: plugin)
        replacements.append(
          Replacement(
            previous: existing,
            dropsCatalog: existing.map {
              $0.manifest != manifest || ($0 as? PluginProcess)?.root != entry.root
            } ?? false,
            plugin: plugin))
      } catch {
        let claimConflict = (error as? PluginError)?.isCommandConflict == true
        if !claimConflict,
          let existing = pluginsByID.values.compactMap({ $0 as? PluginProcess })
            .first(where: { $0.root == entry.root }),
          config.plugins.isPluginEnabled(existing.manifest, origin: existing.origin)
        {
          nextIDs.insert(existing.identifier)
          existing.reportDefinitionError("invalid definition: \(error)")
          continue
        }
        FlashLog.error(
          "[plugins] failed to load \(entry.root.path): \(error)",
          fields: [
            "root": entry.root.path,
            "origin": String(describing: entry.origin),
            "error": String(describing: error),
          ])
        loadFailureStatuses.append(
          PluginStatus(
            id: entry.root.lastPathComponent,
            name: entry.root.lastPathComponent,
            version: "-",
            description: String(describing: error),
            origin: entry.origin.label,
            root: entry.root.path,
            state: PluginRuntimeState.failed.rawValue,
            activation: "",
            pid: nil,
            startedAtUnixMs: nil,
            sourceCount: 0,
            commandCount: 0,
            restartCount: 0,
            lastError: String(describing: error),
            lastLog: nil,
            cpuTimeMs: nil,
            memoryBytes: nil,
            onlyBundleIDs: [],
            priority: 0,
            commands: [],
            statusSegments: [:]))
      }
    }

    var removed: [any ManagedPlugin] = []
    for id in Array(pluginsByID.keys) where !nextIDs.contains(id) {
      if let plugin = pluginsByID.removeValue(forKey: id) { removed.append(plugin) }
      sourceAdaptersByID.removeValue(forKey: id)
    }

    publishHotSnapshot()
    demandGraph.setObservedStatusSegments(shownStatusSegments ?? statusRead)
    reconcileDemandOnQueue()

    let pluginsToStop = replacements.compactMap(\.previous) + removed
    if !pluginsToStop.isEmpty {
      Self.stopInParallel(plugins: pluginsToStop, reason: "config_reload")
    }
    for replacement in replacements {
      if let previous = replacement.previous {
        hostRPC.pluginStopped(pluginID: previous.identifier)
        if replacement.dropsCatalog {
          catalogStore.drop(pluginID: previous.identifier)
        }
      }
      replacement.plugin.start()
    }
    for plugin in removed {
      hostRPC.pluginStopped(pluginID: plugin.identifier)
      catalogStore.drop(pluginID: plugin.identifier)
    }
    notifyStateChanged()
  }

  /// A definition reconciled this pass: the instance it replaces, if any,
  /// whether that one's catalog goes with it, and the one to start.
  private struct Replacement {
    let previous: (any ManagedPlugin)?
    let dropsCatalog: Bool
    let plugin: any ManagedPlugin
  }

  /// Blue-green reload every loaded plugin (or re-reconcile changed manifests).
  /// Triggered by `:plugins reload` without `--id`.
  @discardableResult
  func reloadAll() -> [String] {
    let ids = readHotSnapshot().plugins.map(\.identifier)
    requestRestarts(Set(ids))
    return ids
  }

  /// Blue-green reload a single loaded plugin without touching any other
  /// plugin. Triggered by `flash plugins reload --id=<id>`.
  @discardableResult
  func reloadPlugin(
    id rawID: String,
    completion: ((PluginReloadCoordinator.ReloadOutcome) -> Void)? = nil
  ) -> Bool {
    let id = rawID.trimmed.lowercased()
    guard !id.isEmpty else {
      completion?(.skipped(reason: "empty plugin id"))
      return false
    }
    let snapshot = readHotSnapshot()
    guard let plugin = snapshot.plugins.first(where: { $0.identifier == id }) else {
      completion?(.skipped(reason: "plugin '\(id)' is not loaded"))
      return false
    }
    if let process = plugin as? PluginProcess {
      process.blueGreenReload(reason: "cli_reload", completion: completion)
    } else {
      plugin.reload(reason: "cli_reload")
      completion?(.restarted)
    }
    return true
  }

  /// Explicitly activate a loaded plugin (even if dormant, idle, or failed),
  /// holding an explicit `"manual:load"` demand until `unloadPlugin(id:)`.
  @discardableResult
  func loadPlugin(id rawID: String) -> Bool {
    let id = rawID.trimmed.lowercased()
    guard !id.isEmpty else { return false }
    let snapshot = readHotSnapshot()
    guard snapshot.plugins.contains(where: { $0.identifier == id }) else { return false }
    queue.async { [weak self] in
      guard let self, let process = self.pluginsByID[id] as? PluginProcess else { return }
      self.demandGraph.beginDemand(pluginID: id, tag: "manual:load")
      process.forceLoad()
      self.reconcileDemandOnQueue()
    }
    return true
  }

  /// Explicitly unload a running plugin back to `.idle` without modifying
  /// `flash.toml`, freeing its process and host handles until next demand or
  /// `loadPlugin(id:)`.
  @discardableResult
  func unloadPlugin(id rawID: String) -> Bool {
    let id = rawID.trimmed.lowercased()
    guard !id.isEmpty else { return false }
    let snapshot = readHotSnapshot()
    guard snapshot.plugins.contains(where: { $0.identifier == id }) else { return false }
    let nowNs = DispatchTime.now().uptimeNanoseconds
    queue.async { [weak self] in
      guard let self, let process = self.pluginsByID[id] as? PluginProcess else { return }
      self.demandGraph.endDemand(pluginID: id, tag: "manual:load", nowNs: nowNs)
      self.demandGraph.markEvicted(pluginID: id)
      process.forceUnload()
      self.hostRPC.pluginStopped(pluginID: id)
      self.reconcileDemandOnQueue()
    }
    return true
  }

  // MARK: - Host-mediated services, scoped plugin events, zero-hop status read & doctor checks

  /// Host-originated `service.call` entry point (`origin = "host"`, allowed to
  /// invoke both `.public` and `.internal` plugin services).
  @discardableResult
  func invokeServiceFromHost(
    service: String,
    method: String,
    payload: Data,
    confirmed: Bool = false,
    taint: [String] = [],
    timeoutMs: UInt32? = nil,
    completion: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) -> () -> Void {
    let nowNs = DispatchTime.now().uptimeNanoseconds
    let result = ServiceRegistry.evaluateCall(
      callerID: ServiceRegistry.hostOrigin,
      service: service,
      requestedTimeoutMs: timeoutMs,
      parentContext: nil,
      callerTaint: taint,
      confirmedByUser: confirmed,
      providers: serviceRegistry.currentProviders(),
      nowNs: nowNs)
    switch result {
    case .failure(let error):
      completion(.error(error.message))
      return {}
    case .success(let plan):
      return dispatchPlannedServiceCall(
        plan: plan, service: service, method: method, payload: payload, completion: completion)
    }
  }

  private func handlePluginServiceCall(
    callerID: String,
    callerCapabilities: Set<PluginCapability>,
    params: ProtocolV1.HostServiceCallParams,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    let nowNs = DispatchTime.now().uptimeNanoseconds
    let parentContext = scope.activeServiceContext()
    let callerTaint = ServiceRegistry.implicitTaint(for: callerCapabilities)
    let providers = serviceRegistry.currentProviders()
    let resolved = ServiceRegistry.resolveProvider(service: params.service, in: providers)
    let needsConfirmation: Bool = {
      guard let decl = resolved?.declaration else { return false }
      if decl.effect == .destructive { return true }
      if decl.effect == .external {
        let merged = Set(parentContext?.taint ?? []).union(callerTaint)
        return !merged.isDisjoint(with: ServiceRegistry.untrustedTaints)
      }
      return false
    }()
    let confirmedByUser =
      (parentContext?.confirmedToken != nil) || (needsConfirmation && scope.claimConfirmedPerform())

    let evaluation = ServiceRegistry.evaluateCall(
      callerID: callerID,
      service: params.service,
      requestedTimeoutMs: params.timeoutMs,
      parentContext: parentContext,
      callerTaint: callerTaint,
      confirmedByUser: confirmedByUser,
      providers: providers,
      nowNs: nowNs)
    switch evaluation {
    case .failure(let error):
      FlashLog.warn(
        "[plugin] service.call denied",
        fields: ["caller": callerID, "service": params.service, "reason": error.message])
      reply(.error(error.message))
    case .success(let plan):
      let cancel = dispatchPlannedServiceCall(
        plan: plan, service: params.service, method: params.method, payload: params.payload
      ) { outcome in
        guard scope.isCurrent() else { return }
        reply(outcome)
      }
      scope.registerCancel(cancel)
    }
  }

  private func dispatchPlannedServiceCall(
    plan: ServiceRegistry.DispatchPlan,
    service: String,
    method: String,
    payload: Data,
    completion: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) -> () -> Void {
    let snapshot = readHotSnapshot()
    guard
      let target = snapshot.plugins.first(where: { $0.identifier == plan.targetPluginID })
        as? PluginProcess
    else {
      completion(.error("service provider '\(plan.targetPluginID)' is not loaded"))
      return {}
    }
    let demandTag = "service:\(plan.declaration.interface)"
    let targetID = plan.targetPluginID
    queue.async { [weak self] in
      guard let self else { return }
      self.demandGraph.beginDemand(pluginID: targetID, tag: demandTag)
      self.reconcileDemandOnQueue()
    }
    let callParams = ProtocolV1.ServiceCallParams(
      service: plan.declaration.interface,
      method: method,
      payload: payload,
      context: plan.nextContext)
    return target.invokeService(callParams, timeoutMs: plan.effectiveTimeoutMs) {
      [weak self] outcome in
      if let self {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        self.queue.async { [weak self] in
          guard let self else { return }
          self.demandGraph.endDemand(pluginID: targetID, tag: demandTag, nowNs: nowNs)
          self.reconcileDemandOnQueue()
        }
      }
      completion(outcome)
    }
  }

  private func handlePluginEmit(
    callerID: String,
    allowedEmits: [String],
    params: ProtocolV1.HostEmitParams,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    let eventName = params.event.trimmed
    let expectedPrefix = "\(callerID):"
    guard eventName.hasPrefix(expectedPrefix), eventName.count > expectedPrefix.count else {
      reply(.error("host.emit event '\(eventName)' must start with '\(expectedPrefix)'"))
      return
    }
    let declared = allowedEmits.contains { pattern in
      pattern == eventName || PluginPattern(pattern).matches(eventName)
    }
    guard declared else {
      reply(.error("host.emit event '\(eventName)' is not declared in manifest emits"))
      return
    }
    let encodedBytes = params.payload.encodeBinary().count
    guard encodedBytes <= Self.maxPluginEmitPayloadBytes else {
      reply(.error("host.emit payload exceeds \(Self.maxPluginEmitPayloadBytes) bytes"))
      return
    }
    let nowNs = DispatchTime.now().uptimeNanoseconds
    emitRateLock.lock()
    var window = emitRateWindows[callerID] ?? (startNs: nowNs, count: 0)
    if nowNs &- window.startNs >= Self.emitRateWindowNs {
      window = (startNs: nowNs, count: 0)
    }
    let allowed = window.count < Self.maxPluginEmitsPerWindow
    if allowed {
      window.count += 1
      emitRateWindows[callerID] = window
    }
    emitRateLock.unlock()
    guard allowed else {
      reply(.error("host.emit rate limit exceeded for '\(callerID)'"))
      return
    }

    var event = PluginEvent(
      name: eventName, payload: [:], bundleID: nil, pid: nil, wireValue: params.payload)
    if case .object(let map) = params.payload {
      if case .string(let bid)? = map["bundle_id"] { event.bundleID = bid }
      if case .int(let rawPID)? = map["pid"], let pid = pid_t(exactly: rawPID), pid > 0 {
        event.pid = pid
      }
    }
    emit(event)
    onPluginEmittedEvent?(event)
    reply(.ok(ProtocolV1.OkReply(ok: true).encodeBinary()))
  }

  /// Zero-hop read of the live in-memory status cache for `host.status_read`.
  /// Never wakes dormant plugins and never crosses onto a plugin's queue.
  func readCachedStatusValue(for rawKey: String) -> ProtocolV1.StatusValue? {
    let key = rawKey.trimmed
    guard !key.isEmpty else { return nil }
    let infos = statusBarInfos()
    if key.hasPrefix("flash.plugins.") {
      let metric = String(key.dropFirst("flash.plugins.".count))
      switch metric {
      case "loaded_count":
        return .text(value: String(infos.filter { !$0.hasError }.count))
      case "running_count":
        return .text(
          value: String(infos.filter { $0.state == PluginRuntimeState.running.rawValue }.count))
      case "error_count":
        return .text(value: String(infos.filter(\.hasError).count))
      default:
        return nil
      }
    }
    let normalized = key.hasPrefix("flash.") ? String(key.dropFirst("flash.".count)) : key
    guard let dot = normalized.firstIndex(of: ".") else { return nil }
    let pluginID = String(normalized[..<dot])
    let segmentName = String(normalized[normalized.index(after: dot)...])
    guard !pluginID.isEmpty, !segmentName.isEmpty,
      let info = infos.first(where: { $0.id == pluginID }),
      let segment = info.statusSegments[segmentName]
    else { return nil }
    switch segment {
    case .text(let s):
      return .text(value: s)
    case .carousel(let prefix, let lines, let cycleSeconds):
      return .carousel(
        prefix: prefix.isEmpty ? nil : prefix,
        lines: lines,
        cycleSeconds: UInt32(max(1, Int(cycleSeconds.rounded()))))
    }
  }

  /// Runs `doctor.check` RPCs concurrently against every currently running
  /// out-of-process plugin without waking dormant or idle plugins.
  func runDoctorChecks(
    timeoutMs: Int = PluginProtocol.doctorDeadlineMs,
    completion: @escaping ([String: ProtocolV1.DoctorCheckReply]) -> Void
  ) {
    let processes = readHotSnapshot().plugins.compactMap { $0 as? PluginProcess }
    guard !processes.isEmpty else {
      completion([:])
      return
    }
    let group = DispatchGroup()
    let resultsLock = NSLock()
    nonisolated(unsafe) var replies: [String: ProtocolV1.DoctorCheckReply] = [:]
    for process in processes {
      group.enter()
      let id = process.identifier
      process.doctorCheck(timeoutMs: timeoutMs) { reply in
        if let reply {
          resultsLock.lock()
          replies[id] = reply
          resultsLock.unlock()
        }
        group.leave()
      }
    }
    group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
      resultsLock.lock()
      let final = replies
      resultsLock.unlock()
      completion(final)
    }
  }

  private func notifyStateChanged() {
    DispatchQueue.main.async { [weak self] in
      self?.onStateChanged?()
    }
  }
}

/// Pure declarative manifest-only plugin (`manifest.isDataPack == true`, e.g.
/// `defaults`): exposes mappings, bindings, app declarations, help topics, and
/// query aliases with zero process, queue, socket, or timer overhead.
/// `@unchecked Sendable`: immutable metadata; callback slots are unused.
final class PluginDataPack: ManagedPlugin, @unchecked Sendable {
  let root: URL
  let manifest: PluginManifest
  let origin: PluginOrigin
  let settings: [String: PluginConfigValue] = [:]
  var onStatusChanged: (() -> Void)?
  var onLiveSourceChanged: ((String) -> Void)?
  private weak var catalogStore: PluginCatalogStore?

  var identifier: String { manifest.id }

  init(
    root: URL, manifest: PluginManifest, origin: PluginOrigin,
    catalogStore: PluginCatalogStore? = nil
  ) {
    self.root = root
    self.manifest = manifest
    self.origin = origin
    self.catalogStore = catalogStore
  }

  func listens(to name: String) -> Bool { false }
  func start() { publishStaticCatalogs() }
  func stopAndWait(reason: String) {}
  func reload(reason: String) { publishStaticCatalogs() }
  func setStatusObserved(_ observed: Bool) {}
  func setObservedStatusSegments(_ observed: Set<String>) {}
  func sendEvent(_ event: PluginEvent) {}

  private func publishStaticCatalogs() {
    guard let catalogStore, !manifest.sources.isEmpty else { return }
    let pluginID = manifest.id
    let root = self.root
    let sources = manifest.sources
    DispatchQueue.global(qos: .userInitiated).async {
      var rows: [Candidate] = []
      for source in sources {
        rows.append(
          contentsOf: StaticCatalogLoader.loadRows(
            pluginID: pluginID, root: root, source: source))
      }
      _ = catalogStore.publishNative(pluginID: pluginID, rows: rows)
      FlashLog.debug(
        "[plugins] static catalog published",
        fields: ["id": pluginID, "rows": "\(rows.count)"])
    }
  }

  func statusSnapshot() -> PluginStatus {
    PluginStatus(
      id: manifest.id,
      name: manifest.name,
      version: manifest.version,
      description: manifest.description,
      origin: origin.label,
      root: root.path,
      state: PluginActivation.manifestOnly.rawValue,
      activation: PluginActivation.manifestOnly.rawValue,
      pid: nil,
      startedAtUnixMs: nil,
      sourceCount: manifest.sources.count,
      commandCount: 0,
      restartCount: 0,
      lastError: nil,
      lastLog: nil,
      cpuTimeMs: nil,
      memoryBytes: nil,
      onlyBundleIDs: manifest.onlyBundleIDs,
      priority: manifest.priority,
      commands: [],
      statusSegments: [:])
  }

  func statusBarInfo() -> PluginStatusBarInfo {
    PluginStatusBarInfo(
      id: manifest.id,
      state: PluginActivation.manifestOnly.rawValue,
      hasError: false,
      statusSegments: [:])
  }

  func perform(
    _ request: ProtocolV1.PerformParams,
    timeoutMs: Int?,
    completion: @escaping (PluginPerformOutcome) -> Void
  ) {
    MainQueueCompletion(completion).deliver { .unhandled }
  }

  func perform(
    kind: String,
    params: [String: Any],
    confirmed: Bool,
    timeoutMs: Int?,
    completion: @escaping (PluginPerformOutcome) -> Void
  ) {
    MainQueueCompletion(completion).deliver { .unhandled }
  }

  func search(
    source: String,
    query: String,
    scoped: Bool,
    completion: @escaping ([Candidate]) -> Void
  ) {
    MainQueueCompletion(completion).deliver { [] }
  }

  func evaluate(
    _ request: QueryEvaluationRequest,
    completion: @escaping ([Candidate]) -> Void
  ) {
    MainQueueCompletion(completion).deliver { [] }
  }

  func discoverTargets(context: AppContext, timeout: TimeInterval, resolveAtCommit: Bool)
    -> [JumpTarget]
  {
    []
  }

  func discoverTargets(
    context: AppContext,
    timeout: TimeInterval,
    resolveAtCommit: Bool,
    completion: @escaping ([JumpTarget]) -> Void
  ) {
    MainQueueCompletion(completion).deliver { [] }
  }

  func textGrid(context: AppContext, completion: @escaping (PluginTextGrid?) -> Void) {
    MainQueueCompletion(completion).deliver { nil }
  }
}

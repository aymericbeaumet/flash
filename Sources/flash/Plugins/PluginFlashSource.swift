import AppKit
import Darwin
import FlashCore
import Foundation

/// Thin `FlashSource` adapter over one plugin: candidates are a synchronous
/// read of the host-owned catalog store (first paint never waits on a
/// plugin), or, for a plugin whose sources are live, a `search` per source
/// while a query is scoped to it; evaluate/hints/text_grid/perform pass
/// straight through to the process. No pre-flight, no availability
/// bookkeeping — a stopped plugin's requests settle empty inside
/// `PluginProcess`.
final class PluginFlashSource: FlashSource, FlashQueryEvaluator, DeferredHintProvider {
  private let plugin: any ManagedPlugin
  private let store: PluginCatalogStore
  private let selector: PluginSelectorStack
  private let hasGrantedAppItemsAccess: ([HostAppItemKind], @escaping (Bool) -> Void) -> Void
  /// App-item capabilities this plugin declares: bare flashlight pulls the
  /// plugin only once macOS has already granted every one of them, never
  /// showing a permission prompt on an unscoped query.
  private let requiredAppItemKinds: [HostAppItemKind]
  /// The core commands the manifest declares, read once: the registry's
  /// chain asks for them on every repeated NORMAL mapping.
  let commands: Set<CommandName>

  /// One-shot speculative prewarm handoff + in-flight waiter coalescing for
  /// `per_scope` live sources (main-thread confined). Works identically for
  /// native Swift plugins and out-of-process Rust plugins so typing 1 char
  /// away from a bang/scope (`!pkil`, `@men`, etc.) delivers 0 ms hits on Space
  /// without ever serving stale rows to a subsequent explicit query.
  private struct PrewarmEntry {
    let rows: [Candidate]
    let cachedAtMs: UInt64
    let scoped: Bool
    let focusedPID: pid_t?
  }
  private struct InFlightPrewarm {
    let scoped: Bool
    let focusedPID: pid_t?
    var consumed: Bool
    var waiters: [([Candidate]) -> Void]
  }
  private static let prewarmTTLMs: UInt64 = 3_000
  private var prewarmCache: [String: PrewarmEntry] = [:]
  private var inFlightPrewarms: [String: InFlightPrewarm] = [:]

  /// Optional host hook displaying an alert (and clearing any optimistic
  /// `followedRow`) when an async `perform(.rowAction)` fails or returns an alert.
  var onRowActionAlert: ((StatusAlert) -> Void)?

  init(
    plugin: any ManagedPlugin,
    store: PluginCatalogStore,
    hasGrantedAppItemsAccess: @escaping ([HostAppItemKind], @escaping (Bool) -> Void) -> Void = {
      kinds, done in
      nonisolated(unsafe) let done = done
      DispatchQueue.main.async { done(kinds.isEmpty) }
    },
    onRowActionAlert: ((StatusAlert) -> Void)? = nil
  ) {
    self.plugin = plugin
    self.store = store
    self.hasGrantedAppItemsAccess = hasGrantedAppItemsAccess
    self.requiredAppItemKinds = plugin.requiredAppItemKinds
    self.selector = PluginSelectorStack([plugin.manifest.selector])
    self.commands = plugin.manifest.sourceCommands
    self.onRowActionAlert = onRowActionAlert
  }

  var identifier: String { "plugin:\(plugin.identifier)" }
  /// The plugin answers every `!<bang>` (manifest `bangs` token `*`): its
  /// catalog is where the bang list's rows come from.
  var answersEveryBang: Bool { plugin.manifest.bangs.contains { $0.token == "*" } }
  var displayName: String { plugin.manifest.name }
  var priority: Int { plugin.manifest.priority }
  func priority(in context: AppContext) -> Int {
    priority + (selector.specificity(in: selectorContext(for: context)) ?? 0)
  }
  var capabilities: FlashSourceCapabilities {
    // Each capability group is gated on the matching manifest opt-in so a
    // plugin only advertises what it declares. `.jumpTargets` follows `hints`
    // because hint selection is exclusive (highest-priority provider wins, no
    // fallback) — an empty-returning plugin must not displace the core AX walk.
    var caps: FlashSourceCapabilities = []
    if plugin.manifest.providesHints { caps.insert(.jumpTargets) }
    if plugin.manifest.providesCandidates {
      caps.formUnion([.candidates, .appActivation])
    }
    if !plugin.manifest.navigationSchemes.isEmpty {
      caps.insert(.navigationRoutes)
    }
    return caps
  }
  /// Registry-level gate (is any matching app running?); the per-context
  /// selector match happens in `supports(_:)`. A terminal-scoped plugin is
  /// instantiated only while a known terminal emulator runs, and is never
  /// consulted for hints in any other app — which is what keeps the warm
  /// prepared-model path zero-hop outside terminals. A warm catalog the user
  /// reaches by name rather than through the default pool (browser history
  /// and bookmarks: `@history`, `!fh`) is a host-store read whatever
  /// runs, so a plugin declaring one stays active while none of its apps
  /// does; `supports(_:)` still scopes its hints and commands to them.
  var activationPolicy: FlashSourceActivationPolicy {
    if plugin.manifest.selector.onlyTerminals { return .terminalBundles }
    let manifestBundles = Set(plugin.manifest.onlyBundleIDs)
    if manifestBundles.isEmpty || servesNamedCatalog { return .always }
    return .bundleIDs(manifestBundles)
  }
  /// A declared candidate source outside the default location pool.
  private var servesNamedCatalog: Bool {
    plugin.manifest.candidateSourceDescriptors.contains { $0.kind != .locations }
  }
  /// Hints are always a live wire request now — never cache a prepared
  /// model of plugin targets.
  var readinessPolicy: FlashSourceReadinessPolicy {
    plugin.manifest.providesHints ? .volatile : .continuous
  }
  var resultsAreVolatile: Bool { plugin.manifest.providesHints }
  var fallsBackOnEmptyDiscovery: Bool {
    plugin.manifest.hints?.fallbackOnEmpty ?? false
  }
  var candidateSourceDescriptors: [CandidateSourceDescriptor] {
    plugin.manifest.candidateSourceDescriptors
  }
  var navigationSchemes: Set<String> { Set(plugin.manifest.navigationSchemes) }
  var queryEvaluatorIdentifier: String { identifier }
  var queryEvaluationPriority: Int { plugin.manifest.priority }
  var queryEvaluationSurfaces: Set<QueryEvaluationSurface> {
    plugin.manifest.providesQueryEvaluation ? [.flashlight] : []
  }
  var queryEvaluationPrefixes: Set<String> {
    Set(plugin.manifest.query?.prefixes ?? [])
  }

  func supports(_ context: AppContext) -> Bool {
    guard selector.matches(selectorContext(for: context)) else { return false }
    return plugin.manifest.providesHints
      || plugin.manifest.providesCandidates
      || plugin.manifest.providesQueryEvaluation
      || !commands.isEmpty
      || !plugin.manifest.navigationSchemes.isEmpty
  }

  func discover(in context: AppContext) throws -> [JumpTarget] {
    plugin.discoverTargets(
      context: context,
      timeout: Double(FlashTunables.hintProviderTimeoutMs) / 1_000)
  }

  /// `DeferredHintProvider`: the same pull without a queue waiting on it.
  func discover(in context: AppContext, completion: @escaping ([JumpTarget]) -> Void) {
    plugin.discoverTargets(
      context: context,
      timeout: Double(FlashTunables.hintProviderTimeoutMs) / 1_000,
      completion: completion)
  }

  /// The plugin's text grid of `context` for a letter search; see
  /// `PluginProcess.textGrid`. Asked only of a hint provider for `context`.
  func textGrid(in context: AppContext, completion: @escaping (PluginTextGrid?) -> Void) {
    plugin.textGrid(context: context, completion: completion)
  }

  /// Warm candidates are a synchronous host-memory read of the push-based
  /// catalog store — the plugin published them earlier (or hasn't, and the
  /// read is an authoritative empty). A live plugin keeps none.
  func candidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) -> [Candidate] {
    _ = environment
    _ = scope
    return store.rows(for: plugin.identifier)
  }

  func immediateCandidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) -> [Candidate]? {
    _ = environment
    _ = scope
    let hasPushedDefault = plugin.manifest.sources.contains { $0.live == nil && $0.defaultPool }
    let liveDefaultSources = plugin.manifest.sources.filter {
      $0.live == .perScope && $0.defaultPool
    }
    var rows: [Candidate] = []
    if hasPushedDefault {
      rows.append(contentsOf: store.rows(for: plugin.identifier))
    }
    var gotAnyLive = false
    for descriptor in liveDefaultSources {
      if let immediate = plugin.immediateCandidates(for: descriptor.name) {
        rows.append(contentsOf: immediate)
        gotAnyLive = true
      } else if Thread.isMainThread,
        let cached = freshPrewarmEntry(for: descriptor.name, scoped: false)
      {
        rows.append(contentsOf: cached.rows)
        gotAnyLive = true
      }
    }
    if !hasPushedDefault && !gotAnyLive {
      return nil
    }
    return rows
  }

  var immediateCandidatesAreAuthoritative: Bool {
    let liveDefaultSources = plugin.manifest.sources.filter {
      $0.live == .perScope && $0.defaultPool
    }
    if liveDefaultSources.isEmpty {
      return true
    }
    return plugin.immediateCandidatesAreAuthoritative
  }

  /// True when any declared source is live (`sources[].live != nil`).
  var servesLiveCandidates: Bool {
    plugin.manifest.sources.contains { $0.live != nil }
  }
  /// True when any declared live source depends on query text (`per_query`).
  var liveCandidatesDependOnText: Bool {
    plugin.manifest.sources.contains { $0.live == .perQuery }
  }

  /// Drop any cached speculative prewarm rows for `source` (or all sources
  /// when `nil`), e.g. on live change notification or session close.
  func invalidatePrewarmCache(source: String? = nil) {
    if let source {
      prewarmCache.removeValue(forKey: source)
    } else {
      prewarmCache.removeAll()
    }
  }

  private static func nowMonotonicMs() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000
  }

  private static func currentFocusedPID() -> pid_t? {
    NSWorkspace.shared.frontmostApplication?.processIdentifier
  }

  private func freshPrewarmEntry(
    for source: String,
    scoped: Bool,
    focusedPID: pid_t? = nil
  ) -> PrewarmEntry? {
    guard let entry = prewarmCache[source] else { return nil }
    let now = Self.nowMonotonicMs()
    guard now >= entry.cachedAtMs, now - entry.cachedAtMs <= Self.prewarmTTLMs else {
      prewarmCache.removeValue(forKey: source)
      return nil
    }
    let currentPID = focusedPID ?? Self.currentFocusedPID()
    guard entry.focusedPID == currentPID else {
      prewarmCache.removeValue(forKey: source)
      return nil
    }
    if scoped && !entry.scoped { return nil }
    return entry
  }

  /// Consume a fresh speculative prewarm entry once so a subsequent explicit
  /// query (after acting on a row or re-opening the scope) reads fresh data.
  private func takeFreshPrewarmEntry(
    for source: String,
    scoped: Bool,
    focusedPID: pid_t?
  ) -> PrewarmEntry? {
    guard let entry = freshPrewarmEntry(for: source, scoped: scoped, focusedPID: focusedPID)
    else { return nil }
    prewarmCache.removeValue(forKey: source)
    return entry
  }

  /// One `search` per declared source, merged in manifest order once every
  /// one answered; the flashlight keeps the rows its scope names. A source
  /// that times out or answers a malformed reply contributes none.
  func liveCandidates(
    matching text: String,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    completion: @escaping ([Candidate]) -> Void
  ) {
    liveCandidates(
      matching: text, sources: nil, in: environment, scope: scope, explicitlyScoped: true,
      completion: completion)
  }

  func liveCandidates(
    matching text: String,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    explicitlyScoped: Bool,
    completion: @escaping ([Candidate]) -> Void
  ) {
    liveCandidates(
      matching: text, sources: nil, in: environment, scope: scope,
      explicitlyScoped: explicitlyScoped, completion: completion)
  }

  func liveCandidates(
    matching text: String,
    sources sourceNames: [String]?,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    explicitlyScoped: Bool,
    completion: @escaping ([Candidate]) -> Void
  ) {
    _ = environment
    _ = scope
    let descriptors = targetLiveDescriptors(
      sourceNames: sourceNames, explicitlyScoped: explicitlyScoped)
    guard !descriptors.isEmpty else {
      nonisolated(unsafe) let completion = completion
      DispatchQueue.main.async { completion([]) }
      return
    }
    func pull() {
      var answered: [String: [Candidate]] = [:]
      let names = descriptors.map(\.name)
      let currentPID = Self.currentFocusedPID()
      func finishIfReady() {
        guard answered.count == names.count else { return }
        completion(names.flatMap { answered[$0] ?? [] })
      }
      for descriptor in descriptors {
        let name = descriptor.name
        let isPerScope = descriptor.live == .perScope
        let query = isPerScope ? "" : text
        if isPerScope, explicitlyScoped {
          if let cached = takeFreshPrewarmEntry(
            for: name, scoped: true, focusedPID: currentPID)
          {
            answered[name] = cached.rows
            continue
          }
          if var inFlight = inFlightPrewarms[name],
            inFlight.focusedPID == currentPID,
            inFlight.scoped
          {
            inFlight.consumed = true
            inFlight.waiters.append { rows in
              answered[name] = rows
              finishIfReady()
            }
            inFlightPrewarms[name] = inFlight
            continue
          }
        }
        plugin.search(source: name, query: query, scoped: explicitlyScoped) { rows in
          answered[name] = rows
          finishIfReady()
        }
      }
      finishIfReady()
    }
    guard !explicitlyScoped, !requiredAppItemKinds.isEmpty else {
      pull()
      return
    }
    hasGrantedAppItemsAccess(requiredAppItemKinds) { granted in
      guard granted else {
        completion([])
        return
      }
      pull()
    }
  }

  func prewarm(
    sources sourceNames: [String]?,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) {
    _ = (environment, scope)
    let descriptors = targetLiveDescriptors(sourceNames: sourceNames, explicitlyScoped: true)
      .filter { $0.live == .perScope }
    guard !descriptors.isEmpty else { return }
    let startPrewarm: () -> Void = { [weak self] in
      guard let self else { return }
      let focusedPID = Self.currentFocusedPID()
      for descriptor in descriptors {
        let name = descriptor.name
        if self.freshPrewarmEntry(for: name, scoped: true, focusedPID: focusedPID) != nil {
          continue
        }
        if let existing = self.inFlightPrewarms[name],
          existing.scoped, existing.focusedPID == focusedPID
        {
          continue
        }
        self.inFlightPrewarms[name] = InFlightPrewarm(
          scoped: true, focusedPID: focusedPID, consumed: false, waiters: [])
        self.plugin.search(source: name, query: "", scoped: true) { [weak self] rows in
          guard let self else { return }
          let entry = self.inFlightPrewarms.removeValue(forKey: name)
          if entry?.consumed != true {
            self.prewarmCache[name] = PrewarmEntry(
              rows: rows, cachedAtMs: Self.nowMonotonicMs(), scoped: true,
              focusedPID: focusedPID)
          }
          for waiter in entry?.waiters ?? [] {
            waiter(rows)
          }
        }
      }
    }
    // Speculative prewarm must NEVER trigger a macOS TCC permission prompt.
    if !requiredAppItemKinds.isEmpty {
      hasGrantedAppItemsAccess(requiredAppItemKinds) { granted in
        guard granted else { return }
        startPrewarm()
      }
    } else {
      startPrewarm()
    }
  }

  private func targetLiveDescriptors(
    sourceNames: [String]?, explicitlyScoped: Bool
  ) -> [CandidateSourceDescriptor] {
    if let sourceNames {
      let wanted = Set(sourceNames.map { $0.lowercased() })
      return plugin.manifest.sources.filter {
        $0.live != nil && wanted.contains($0.name.lowercased())
      }
    }
    if !explicitlyScoped {
      return plugin.manifest.sources.filter { $0.live == .perScope && $0.defaultPool }
    }
    return plugin.manifest.sources.filter { $0.live != nil }
  }

  func evaluateQuery(
    _ request: QueryEvaluationRequest,
    in environment: FlashSourceEnvironment,
    completion: @escaping ([Candidate]) -> Void
  ) {
    _ = environment
    guard queryEvaluationSurfaces.contains(request.surface) else {
      completion([])
      return
    }
    plugin.evaluate(request, completion: completion)
  }

  func resolveCandidate(
    _ candidate: Candidate,
    in environment: FlashSourceEnvironment,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    resolveCandidate(candidate, in: environment, confirmed: false, completion: completion)
  }

  /// `confirmed`: the user answered the row's `confirm` first.
  func resolveCandidate(
    _ candidate: Candidate,
    in environment: FlashSourceEnvironment,
    confirmed: Bool,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    resolveCandidate(
      candidate, request: CandidateResolutionRequest(confirmed: confirmed), in: environment,
      completion: completion)
  }

  func resolveCandidate(
    _ candidate: Candidate,
    request: CandidateResolutionRequest,
    in environment: FlashSourceEnvironment,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    _ = environment
    // The plugin owns the location-changing side effect. The host raises the
    // returned target pid after a successful resolve; pre-activating here
    // makes failed resolves look like successful app-only opens.
    plugin.perform(
      .resolve(
        item: PluginWireCodec.wireItem(from: candidate),
        confirmed: request.confirmed ? true : nil,
        variant: PluginWireCodec.wireSubmitVariant(request.variant),
        targetPID: request.targetPID)
    ) { [weak self] outcome in
      switch outcome {
      case .performed(let pid, let navigationURL, let message, _):
        self?.invalidatePrewarmCache(source: candidate.source)
        completion(.resolved(pid: pid, navigationURL: navigationURL, message: message))
      case .unhandled:
        completion(.unresolved)
      case .failed(let reason):
        // The plugin's own words reach whoever picked the row.
        completion(.failed(reason: reason))
      }
    }
  }

  func performRowAction(
    _ action: CandidateRowAction,
    on candidate: Candidate,
    in environment: FlashSourceEnvironment
  ) -> CandidateRowActionResult {
    _ = environment
    guard
      let descriptor = plugin.manifest.sources.first(where: { $0.name == candidate.source }),
      descriptor.rowActions.contains(action)
    else {
      return .unhandled
    }
    let followPayload = candidate.sourcePayload ?? candidate.metadata[CandidateMetadataKey.itemID]
    let followSource = candidate.metadata["toggle_pin_target_source"]
    let wireItem = PluginWireCodec.wireItem(from: candidate)
    let onAlert = onRowActionAlert
    plugin.perform(.rowAction(action: action.rawValue, item: wireItem)) { [weak self] outcome in
      switch outcome {
      case .performed(_, _, _, let alert):
        self?.invalidatePrewarmCache(source: candidate.source)
        if let alert {
          let statusAlert = alert.statusAlert
          DispatchQueue.main.async { onAlert?(statusAlert) }
        }
      case .unhandled:
        break
      case .failed(let reason):
        DispatchQueue.main.async { onAlert?(.message(reason, style: .error)) }
      }
    }
    return .handled(followPayload: followPayload, followSource: followSource)
  }

  /// A core command the manifest declares, asked in an app the selector
  /// matches: the same `perform {kind: "command"}` as the plugin's own
  /// commands, with the argument words a mapping wrote and, because it is a
  /// core command, the focused app as `context`.
  func perform(
    _ command: SourceCommand,
    in context: AppContext,
    environment: FlashSourceEnvironment,
    completion: @escaping (SourceCommandResult) -> Void
  ) {
    _ = environment
    guard commands.contains(command.name), selector.matches(selectorContext(for: context)) else {
      DispatchQueue.main.async { completion(.unhandled) }
      return
    }
    let request = ProtocolV1.PerformParams.command(
      command: command.name.topic,
      subcommand: command.name.action,
      args: command.arguments,
      context: PluginWireCodec.performContext(from: context),
      count: nil,
      confirmed: command.confirmed ? true : nil,
      variant: nil,
      targetPID: nil)
    plugin.perform(request) { outcome in
      completion(Self.sourceCommandResult(from: outcome))
    }
  }

  func restoreNavigation(
    to url: URL,
    environment: FlashSourceEnvironment,
    completion: @escaping (SourceCommandResult) -> Void
  ) {
    _ = environment
    plugin.perform(.navigate(url: url.absoluteString)) { outcome in
      completion(Self.sourceCommandResult(from: outcome))
    }
  }

  /// Trichotomy → source-command tri-state. `.failed` (including timeout and
  /// crash coercions) must never fall through to a keystroke fallback.
  private static func sourceCommandResult(from outcome: PluginPerformOutcome) -> SourceCommandResult
  {
    switch outcome {
    case .performed(let pid, let navigationURL, _, _):
      return .performed(pid: pid, navigationURL: navigationURL)
    case .unhandled:
      return .unhandled
    case .failed(let reason):
      return .failed(reason: reason)
    }
  }

  private func selectorContext(for context: AppContext) -> PluginSelectorContext {
    PluginSelectorContext(bundleID: context.bundleIdentifier)
  }
}

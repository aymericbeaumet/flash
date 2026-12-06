import AppKit
import FlashCore

/// Owns command/finder work from session opening through query publication and close.
extension AppDelegate {
  static var candidateFinderFirstPaintBudgetMs: Int { 150 }
  static var candidateFinderSlowReplyWarningMs: Int { 100 }

  /// Open a flashlight session behind a short, session-local fan-in barrier.
  /// The command prompt paints immediately with no rows. Built-in applications
  /// and every eligible plugin's in-memory location catalog are then frozen into
  /// one deterministic snapshot and revealed exactly once. Nothing is retained
  /// in the host after the session closes.
  /// The session's frozen selector context, resolved now for a session that
  /// opened cold (typed `:` without a flashlight entry).
  private func sessionSelectorContext() -> PluginSelectorContext {
    if let context = finder.selectorContext { return context }
    let context = pluginSelectorContext()
    finder.selectorContext = context
    return context
  }

  func openCandidateFinderSession(scope: CandidateScope) {
    let startedNs = DispatchTime.now().uptimeNanoseconds
    finder.openProbe = LatencyProbe.arm(.flashlightOpen)
    finder.openPromptAt = nil
    finder.openAskedAt = nil
    // Advisory: the flashlight opened. Eager plugins may refresh their
    // catalogs; nothing is required and first paint never waits for them.
    if pluginManager.hasListener(for: .sessionOpened) {
      pluginManager.emit(PluginEvent(.sessionOpened))
    }
    let descriptors = registry.registeredCandidateSourceDescriptors()
    let resourceTypes = Self.resourceTypesMap(from: descriptors)
    finder.precedenceTable = buildCandidateFinderPrecedenceTable(sources: descriptors)
    finder.resourceTypesBySource = resourceTypes
    finder.resourceTypeLabels = ResourceTypeLabels(types: resourceTypes)
    let typeProviders = registry.registeredResourceTypeProviders()
    finder.registeredTypes = typeProviders.map(\.type)
    finder.sourceCompletionCandidates = CandidateFinder.prepare(
      CandidateFinder.sourceCompletionCandidates(registered: typeProviders))
    finder.defaultIconsBySource = registry.defaultIconsBySource()
    finder.navigationSchemes = registry.registeredNavigationSchemes()
    finder.exclusiveQueryPrefixes = registry.registeredQueryEvaluationPrefixes()
    let selectorCtx = pluginSelectorContext()
    finder.selectorContext = selectorCtx
    finder.boundBangs = Self.allBoundBangs(pluginManager: pluginManager, in: selectorCtx)
    finder.speculativePreloadedScopes.removeAll()
    finder.scope = scope
    finder.sessionGeneration &+= 1
    finder.liveQuery.cancel()
    cancelWaitingLiveSourceChange()
    invalidateCandidateQueryEvaluation()
    let generation = finder.sessionGeneration
    finder.fetchedScopedSourceIDs.removeAll()
    finder.deferredScopedSnapshots.removeAll()
    finder.bangCompletion = nil
    finder.bangIndexBuilding = nil
    finder.snapshotOrdering = CandidateSnapshotOrdering()
    finder.resetInitialSnapshot()
    finder.submissionDeferral.cancel()
    finder.candidates = []
    finder.matches = []
    finder.selectedIndex = 0
    prewarmResidentBangIndex()

    // Built-in warm sources, warm plugin catalogs, and bare `per_scope` live
    // sources all join the single one-publish barrier so the entire default
    // pool freezes once on open and typing stays synchronous with no async
    // refreshes. Sources whose synchronous `immediateCandidates` are already
    // authoritative settle directly inside the barrier without a duplicate
    // async re-pull.
    var warmByID: [String: FlashSource] = [:]
    for source in registry.initialCandidateSnapshotSources() {
      warmByID[source.identifier] = source
    }
    var liveByID: [String: FlashSource] = [:]
    for source in registry.defaultPoolLiveCandidateSources()
    where warmByID[source.identifier] == nil {
      liveByID[source.identifier] = source
    }
    let warmSources = warmByID.values.sorted { $0.identifier < $1.identifier }
    let bareLiveSources = liveByID.values.sorted { $0.identifier < $1.identifier }
    let expectedIDs = (warmSources.map(\.identifier) + bareLiveSources.map(\.identifier)).sorted()
    let env = registry.snapshotEnvironment
    var barrier = CandidateSnapshotBarrier(
      generation: generation,
      startedNs: startedNs,
      expectedSourceIDs: expectedIDs)
    var provisional: [Candidate] = []
    var pendingWarmSources: [FlashSource] = []
    var pendingBareLiveSources: [FlashSource] = []

    let precedence = finder.precedenceTable
    for source in warmSources {
      if let immediate = source.immediateCandidates(in: env, scope: scope) {
        let prepared =
          immediate.contains(where: { $0.sortKey.isEmpty })
          ? CandidateFinder.prepare(immediate) : immediate
        let visible = prepared.filter {
          CandidateFinder.isDefaultFlashlightCandidate($0, precedence: precedence)
        }
        if !visible.isEmpty {
          provisional.append(contentsOf: visible)
        }
        if source.immediateCandidatesAreAuthoritative {
          _ = barrier.record(sourceID: source.identifier, candidates: prepared, latencyMs: 0)
          continue
        }
      }
      pendingWarmSources.append(source)
    }
    for source in bareLiveSources {
      if let immediate = source.immediateCandidates(in: env, scope: scope) {
        let prepared =
          immediate.contains(where: { $0.sortKey.isEmpty })
          ? CandidateFinder.prepare(immediate) : immediate
        let visible = prepared.filter {
          CandidateFinder.isDefaultFlashlightCandidate($0, precedence: precedence)
        }
        if !visible.isEmpty {
          provisional.append(contentsOf: visible)
        }
        if source.immediateCandidatesAreAuthoritative {
          _ = barrier.record(sourceID: source.identifier, candidates: prepared, latencyMs: 0)
          continue
        }
      }
      pendingBareLiveSources.append(source)
    }

    finder.provisionalCandidates = provisional
    finder.beginInitialSnapshot(barrier)

    let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds &- startedNs) / 1_000_000)
    FlashLog.trace(
      "[flashlight] snapshot_begin generation=\(generation) scope=\(scope) "
        + "sources=\(expectedIDs.count) pending=\(pendingWarmSources.count + pendingBareLiveSources.count) "
        + "seed_ms=\(elapsedMs)")

    // Let `enterCommandLineMode` render/focus the native text field first.
    // Snapshots start on the next main turn, so even a future synchronous source
    // cannot publish rows before the prompt has appeared.
    DispatchQueue.main.async { [weak self] in
      self?.startInitialCandidateSnapshots(
        warmSources: pendingWarmSources,
        bareLiveSources: pendingBareLiveSources,
        scope: scope,
        generation: generation)
    }
  }

  private func startInitialCandidateSnapshots(
    warmSources: [FlashSource],
    bareLiveSources: [FlashSource],
    scope: CandidateScope,
    generation: UInt64
  ) {
    guard generation == finder.sessionGeneration,
      let barrier = finder.initialBarrier,
      barrier.generation == generation
    else { return }

    let elapsedMs = Int(
      (DispatchTime.now().uptimeNanoseconds &- barrier.startedNs) / 1_000_000)
    let remainingMs = max(0, Self.candidateFinderFirstPaintBudgetMs - elapsedMs)
    if remainingMs == 0 {
      finalizeInitialCandidateSnapshot(
        generation: generation, reason: .firstPaintBudget)
      return
    }

    let deadline = DispatchWorkItem { [weak self] in
      self?.finalizeInitialCandidateSnapshot(
        generation: generation, reason: .firstPaintBudget)
    }
    finder.armInitialDeadline(deadline)
    DispatchQueue.main.asyncAfter(
      deadline: .now() + .milliseconds(remainingMs),
      execute: deadline)

    finder.openAskedAt = LatencyProbe.now
    guard !warmSources.isEmpty || !bareLiveSources.isEmpty else {
      finalizeInitialCandidateSnapshot(
        generation: generation, reason: .allSourcesSettled)
      return
    }

    let env = registry.snapshotEnvironment
    for source in warmSources {
      let snapshotStartedNs = DispatchTime.now().uptimeNanoseconds
      let sourceID = source.identifier
      source.snapshotCandidates(in: env, scope: scope) { [weak self] candidates in
        if Thread.isMainThread {
          self?.recordInitialCandidateReply(
            candidates,
            sourceID: sourceID,
            generation: generation,
            snapshotStartedNs: snapshotStartedNs)
        } else {
          DispatchQueue.main.async { [weak self] in
            self?.recordInitialCandidateReply(
              candidates,
              sourceID: sourceID,
              generation: generation,
              snapshotStartedNs: snapshotStartedNs)
          }
        }
      }
    }
    for source in bareLiveSources {
      let snapshotStartedNs = DispatchTime.now().uptimeNanoseconds
      let sourceID = source.identifier
      source.liveCandidates(
        matching: "", in: env, scope: scope, explicitlyScoped: false
      ) { [weak self] candidates in
        if Thread.isMainThread {
          self?.recordInitialCandidateReply(
            candidates,
            sourceID: sourceID,
            generation: generation,
            snapshotStartedNs: snapshotStartedNs)
        } else {
          DispatchQueue.main.async { [weak self] in
            self?.recordInitialCandidateReply(
              candidates,
              sourceID: sourceID,
              generation: generation,
              snapshotStartedNs: snapshotStartedNs)
          }
        }
      }
    }
  }

  private func recordInitialCandidateReply(
    _ candidates: [Candidate],
    sourceID: String,
    generation: UInt64,
    snapshotStartedNs: UInt64
  ) {
    let nowNs = DispatchTime.now().uptimeNanoseconds
    let latencyMs = Int((nowNs &- snapshotStartedNs) / 1_000_000)
    guard generation == finder.sessionGeneration else {
      FlashLog.trace(
        "[flashlight] snapshot_reply_ignored source=\(sourceID) "
          + "generation=\(generation) reason=stale_session ms=\(latencyMs)")
      return
    }
    guard var barrier = finder.initialBarrier,
      barrier.generation == generation
    else {
      if finder.initialSnapshotReady {
        FlashLog.warn(
          "[flashlight] snapshot_reply_late source=\(sourceID) "
            + "generation=\(generation) ms=\(latencyMs) count=\(candidates.count) ignored=true")
      }
      return
    }

    let result = barrier.record(
      sourceID: sourceID,
      candidates: candidates,
      latencyMs: latencyMs)
    finder.updateInitialBarrier(barrier)
    switch result {
    case .accepted:
      FlashLog.trace(
        "[flashlight] snapshot_reply source=\(sourceID) generation=\(generation) "
          + "ms=\(latencyMs) count=\(candidates.count) "
          + "settled=\(barrier.settledSourceCount)/\(barrier.expectedSourceCount)")
      if latencyMs >= Self.candidateFinderSlowReplyWarningMs {
        FlashLog.warn(
          "[flashlight] snapshot_reply_slow source=\(sourceID) "
            + "generation=\(generation) ms=\(latencyMs) "
            + "budget_ms=\(Self.candidateFinderFirstPaintBudgetMs)")
      }
      if barrier.isSettled {
        finalizeInitialCandidateSnapshot(
          generation: generation, reason: .allSourcesSettled)
      }
    case .duplicate:
      FlashLog.warn(
        "[flashlight] snapshot_reply_ignored source=\(sourceID) "
          + "generation=\(generation) reason=duplicate")
    case .unknownSource:
      FlashLog.warn(
        "[flashlight] snapshot_reply_ignored source=\(sourceID) "
          + "generation=\(generation) reason=unknown_source")
    case .finalized:
      FlashLog.warn(
        "[flashlight] snapshot_reply_late source=\(sourceID) "
          + "generation=\(generation) ms=\(latencyMs) count=\(candidates.count) ignored=true")
    }
  }

  private func finalizeInitialCandidateSnapshot(
    generation: UInt64,
    reason: CandidateSnapshotBarrier.FinalizationReason
  ) {
    guard generation == finder.sessionGeneration,
      var barrier = finder.initialBarrier,
      barrier.generation == generation,
      let snapshot = barrier.finalize(reason: reason)
    else { return }

    // Keep the finalized barrier installed while the raw snapshot is prepared
    // off-main. `refreshCommandLine` continues to show a live empty prompt and
    // late opt-in replies are buffered rather than overwriting this first
    // deterministic publication.
    finder.cancelInitialDeadline()
    finder.updateInitialBarrier(barrier)
    if !snapshot.missingSourceIDs.isEmpty {
      FlashLog.warn(
        "[flashlight] snapshot_budget_missed generation=\(generation) "
          + "budget_ms=\(Self.candidateFinderFirstPaintBudgetMs) "
          + "missing=\(snapshot.missingSourceIDs.joined(separator: ","))")
    }

    let startedNs = barrier.startedNs
    let expectedSourceCount = barrier.expectedSourceCount
    let settledSourceCount = snapshot.replies.count
    let latencies = snapshot.sourceLatencies.isEmpty ? "none" : snapshot.sourceLatencies
    let settledAt = LatencyProbe.now
    let needsPrepare = snapshot.replies.contains { reply in
      reply.candidates.contains { $0.sortKey.isEmpty }
    }
    if !needsPrepare {
      let frozen: [Candidate]
      if snapshot.replies.count == 1 {
        frozen = snapshot.replies[0].candidates
      } else {
        var combined: [Candidate] = []
        combined.reserveCapacity(snapshot.replies.reduce(0) { $0 + $1.candidates.count })
        for reply in snapshot.replies {
          combined.append(contentsOf: reply.candidates)
        }
        frozen = combined
      }
      let preparedAt = LatencyProbe.now
      commitInitialCandidateSnapshot(
        frozen: frozen,
        generation: generation,
        reason: reason,
        startedNs: startedNs,
        expectedSourceCount: expectedSourceCount,
        settledSourceCount: settledSourceCount,
        latencies: latencies,
        settledAt: settledAt,
        preparedAt: preparedAt)
      return
    }
    finder.preparationQueue.async { [weak self] in
      var frozen: [Candidate] = []
      frozen.reserveCapacity(snapshot.replies.reduce(0) { $0 + $1.candidates.count })
      for reply in snapshot.replies {
        frozen.append(contentsOf: CandidateFinder.prepare(reply.candidates))
      }
      let preparedAt = LatencyProbe.now
      DispatchQueue.main.async { [weak self] in
        self?.commitInitialCandidateSnapshot(
          frozen: frozen,
          generation: generation,
          reason: reason,
          startedNs: startedNs,
          expectedSourceCount: expectedSourceCount,
          settledSourceCount: settledSourceCount,
          latencies: latencies,
          settledAt: settledAt,
          preparedAt: preparedAt)
      }
    }
  }

  private func commitInitialCandidateSnapshot(
    frozen: [Candidate],
    generation: UInt64,
    reason: CandidateSnapshotBarrier.FinalizationReason,
    startedNs: UInt64,
    expectedSourceCount: Int,
    settledSourceCount: Int,
    latencies: String,
    settledAt: TimeInterval,
    preparedAt: TimeInterval
  ) {
    guard generation == finder.sessionGeneration,
      finder.initialBarrier?.generation == generation
    else { return }

    finder.candidates = frozen
    finder.selectedIndex = 0
    finder.publishInitialSnapshot()
    publishDeferredScopedSnapshots(generation: generation)

    let elapsedMs = Int(
      (DispatchTime.now().uptimeNanoseconds &- startedNs) / 1_000_000)
    FlashLog.debug(
      "[flashlight] snapshot_ready generation=\(generation) reason=\(reason.rawValue) "
        + "count=\(finder.candidates.count) "
        + "settled=\(settledSourceCount)/\(expectedSourceCount) "
        + "ms=\(elapsedMs) source_ms=\(latencies)")
    guard let probe = finder.openProbe else {
      return rerenderActiveCandidateFinderSurface()
    }
    // The open ends when its first candidates are committed for display.
    finder.openProbe = nil
    var fields = [
      ("reason", reason.rawValue), ("count", "\(finder.candidates.count)"),
      ("settled", "\(settledSourceCount)/\(expectedSourceCount)"),
    ]
    // Each stage is when it ended, counted like `ms` from the open.
    let stages: [(String, TimeInterval?)] = [
      ("prompt_ms", finder.openPromptAt), ("asked_ms", finder.openAskedAt),
      ("settled_ms", settledAt), ("prepared_ms", preparedAt),
      ("published_ms", LatencyProbe.now),
    ]
    for (name, endedAt) in stages {
      guard let endedAt else { continue }
      fields.append((name, LatencyProbe.format(probe.elapsedMs(at: endedAt))))
    }
    CATransaction.begin()
    CATransaction.setCompletionBlock {
      probe.finish(fields: fields, attributes: ["reason": reason.rawValue])
    }
    rerenderActiveCandidateFinderSurface()
    CATransaction.commit()
  }

  /// Lazily pull scoped-only warm candidate stores (such as `emojis` and
  /// bang-only catalogs like `searchproviders`) when the user opts into them.
  /// A confirmed `@type` fetches only providers that declare a source of that
  /// type; bang completion fetches only the plugins that answer every bang
  /// (`!*`), whose catalogs hold the bang rows. Providers are tracked
  /// individually so switching explicit sources later in the same session still
  /// works without repeating prior snapshots.
  func fetchScopedSourcesIfNeeded(
    matching scope: SourceScope? = nil, bangCatalogsOnly: Bool = false
  ) {
    let sources = registry.scopedOnlyCandidateSources(matching: scope).filter {
      !bangCatalogsOnly || $0.answersEveryBang
    }
    let pending = sources.filter { source in
      finder.fetchedScopedSourceIDs.insert(source.identifier).inserted
    }
    guard !pending.isEmpty else { return }
    fanOutCandidateSnapshots(
      pending,
      generation: finder.sessionGeneration)
  }

  /// Single-parse breakdown of one `:flashlight` query string, shared across
  /// `refreshCommandLine`, `updateCandidateMatches`, live-source queries, and
  /// speculative/scoped-source prefetch so each keystroke parses the input once.
  private struct ParsedCandidateInput {
    let rawQuery: String
    let sourceCompletion: (token: String, atRange: Range<String.Index>)?
    let bangCompletion: (token: String, bangRange: Range<String.Index>)?
    let parsedQuery: NormalModeDispatcher.CandidateFinderQuery
    let bangState:
      (token: String, remainder: String, confirmed: Bool, bangRange: Range<String.Index>)?
    let boundBang: (scope: SourceScope, remainder: String)?
    let parsedBang: (token: String, remainder: String)?

    var scope: SourceScope? { boundBang?.scope ?? parsedQuery.scope }
    var trimmed: String { parsedQuery.text }
  }

  private func parseCandidateInput(_ query: String) -> ParsedCandidateInput {
    let bangState = CandidateFinder.parseBangState(query)
    let sourceCompletion: (token: String, atRange: Range<String.Index>)?
    if bangState == nil {
      sourceCompletion = CandidateFinder.parseAtSourceCompletion(query)
    } else {
      sourceCompletion = nil
    }
    let bangCompletion: (token: String, bangRange: Range<String.Index>)?
    if sourceCompletion == nil, let state = bangState, !state.confirmed {
      bangCompletion = (state.token, state.bangRange)
    } else if sourceCompletion == nil,
      let bareRange = CandidateFinder.bangCompletionState(query: query)
    {
      bangCompletion = bareRange
    } else {
      bangCompletion = nil
    }
    let parsedQuery =
      sourceCompletion == nil
      ? NormalModeDispatcher.candidateFinderQuery(query)
      : NormalModeDispatcher.CandidateFinderQuery(scope: nil, text: query)
    let boundBang: (scope: SourceScope, remainder: String)?
    if sourceCompletion == nil,
      let bang = bangState,
      bang.confirmed,
      let bound = bangCandidateScope(token: bang.token)
    {
      boundBang = (bound, bang.remainder)
    } else {
      boundBang = nil
    }
    let parsedBang: (token: String, remainder: String)?
    if boundBang == nil, let bang = bangState, bang.confirmed {
      parsedBang = (bang.token, bang.remainder)
    } else {
      parsedBang = nil
    }
    return ParsedCandidateInput(
      rawQuery: query,
      sourceCompletion: sourceCompletion,
      bangCompletion: bangCompletion,
      parsedQuery: parsedQuery,
      bangState: bangState,
      boundBang: boundBang,
      parsedBang: parsedBang)
  }

  /// Start only the warm scoped-only snapshots and JIT speculative prewarms
  /// implied by the current query. Runs both while the initial barrier is
  /// settling and during active typing so `@m` / `@men` / `!pkil` / `!f` warm
  /// their target sources ahead of `<space>` or `<tab>`.
  func prefetchScopedSources(forCandidateQuery query: String) {
    prefetchScopedSources(for: parseCandidateInput(query))
  }

  private func prefetchScopedSources(for input: ParsedCandidateInput) {
    if let scope = input.parsedQuery.scope {
      fetchScopedSourcesIfNeeded(matching: scope)
    } else if input.bangCompletion != nil || input.parsedBang != nil {
      prewarmResidentBangIndex()
    }
    speculativePreloadIfNeeded(for: input)
  }

  /// Universal JIT speculative preloading across core and plugin sources.
  /// Fires as soon as an in-progress `@<type>` or `!<bang>` is within 1 char
  /// of its target (or uniquely identifies it), pre-warming live sources (e.g.
  /// `!pkil` -> `!pkill`, `@men` -> `@menus`, `!f` -> Spotlight) and warm
  /// scoped catalogs before the user presses Space or Tab.
  private func speculativePreloadIfNeeded(for input: ParsedCandidateInput) {
    guard input.sourceCompletion != nil || input.bangCompletion != nil else { return }
    let registeredTypes =
      finder.registeredTypes.isEmpty
      ? (registry?.registeredResourceTypeProviders().map(\.type) ?? [])
      : finder.registeredTypes
    let boundBangs =
      finder.boundBangs.isEmpty
      ? Self.allBoundBangs(pluginManager: pluginManager, in: sessionSelectorContext())
      : finder.boundBangs
    let scopes = SpeculativePreloadResolver.scopesToPreload(
      sourceCompletionToken: input.sourceCompletion?.token,
      bangCompletionToken: input.bangCompletion?.token,
      registeredTypes: registeredTypes,
      boundBangs: boundBangs)
    guard !scopes.isEmpty, let registry else { return }
    let env = registry.snapshotEnvironment
    for scope in scopes {
      guard finder.speculativePreloadedScopes.insert(scope.signature).inserted else { continue }
      FlashLog.trace("[flashlight] speculative_preload scope=\(scope.signature)")
      fetchScopedSourcesIfNeeded(matching: scope)
      for source in registry.liveCandidateSources(matching: scope) {
        let names = SourceRegistry.matchingLiveSourceNames(in: source, for: scope)
        source.prewarm(
          sources: names.isEmpty ? nil : names,
          in: env,
          scope: finder.scope)
      }
    }
  }

  private static func allBoundBangs(
    pluginManager: PluginManager, in context: PluginSelectorContext
  ) -> [(token: String, scope: SourceScope)] {
    let core = CoreBangs.all.compactMap { bang in
      bang.scope.map { (token: bang.token, scope: $0) }
    }
    let plugin = pluginManager.boundPluginBangs(in: context)
    var seen = Set(core.map(\.token))
    var combined = core
    for entry in plugin where seen.insert(entry.token).inserted {
      combined.append(entry)
    }
    return combined
  }

  /// The catalog store's coalesced (≤1/s) change tick. Always keeps the
  /// resident-level AOT `BangCompletionIndex` warm in the background so typing
  /// `!` is instant on the first keystroke of any session. With a flashlight
  /// session open, re-reads surfaced warm sources uniformly through `registry`.
  func handlePluginCatalogsChanged() {
    prewarmResidentBangIndex()
    switch overlay.inputMode {
    case .commandLine: break
    default: return
    }
    finder.resourceTypesBySource = nil
    finder.resourceTypeLabels = nil
    var surfaced: [String: FlashSource] = [:]
    for source in registry.initialCandidateSnapshotSources()
    where !source.immediateCandidatesAreAuthoritative
      || source.capabilities.contains(.appActivation)
    {
      if source.candidateSourceDescriptors.contains(where: { $0.live == nil && $0.defaultPool }) {
        surfaced[source.identifier] = source
      }
    }
    for source in registry.allCandidateSources()
    where finder.fetchedScopedSourceIDs.contains(source.identifier) {
      surfaced[source.identifier] = source
    }
    guard !surfaced.isEmpty else { return }
    FlashLog.trace(
      "[flashlight] catalogs_changed_repull sources=\(surfaced.count)")
    fanOutCandidateSnapshots(
      Array(surfaced.values), generation: finder.sessionGeneration)
  }

  /// Live queries run only while the user explicitly narrows to a scope
  /// (`@<type>` or a bound `!bang`). Bare flashlight's `per_scope` live rows
  /// are gathered once inside `openCandidateFinderSession`'s initial barrier
  /// and frozen with the warm pool, so typing in bare flashlight stays
  /// synchronous with zero async refreshes.
  private func beginLiveSourceQueriesIfNeeded(for input: ParsedCandidateInput) {
    guard input.sourceCompletion == nil else {
      finder.liveQuery.cancel()
      return
    }
    let scope: SourceScope
    let text: String
    if let bound = input.boundBang {
      scope = bound.scope
      text = bound.remainder
    } else if let typed = input.parsedQuery.scope {
      scope = typed
      text = input.trimmed.trimmed
    } else {
      finder.liveQuery.cancel()
      return
    }
    let sources = registry.liveCandidateSources(matching: scope)
    guard !sources.isEmpty else {
      finder.liveQuery.cancel()
      return
    }
    let queryText =
      SourceRegistry.liveScopeDependsOnText(scope, sources: sources) ? text : ""
    guard
      let token = finder.liveQuery.begin(
        .init(
          filter: scope.signature,
          text: queryText,
          sourceIDs: sources.map(\.identifier).sorted()))
    else { return }
    pullLiveSources(sources, scope: scope, text: queryText, token: token)
  }

  /// The text a live query is keyed by: empty when none of its sources reads
  /// it, so typing re-pulls nothing and their rows stay on screen.
  static func liveQueryText(_ text: String, sources: [FlashSource]) -> String {
    sources.contains(where: \.liveCandidatesDependOnText) ? text : ""
  }

  /// A live source's rows changed while a query shows them (a catalog relist
  /// landed, or an in-place row action mutated a row): pull its sources again
  /// under a renewed token, keeping the rows on screen until the new ones
  /// replace them.
  func refreshLiveCandidates(sourceID: String) {
    if let current = shownLiveQuery, current.sourceIDs.contains(sourceID) {
      let sources = current.sourceIDs.compactMap { registry.source(identifier: $0) }
      guard let token = finder.liveQuery.renew() else { return }
      pullLiveSources(sources, scope: nil, text: current.text, token: token)
      return
    }
    // An in-place row action (e.g. `⌘P` pin/unpin) mutated a bare-mode live
    // source while `followedRow` tracks the selection. Generic for any source.
    if finder.followedRow != nil,
      finder.initialSnapshotReady,
      case .commandLine = overlay.inputMode,
      let source = registry.source(identifier: sourceID),
      source.servesLiveCandidates
    {
      let generation = finder.sessionGeneration
      source.liveCandidates(
        matching: "", sources: nil, in: registry.snapshotEnvironment, scope: finder.scope,
        explicitlyScoped: false
      ) { [weak self] candidates in
        self?.mergeCandidateSnapshotResults(candidates, from: source, generation: generation)
      }
    }
  }

  /// The live query an open flashlight shows; nil with the command line closed
  /// or no active scoped live pull.
  private var shownLiveQuery: CandidateLiveQuery<Candidate>.Query? {
    switch overlay.inputMode {
    case .commandLine: return finder.liveQuery.query
    default: return nil
    }
  }

  /// Whether the open flashlight's query is currently scoped to `change`'s source.
  private func liveQueryShows(_ change: LiveSourceChange) -> Bool {
    guard let source = registry.source(identifier: change.sourceID) else { return false }
    return change.isShown(by: shownLiveQuery, descriptors: source.candidateSourceDescriptors)
  }

  static func liveChangeClockMs() -> Int {
    Int(DispatchTime.now().uptimeNanoseconds / 1_000_000)
  }

  /// A running plugin said the rows of one of its live sources changed
  /// (`changed`). With a flashlight query scoped to that source, its sources
  /// are pulled again and the new rows replace the ones on screen, the
  /// query and the selection staying as they are; with none, nothing
  /// happens and nothing is kept for later. `LiveSourceChangeGate` bounds
  /// the pulls: a burst is one now and one at the end of its interval.
  func pluginLiveSourceChanged(pluginID: String, source: String) {
    let change = LiveSourceChange(sourceID: "plugin:\(pluginID)", source: source)
    guard liveQueryShows(change) else { return }
    switch finder.liveChangeGate.admit(change, nowMs: Self.liveChangeClockMs()) {
    case .pull:
      FlashLog.trace("[flashlight] live_changed_repull source=\(change.sourceID)")
      refreshLiveCandidates(sourceID: change.sourceID)
    case .coalesced:
      break
    case .wait(let ms):
      // Armed only while a query shows the source, for the rest of the
      // interval; a closed session cancels it, and one that moved to
      // another scope finds nothing to pull when it fires.
      liveSourceChangeDeadline.arm(afterMs: ms) { [weak self] in
        guard let self else { return }
        let waiting = self.finder.liveChangeGate.takeWaiting()
        guard
          let shown = waiting.sorted(by: { $0.sourceID < $1.sourceID })
            .first(where: self.liveQueryShows)
        else { return }
        self.finder.liveChangeGate.pulled(nowMs: Self.liveChangeClockMs())
        FlashLog.trace("[flashlight] live_changed_repull source=\(shown.sourceID) trailing=true")
        self.refreshLiveCandidates(sourceID: shown.sourceID)
      }
    }
  }

  private func pullLiveSources(
    _ sources: [FlashSource],
    scope: SourceScope?,
    text: String,
    token: CandidateLiveQuery<Candidate>.Token
  ) {
    let env = registry.snapshotEnvironment
    for source in sources {
      let sourceID = source.identifier
      let matchingNames = scope.map { SourceRegistry.matchingLiveSourceNames(in: source, for: $0) }
      source.liveCandidates(
        matching: text,
        sources: matchingNames.flatMap { $0.isEmpty ? nil : $0 },
        in: env,
        scope: finder.scope,
        explicitlyScoped: true
      ) { [weak self] candidates in
        let deliver = { [weak self] in
          guard let self, self.finder.liveQuery.isCurrent(token) else { return }
          if !candidates.contains(where: { $0.sortKey.isEmpty }) {
            guard self.finder.liveQuery.receive(candidates, sourceID: sourceID, token: token)
            else { return }
            self.scheduleCoalescedCandidateFinderRerender()
            return
          }
          self.finder.preparationQueue.async { [weak self] in
            let prepared = CandidateFinder.prepare(candidates)
            DispatchQueue.main.async { [weak self] in
              guard let self,
                self.finder.liveQuery.receive(prepared, sourceID: sourceID, token: token)
              else { return }
              self.scheduleCoalescedCandidateFinderRerender()
            }
          }
        }
        if Thread.isMainThread {
          deliver()
        } else {
          DispatchQueue.main.async(execute: deliver)
        }
      }
    }
  }

  /// Fan user-requested non-location snapshots out in parallel. Initial location
  /// sources use the one-publish barrier above; this merge path is only reached
  /// after an explicit `@type` / `!` opt-in.
  private func fanOutCandidateSnapshots(
    _ sources: [FlashSource],
    generation: UInt64
  ) {
    let env = registry.snapshotEnvironment
    for source in sources {
      source.snapshotCandidates(in: env, scope: finder.scope) {
        [weak self] candidates in
        self?.mergeCandidateSnapshotResults(candidates, from: source, generation: generation)
      }
    }
  }

  /// Merge one explicitly requested non-location source into the frozen initial
  /// pool, then re-render at the current query. Late replies from a closed or
  /// superseded session are dropped via the generation and surface guards.
  private func mergeCandidateSnapshotResults(
    _ candidates: [Candidate],
    from source: FlashSource,
    generation: UInt64
  ) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.mergeCandidateSnapshotResults(candidates, from: source, generation: generation)
      }
      return
    }
    guard generation == finder.sessionGeneration else { return }
    let sourceID = source.identifier
    // Stamped before the preparation that may reorder replies for one source.
    let stamp = finder.snapshotOrdering.stamp(sourceID)
    if !candidates.contains(where: { $0.sortKey.isEmpty }) {
      receivePreparedCandidateSnapshot(
        candidates,
        sourceID: sourceID,
        generation: generation,
        stamp: stamp)
      return
    }
    finder.preparationQueue.async { [weak self] in
      let prepared = CandidateFinder.prepare(candidates)
      DispatchQueue.main.async { [weak self] in
        self?.receivePreparedCandidateSnapshot(
          prepared,
          sourceID: sourceID,
          generation: generation,
          stamp: stamp)
      }
    }
  }

  private func receivePreparedCandidateSnapshot(
    _ candidates: [Candidate],
    sourceID: String,
    generation: UInt64,
    stamp: UInt64
  ) {
    guard generation == finder.sessionGeneration else { return }
    guard finder.snapshotOrdering.accept(sourceID, stamp: stamp) else {
      FlashLog.trace("[flashlight] merge_superseded source=\(sourceID) stamp=\(stamp)")
      return
    }
    switch overlay.inputMode {
    case .commandLine: break
    default: return
    }
    if finder.initialBarrier != nil {
      finder.deferredScopedSnapshots[sourceID] = candidates
      FlashLog.trace(
        "[flashlight] merge_deferred source=\(sourceID) count=\(candidates.count)")
      return
    }
    publishPreparedCandidateSnapshot(candidates, sourceID: sourceID)
    scheduleCoalescedCandidateFinderRerender()
  }

  private func publishPreparedCandidateSnapshot(_ candidates: [Candidate], sourceID: String) {
    let ownedPrefix = sourceID + "."
    var pool = finder.candidates.filter { candidate in
      candidate.sourceID != sourceID && !candidate.sourceID.hasPrefix(ownedPrefix)
    }
    pool.append(contentsOf: candidates)
    finder.candidates = pool
    FlashLog.trace(
      "[flashlight] merge source=\(sourceID) count=\(candidates.count) "
        + "pool=\(finder.candidates.count)")
  }

  private func publishDeferredScopedSnapshots(generation: UInt64) {
    guard generation == finder.sessionGeneration else { return }
    let deferred = finder.deferredScopedSnapshots
    finder.deferredScopedSnapshots.removeAll()
    for sourceID in deferred.keys.sorted() {
      guard let candidates = deferred[sourceID] else { continue }
      publishPreparedCandidateSnapshot(candidates, sourceID: sourceID)
    }
  }

  /// Re-render once per runloop turn no matter how many opt-in sources merged.
  private func scheduleCoalescedCandidateFinderRerender() {
    guard !finder.mergeRerenderScheduled else { return }
    finder.mergeRerenderScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.finder.mergeRerenderScheduled = false
      self.rerenderActiveCandidateFinderSurface()
    }
  }

  /// Re-score and repaint whichever flashlight surface is open after the pool
  /// changed mid-session. Both refresh paths fully replace the rendered rows, so
  /// inserting late candidates is safe; the user's typed query and selection are
  /// preserved by the existing scoring path.
  private func rerenderActiveCandidateFinderSurface() {
    switch overlay.inputMode {
    case .commandLine:
      // This is a passive re-render (late candidates merged in), not a caret
      // move — pick up the field editor's live caret so it isn't snapped back to
      // a stale stored index the user has since moved past with an arrow/click.
      overlay.syncCommandLineCursorFromField()
      refreshCommandLine(
        text: overlay.commandLineText, cursorIndex: overlay.commandLineCursorIndex)
    default:
      break
    }
    if finder.queryEvaluationSettledGeneration
      == finder.queryEvaluationInFlightGeneration
    {
      finder.queryEvaluationSettledGeneration = nil
      finder.queryEvaluationInFlightGeneration = nil
    }
    replayDeferredCandidateSubmissionIfReady()
  }

  /// Translate a `!<token>` range from the candidate-finder query into the
  /// full command buffer (`":flashlight !claude hello"`). Returns an `NSRange`
  /// so the panel can drive `attributedStringValue` without re-parsing.
  func tokenRangeInCommand(
    command: String,
    query: String,
    tokenRange: Range<String.Index>
  ) -> NSRange {
    let tokenOffset = query.distance(from: query.startIndex, to: tokenRange.lowerBound)
    let tokenLen = query.distance(from: tokenRange.lowerBound, to: tokenRange.upperBound)
    let prefixLen = command.count - query.count
    let location = max(0, prefixLen + tokenOffset)
    let utf16Prefix = command.index(
      command.startIndex,
      offsetBy: min(location, command.count))
    let utf16End = command.index(
      utf16Prefix,
      offsetBy: min(tokenLen, command.distance(from: utf16Prefix, to: command.endIndex)))
    let nsLocation = utf16Prefix.utf16Offset(in: command)
    let nsLength = utf16End.utf16Offset(in: command) - nsLocation
    return NSRange(location: nsLocation, length: max(0, nsLength))
  }

  func refreshCommandLine(text: String, cursorIndex: Int? = nil) {
    let command = Self.commandLineBuffer(from: text)
    overlay.commandLineText = command
    overlay.commandLineCursorIndex = cursorIndex ?? command.count
    if let query = NormalModeDispatcher.commandLineCandidateQuery(command) {
      clearCommandLineCompletionState()
      // A pick lists its own rows only: `@`, `!` and `=` are filter text.
      if finder.menu != nil {
        applyMenuMatches(query: query)
        overlay.displayCommandLine(
          command, suggestions: candidateFinderDisplayItems(),
          emptyText: "no line matches; Return answers with what you typed",
          cursorIndex: overlay.commandLineCursorIndex, prompt: finder.menu?.prompt)
        return
      }
      if finder.candidates.isEmpty,
        finder.initialBarrier == nil,
        !finder.initialSnapshotReady
      {
        // Cold command line (typed without a mapped flashlight entry): begin
        // the same one-publish initial gather as an explicit open.
        openCandidateFinderSession(scope: finder.scope)
      }
      let input = parseCandidateInput(query)
      let bypassesBarrier =
        input.boundBang == nil
        && (input.bangState.map { $0.confirmed && bangBypassesInitialBarrier(token: $0.token) }
          ?? false)
      if finder.initialBarrier != nil, input.sourceCompletion == nil, !bypassesBarrier {
        prefetchScopedSources(for: input)
        let suggestions: [CandidateDisplayItem]?
        if input.scope == nil, input.bangCompletion == nil, input.bangState == nil,
          exclusiveQueryPrefix(for: input.trimmed) == nil, !finder.provisionalCandidates.isEmpty
        {
          updateProvisionalCandidateMatches(input: input)
          suggestions = candidateFinderDisplayItems()
        } else {
          // Keep the native text field live while the initial catalogs fan in,
          // without double-pulling explicit scoped live sources or painting a
          // false "no matching app" result. Finalization re-scores the latest
          // text and reveals the complete frozen pool once.
          finder.currentQuery = query
          finder.matches = []
          finder.selectedIndex = 0
          suggestions = nil
        }
        overlay.displayCommandLine(
          command,
          suggestions: suggestions,
          emptyText: "",
          cursorIndex: overlay.commandLineCursorIndex)
        return
      }
      // Bang lock: once the user has typed a space after `!<token>`, the
      // remainder of the query semantically belongs to that bang's
      // dispatch (e.g. `!g rust language` → "search Google for 'rust
      // language'"). Showing candidate rows in that state was confusing
      // — the user was matching against bang names instead of typing
      // the query — so we drop the suggestions and pass the confirmed
      // bang range to the panel so it can underline `!g` and visually
      // acknowledge the lock-in. Backspacing past the space (no
      // confirmed bang anymore) unlocks and the bang list returns.
      // A bang bound to a candidate source (`!f report`) instead lists
      // that source's rows for the remainder, still underlined.
      if let bang = input.bangState, bang.confirmed, input.boundBang != nil {
        updateCandidateMatches(input: input)
        overlay.displayCommandLine(
          command,
          suggestions: candidateFinderDisplayItems(),
          emptyText: "",
          cursorIndex: overlay.commandLineCursorIndex,
          underlineRange: tokenRangeInCommand(
            command: command, query: query, tokenRange: bang.bangRange))
        return
      }
      if let bang = input.bangState, bang.confirmed {
        // The locked-in query now belongs to the bang's dispatch, so keep
        // `finder.currentQuery` current — submit re-parses it for the
        // remainder. This branch returns before `updateCandidateMatches` (which
        // normally sets it), so without this it stays stuck at the value from
        // before the confirming space: `!g weather paris` then searched nothing
        // and `weather !g paris` searched only "weather".
        finder.liveQuery.cancel()
        invalidateCandidateQueryEvaluation()
        finder.currentQuery = query
        finder.matches = []
        finder.selectedIndex = 0
        let queryRange = tokenRangeInCommand(
          command: command, query: query, tokenRange: bang.bangRange)
        overlay.displayCommandLine(
          command,
          suggestions: nil,
          emptyText: "",
          cursorIndex: overlay.commandLineCursorIndex,
          underlineRange: queryRange,
          underlineInvalid: !confirmedBangIsKnown(bang.token))
        return
      }
      updateCandidateMatches(input: input)
      overlay.displayCommandLine(
        command,
        suggestions: candidateFinderDisplayItems(),
        cursorIndex: overlay.commandLineCursorIndex)
      return
    }
    if let context = commandLineCompletionContext(for: command) {
      clearCandidateFinderState()
      finder.completions.update(context: context, frecency: frecencyStore)
      overlay.displayCommandLine(
        command,
        suggestions: commandLineCompletionDisplayItems(),
        emptyText: "no matching command",
        cursorIndex: overlay.commandLineCursorIndex)
      return
    }
    clearCandidateFinderState()
    clearCommandLineCompletionState()
    overlay.displayCommandLine(command, cursorIndex: overlay.commandLineCursorIndex)
  }

  private func commandLineCompletionContext(for command: String)
    -> NormalModeDispatcher.CommandLineCompletionContext?
  {
    NormalModeDispatcher.commandLineCompletions(command, inventory: commandLineInventory())
  }

  /// The words this command session resolves against, built once: plugin
  /// registrations and help topics do not change while one command field
  /// is open, so rebuilding them on every character only adds input latency.
  func commandLineInventory() -> NormalModeDispatcher.CommandLineInventory {
    if let cached = finder.commandLineInventory { return cached }
    let inventory = makeCommandLineInventory()
    finder.commandLineInventory = inventory
    return inventory
  }

  /// Frecency boost for a command-line completion label. Falls back to
  /// 0 when the store is unavailable (couldn't open the JSON file) or
  /// the label has never been opened.
  private func commandFrecencyBoost(label: String) -> Int {
    guard let frecencyStore else { return 0 }
    return frecencyStore.boost(forKey: FrecencyKey.command(label: label))
  }

  /// Record a frecency open against a command-line verb (`:flashlight`,
  /// `:help`, …). Called from every `submitCommandLine` so the empty-
  /// `:` prompt surfaces the user's actual habits.
  private func recordCommandLineFrecency(rawInput: String) {
    guard let frecencyStore else { return }
    var trimmed = rawInput.trimmingCharacters(in: .whitespaces)
    if trimmed.hasPrefix(":") { trimmed.removeFirst() }
    guard let verb = trimmed.split(whereSeparator: { $0.isWhitespace }).first else { return }
    let label = verb.lowercased()
    guard !label.isEmpty else { return }
    frecencyStore.recordOpen(itemKey: FrecencyKey.command(label: label))
  }

  var commandBarSuggestionCount: Int {
    max(1, config.flashlight.suggestionCount)
  }

  func commandLineCompletionDisplayItems() -> [CandidateDisplayItem] {
    finder.completions.displayItems(windowSize: commandBarSuggestionCount)
  }

  private func clearCommandLineCompletionState() {
    finder.completions = CommandLineCompletionList()
  }

  static func commandLineBuffer(from raw: String) -> String {
    raw.hasPrefix(":") ? raw : ":\(raw)"
  }

  /// Score the synchronous in-memory warm seed for bare flashlight queries on
  /// frame 1 while slower async sources are still settling in `initialBarrier`.
  /// Never triggers live pulls, evaluator fan-outs, or incremental-cache writes.
  private func updateProvisionalCandidateMatches(input: ParsedCandidateInput) {
    let trimmed = input.trimmed
    finder.currentQuery = trimmed
    let pool = finder.provisionalCandidates
    let sortLimit = max(commandBarSuggestionCount * 3, 30)
    if trimmed.trimmed.isEmpty {
      let sorted = CandidateFinder.sortedEmptyMatches(
        pool: pool, precedence: precedenceTable(), limit: sortLimit)
      applyCandidateMatches(sorted)
      return
    }
    let normalizedQuery = CandidateFinder.normalizedScoringQuery(
      trimmed, scope: nil, matching: registry.matchingOptions(for: nil))
    let fuzzy = NormalModeDispatcher.fuzzyScorer(normalizedQuery: normalizedQuery)
    let boosts = frecencyStore.flatMap { $0.isEmpty ? nil : $0.boosts() }
    let ranked = CandidateFinder.scoreAndRank(
      pool: pool,
      normalizedQuery: normalizedQuery,
      fuzzyScore: fuzzy,
      boosts: boosts,
      precedence: precedenceTable(),
      limit: sortLimit,
      allowParallel: true)
    applyCandidateMatches(ranked.display)
  }

  /// Leading exclusive query-evaluator prefix declared by any registered
  /// evaluator (e.g. `"="`), or nil when the query is not exclusive.
  private func exclusiveQueryPrefix(for text: String) -> String? {
    let prefixes =
      finder.exclusiveQueryPrefixes.isEmpty
      ? (registry?.registeredQueryEvaluationPrefixes() ?? [])
      : finder.exclusiveQueryPrefixes
    guard !prefixes.isEmpty else { return nil }
    for prefix in prefixes where !prefix.isEmpty && text.hasPrefix(prefix) {
      return prefix
    }
    return nil
  }

  private func updateCandidateMatches(input: ParsedCandidateInput) {
    let query = input.rawQuery
    if finder.menu != nil { return applyMenuMatches(query: query) }
    let probe = LatencyProbe.arm(.flashlightKey)
    let t0 = LatencyProbe.now
    // `@<type>` narrows the pool to one resource type; the residual text after
    // the `@type ` token is the actual fuzzy query.
    let sourceCompletion = input.sourceCompletion
    // A confirmed bang that lists candidates (`!clip `, `!f report`, `!pkill `)
    // scopes the rest of the query identically to `@<type>`.
    let boundBang = input.boundBang
    let scope = input.scope
    let trimmed = input.trimmed
    finder.currentQuery = sourceCompletion?.token ?? trimmed
    beginLiveSourceQueriesIfNeeded(for: input)
    if boundBang == nil, let exclusive = exclusiveQueryPrefix(for: trimmed) {
      finder.incrementalCache = nil
      beginCandidateQueryEvaluationIfNeeded(text: trimmed, exclusivePrefix: exclusive)
      // An exclusive evaluator prefix suppresses the ordinary catalog while its
      // owning evaluator answers settle.
      applyCandidateMatches([])
      finishFlashlightKey(probe, path: "evaluator", pool: 0, matches: 0, startedAt: t0)
      return
    }
    let parsedBang = input.parsedBang

    // Pull scoped-only warm stores and fire JIT speculative preloading as soon
    // as the user is 1 char away from (or uniquely prefixes) a bound bang or
    // resource type (`!pkil`, `@men`, `!f`, etc.).
    prefetchScopedSources(for: input)

    if boundBang == nil, let token = bangListToken(input: input) {
      invalidateCandidateQueryEvaluation()
      finder.incrementalCache = nil
      finder.indexGenerationCounter &+= 1
      showBangList(token: token, probe: probe, startedAt: t0)
      return
    }

    // Bump the generation so any scoring job that completes AFTER
    // this keystroke is dropped silently when its callback fires.
    finder.indexGenerationCounter &+= 1
    let generation = finder.indexGenerationCounter
    let sortLimit = max(commandBarSuggestionCount * 3, 30)

    if let completion = sourceCompletion {
      invalidateCandidateQueryEvaluation()
      let pool = sessionSourceCompletionCandidates()
      let scoringText = ResourceTypes.suggestion(for: completion.token) ?? completion.token
      let tFiltered = LatencyProbe.now
      let normalizedQuery = NormalModeDispatcher.normalizedSearchText(scoringText)
      let fuzzy = NormalModeDispatcher.fuzzyScorer(normalizedQuery: normalizedQuery)
      let ranked = CandidateFinder.scoreAndRank(
        pool: pool,
        normalizedQuery: normalizedQuery,
        fuzzyScore: fuzzy,
        precedence: precedenceTable(),
        limit: sortLimit,
        allowParallel: false)
      finder.incrementalCache = nil
      applyCandidateMatches(ranked.display)
      finishFlashlightKey(
        probe, path: "completion", pool: pool.count, matches: ranked.display.count, startedAt: t0,
        filteredAt: tFiltered)
      return
    }

    if let bang = parsedBang {
      invalidateCandidateQueryEvaluation()
      let bangs = CandidateFinder.prepare(bangListCandidates())
      let tFiltered = LatencyProbe.now
      let normalizedQuery = NormalModeDispatcher.normalizedSearchText(bang.token)
      let fuzzy = NormalModeDispatcher.fuzzyScorer(normalizedQuery: normalizedQuery)
      let ranked = CandidateFinder.scoreAndRank(
        pool: bangs,
        normalizedQuery: normalizedQuery,
        fuzzyScore: fuzzy,
        precedence: precedenceTable(),
        limit: sortLimit,
        allowParallel: false)
      finder.incrementalCache = nil
      applyCandidateMatches(ranked.display)
      finishFlashlightKey(
        probe, path: "completion", pool: bangs.count, matches: ranked.display.count, startedAt: t0,
        filteredAt: tFiltered)
      return
    }

    let scoringText = boundBang?.remainder ?? trimmed
    let poolEntry = filteredCandidatePoolEntry(scope: scope, sortLimit: sortLimit)
    let pool = poolEntry.pool
    let tFiltered = LatencyProbe.now

    if scoringText.trimmed.isEmpty {
      invalidateCandidateQueryEvaluation()
      // O(1) pre-sorted Top-K default view for this scope/epoch.
      finder.incrementalCache = nil
      applyCandidateMatches(poolEntry.emptyTopK)
      finishFlashlightKey(
        probe, path: "empty", pool: pool.count, matches: poolEntry.emptyTopK.count, startedAt: t0,
        filteredAt: tFiltered)
      return
    }

    // Bare input is additive: every registered evaluator gets the same exact
    // text. A confirmed `@type` remains catalog-only, but still uses the
    // large-pool ranker below (parallel scoring, zero-copy index incremental
    // narrowing, and a bounded display sort).
    if scope == nil {
      beginCandidateQueryEvaluationIfNeeded(text: scoringText.trimmed, exclusivePrefix: nil)
    } else {
      invalidateCandidateQueryEvaluation()
    }

    let tScoringStart = LatencyProbe.now
    let matchingOptions = registry.matchingOptions(for: scope)
    let normalizedQuery = CandidateFinder.normalizedScoringQuery(
      scoringText, scope: scope, matching: matchingOptions)
    let fuzzy = NormalModeDispatcher.fuzzyScorer(normalizedQuery: normalizedQuery)
    let signature = scope?.signature ?? ""

    // Zero-copy incremental narrowing: reuse bare `Int` indices into `pool`
    // without allocating a copied `[Candidate]` slice on each keystroke.
    let activeIndices: [Int]?
    let isIncremental: Bool
    if let cache = finder.incrementalCache,
      cache.epoch == finder.candidatesEpoch,
      cache.signature == signature,
      CandidateFinder.canReuseIncrementalCache(
        previousQuery: cache.normalizedQuery, nextQuery: normalizedQuery)
    {
      activeIndices = cache.indices
      isIncremental = true
    } else {
      activeIndices = nil
      isIncremental = false
    }

    let boosts = frecencyStore.flatMap { $0.isEmpty ? nil : $0.boosts() }
    let ranked = CandidateFinder.scoreAndRank(
      pool: pool,
      activeIndices: activeIndices,
      normalizedQuery: normalizedQuery,
      fuzzyScore: fuzzy,
      boosts: boosts,
      precedence: precedenceTable(),
      limit: sortLimit,
      allowParallel: true,
      hasHeavyRows: poolEntry.hasHeavyRows)
    let sorted = ranked.display
    let tSorted = LatencyProbe.now

    guard generation == self.finder.indexGenerationCounter else { return }
    finder.incrementalCache = (
      normalizedQuery: normalizedQuery,
      indices: ranked.matchedIndices,
      epoch: finder.candidatesEpoch,
      signature: signature
    )
    applyCandidateMatches(sorted)
    let tRendered = LatencyProbe.now
    var stages = LatencyStages()
    stages.add("score", since: tScoringStart, until: tSorted)
    stages.add("render", since: tSorted, until: tRendered)
    finishFlashlightKey(
      probe, path: "ranked", pool: pool.count, matches: sorted.count, startedAt: t0,
      filteredAt: tFiltered, endedAt: tRendered,
      fields: [
        ("scored", "\(activeIndices?.count ?? pool.count)"),
        ("inc", "\(isIncremental)"),
      ] + stages.fields)
  }

  /// One evaluation of the candidate list, as `[latency] flashlight_key` at
  /// `trace`. `ms` runs from the key when the evaluation ran in its turn
  /// (`origin` says so), else it is `eval_ms`: this evaluation alone, which a
  /// landing snapshot or a re-render also runs. `path` is the list it built:
  /// `ranked` (the fuzzy ranker), `completion` (a `@` source or bang
  /// completion pool), `bangs` (the bang index), `empty` (no query yet) or
  /// `evaluator` (a leading `=`, answered off this path). `filter_ms` is the
  /// pool's construction. A `menu choose` list is not the flashlight's and
  /// is not measured.
  private func finishFlashlightKey(
    _ probe: LatencyProbe, path: String, pool: Int, matches: Int, startedAt: TimeInterval,
    filteredAt: TimeInterval? = nil, endedAt: TimeInterval = LatencyProbe.now,
    fields: [(String, String)] = []
  ) {
    var stages = LatencyStages()
    stages.add("eval", since: startedAt, until: endedAt)
    if let filteredAt { stages.add("filter", since: startedAt, until: filteredAt) }
    probe.finish(
      endedAt: endedAt,
      fields: [("path", path), ("pool", "\(pool)"), ("matches", "\(matches)")] + stages.fields
        + fields,
      attributes: ["path": path])
  }

  /// Build a `PrecedenceTable` from the live source descriptors and config
  /// overrides. Frozen once with the candidate snapshot so query-time sorting
  /// uses a prepared table.
  func buildCandidateFinderPrecedenceTable() -> CandidateFinder.PrecedenceTable {
    buildCandidateFinderPrecedenceTable(sources: registry.registeredCandidateSourceDescriptors())
  }

  private func buildCandidateFinderPrecedenceTable(
    sources: [CandidateSourceDescriptor]
  ) -> CandidateFinder.PrecedenceTable {
    CandidateFinder.PrecedenceTable(
      sources: sources,
      overrides: Self.sourceWeights(typeWeights: config.flashlight.precedence, sources: sources),
      aliveBonus: config.flashlight.precedenceAliveBonus)
  }

  private static func resourceTypesMap(
    from descriptors: [CandidateSourceDescriptor]
  ) -> [String: String] {
    var types: [String: String] = [:]
    types.reserveCapacity(descriptors.count)
    for descriptor in descriptors where !descriptor.type.isEmpty {
      types[descriptor.name.lowercased()] = descriptor.type
    }
    return types
  }

  /// Session-cached lowered-source → resource-type map so display labeling and
  /// `@<type>` filtering never lock `SourceRegistry` or sort descriptors on
  /// every keystroke.
  private func sessionResourceTypesBySource() -> [String: String] {
    if let cached = finder.resourceTypesBySource { return cached }
    guard let registry else { return [:] }
    let types = registry.resourceTypesBySource()
    finder.resourceTypesBySource = types
    return types
  }

  /// `[flashlight.precedence]` weighs resource types; the table weighs
  /// sources: each type's weight goes to every source of it.
  static func sourceWeights(
    typeWeights: [String: Int], sources: [CandidateSourceDescriptor]
  ) -> [String: Int] {
    var weights: [String: Int] = [:]
    for source in sources {
      if let weight = typeWeights[source.type] { weights[source.name] = weight }
    }
    return weights
  }

  private func precedenceTable() -> CandidateFinder.PrecedenceTable {
    finder.precedenceTable
  }

  /// Set `finder.matches` and clamp the selected index.
  /// Centralised so the SearchService completion and the disabled-
  /// mode fallback can't drift on the selection-bounds rules.
  private func applyCandidateMatches(_ matches: [CandidateMatch]) {
    let catalogMatches: [CandidateMatch]
    if finder.queryAnswers.isEmpty {
      catalogMatches = matches
    } else {
      let answerKeys = Set(
        finder.queryAnswers.map {
          "\($0.sourceID)\u{0}\($0.title)"
        })
      catalogMatches = matches.filter {
        !answerKeys.contains("\($0.candidate.sourceID)\u{0}\($0.candidate.title)")
      }
    }
    let answers = finder.queryAnswers.enumerated().map { index, candidate in
      CandidateMatch(candidate: candidate, score: Int.max - index)
    }
    finder.matches = answers + catalogMatches
    if let followed = finder.followedRow,
      let index = finder.matches.firstIndex(where: {
        $0.candidate.sourcePayload == followed.payload && $0.candidate.source == followed.source
      })
    {
      finder.followedRow = nil
      finder.selectedIndex = index
    }
    if finder.matches.isEmpty {
      finder.selectedIndex = 0
    } else {
      finder.selectedIndex = min(
        max(finder.selectedIndex, 0), finder.matches.count - 1)
    }
  }

  /// Launch one evaluator fan-out per canonical bare query. The session and
  /// per-query generations jointly reject results from closed surfaces and
  /// superseded keystrokes. `SourceRegistry` itself completes only once, so a
  /// multi-plugin response produces a single repaint.
  private func beginCandidateQueryEvaluationIfNeeded(
    text: String, exclusivePrefix: String?
  ) {
    let exactText = text.trimmed
    guard !exactText.isEmpty, exactText != finder.queryEvaluationText else {
      return
    }
    finder.queryEvaluationGeneration &+= 1
    let evaluationGeneration = finder.queryEvaluationGeneration
    let sessionGeneration = finder.sessionGeneration
    finder.queryEvaluationText = exactText
    finder.queryAnswers = []
    finder.queryEvaluationInFlightGeneration = evaluationGeneration
    finder.queryEvaluationSettledGeneration = nil

    registry.evaluateQuery(
      QueryEvaluationRequest(
        surface: .flashlight,
        text: exactText,
        exclusivePrefix: exclusivePrefix)
    ) { [weak self] candidates in
      guard let self,
        sessionGeneration == self.finder.sessionGeneration,
        evaluationGeneration == self.finder.queryEvaluationGeneration,
        exactText == self.finder.queryEvaluationText
      else { return }
      switch self.overlay.inputMode {
      case .commandLine: break
      default: return
      }
      self.finder.queryAnswers = candidates
      if !candidates.isEmpty {
        self.finder.selectedIndex = 0
      }
      if !candidates.isEmpty || self.finder.submissionDeferral.hasPendingAction {
        // Do not open the submission gate until the coalesced render has put
        // these answers into `finder.matches`.
        self.finder.queryEvaluationSettledGeneration = evaluationGeneration
        self.scheduleCoalescedCandidateFinderRerender()
      } else {
        // No answer lane changed and nobody is waiting to submit, so the fuzzy
        // rows already on screen are final for this exact query.
        self.finder.queryEvaluationInFlightGeneration = nil
      }
    }
  }

  private func invalidateCandidateQueryEvaluation() {
    finder.queryEvaluationGeneration &+= 1
    finder.queryEvaluationInFlightGeneration = nil
    finder.queryEvaluationSettledGeneration = nil
    finder.queryEvaluationText = ""
    finder.queryAnswers = []
  }

  /// Dynamic bang rows from wildcard (`!*`) catalog sources, read directly from
  /// the warm store without polluting `finder.candidates` with 10k bang rows.
  private func wildcardCatalogBangRows() -> [Candidate] {
    guard let registry else { return [] }
    let env = registry.snapshotEnvironment
    var rows: [Candidate] = []
    for source in registry.scopedOnlyCandidateSources(matching: nil) where source.answersEveryBang {
      rows.append(
        contentsOf: source.candidates(in: env, scope: .all).filter {
          $0.kind == CandidateFinder.bangKind
        })
    }
    return pluginManager.filterWildcardBangRows(rows, userBangs: config.flashlight.bangs)
  }

  /// Monotonic generation sum across all wildcard bang catalogs in the store.
  private func wildcardBangCatalogGeneration() -> UInt64 {
    var gen: UInt64 = 0
    for plugin in pluginManager.sources where plugin.answersEveryBang {
      let id = String(plugin.identifier.dropFirst("plugin:".count))
      if let entry = pluginManager.catalogStore.entry(for: id) {
        gen &+= entry.generation
      }
    }
    return gen
  }

  /// The bang-list pool: static manifest-declared bangs plus dynamic bang rows
  /// from wildcard catalogs and any session-local bang candidates.
  private func bangListCandidates() -> [Candidate] {
    let sessionBangs = pluginManager.filterWildcardBangRows(
      finder.candidates.filter { $0.kind == CandidateFinder.bangKind },
      userBangs: config.flashlight.bangs)
    let catalogBangs = sessionBangs.isEmpty ? wildcardCatalogBangRows() : sessionBangs
    return CoreBangs.candidates
      + pluginManager.bangCandidates(in: sessionSelectorContext())
      + UserBangs.candidates(config.flashlight.bangs)
      + catalogBangs
  }

  /// The scope a confirmed `!token` swaps the pool to: a core bang's first
  /// (`!f` → `@files`), else any plugin bang registration (`source:` or `type:`).
  private func bangCandidateScope(token: String) -> SourceScope? {
    CoreBangs.bang(token: token)?.scope
      ?? pluginManager.bangCandidateScope(token: token, in: sessionSelectorContext())
  }

  /// Whether a confirmed `!token` may bypass the initial catalog gather barrier
  /// (declared via `bypasses_initial_barrier: true` on a core or plugin bang).
  private func bangBypassesInitialBarrier(token: String) -> Bool {
    if CoreBangs.bang(token: token)?.bypassesInitialBarrier == true { return true }
    return pluginManager.bangBypassesInitialBarrier(token: token, in: sessionSelectorContext())
  }

  /// Build or refresh the resident-persistent AOT `BangCompletionIndex` off
  /// main so typing `!` on the very first keystroke of any session hits in 0 ms.
  func prewarmResidentBangIndex() {
    guard registry != nil else { return }
    let limit = max(commandBarSuggestionCount * 3, 30)
    let key = CandidateFinderSession.ResidentBangIndexKey(
      pluginVersion: pluginManager.hotSnapshotGeneration(),
      bangCatalogGeneration: wildcardBangCatalogGeneration(),
      userBangs: config.flashlight.bangs,
      limit: limit)
    if finder.residentBangIndex?.key == key || finder.residentBangIndexBuilding == key {
      return
    }
    finder.residentBangIndexBuilding = key
    let declared =
      CoreBangs.candidates
      + pluginManager.bangCandidates(in: PluginSelectorContext())
      + UserBangs.candidates(config.flashlight.bangs)
    let catalogBangs = wildcardCatalogBangRows()
    let precedence = buildCandidateFinderPrecedenceTable()
    finder.preparationQueue.async { [weak self] in
      let index = BangCompletionIndex(
        candidates: declared + catalogBangs,
        precedence: precedence, limit: limit)
      DispatchQueue.main.async {
        guard let self, self.finder.residentBangIndexBuilding == key else { return }
        self.finder.residentBangIndexBuilding = nil
        self.finder.residentBangIndexGeneration &+= 1
        let gen = self.finder.residentBangIndexGeneration
        self.finder.residentBangIndex = (key: key, generation: gen, index: index)
        self.finder.bangIncremental = nil
        if case .commandLine = self.overlay.inputMode {
          self.scheduleCoalescedCandidateFinderRerender()
        }
      }
    }
  }

  /// Dispatch a named `#[range=user|<name>]` status-bar click through the
  /// `[statusbar.click]` action map — tmux's status-line mouse model: the
  /// span names the action, the binding lives in config. URLs open
  /// activating; action arrays run through the mapping-command dispatcher
  /// (same power as a keybinding, e.g. ["flash", "screen", "lock"]).
  func performStatusBarClickAction(named name: String) {
    guard let action = config.statusBar.clickActions[name] else {
      FlashLog.warn(
        "[statusbar] click range \"\(name)\" has no [statusbar.click] action configured")
      overlay.displayBanner("no [statusbar.click] action for \"\(name)\"")
      return
    }
    FlashLog.debug("[statusbar] click_action name=\(name)")
    switch action {
    case .url(let raw):
      guard let url = URLParsing.url(raw) else { return }
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = true
      NSWorkspace.shared.open(url, configuration: configuration, completionHandler: nil)
    case .command(let command):
      performMappingCommand(command)
    }
  }

  /// True when a confirmed `!token` is actually routable (O(1) lookup across
  /// core bangs, plugin manifests, user bangs, and the resident bang index).
  private func confirmedBangIsKnown(_ token: String) -> Bool {
    let lc = token.lowercased()
    if CoreBangs.bang(token: lc) != nil { return true }
    if pluginManager.declaresBang(token: lc, in: sessionSelectorContext()) { return true }
    if UserBangs.bang(token: lc, in: config.flashlight.bangs) != nil { return true }
    if let resident = finder.residentBangIndex, resident.index.tokens.contains(lc) {
      return true
    }
    if let index = finder.bangIndex, index.epoch == finder.candidatesEpoch,
      index.session == finder.sessionGeneration
    {
      return index.index.tokens.contains(lc)
    }
    return false
  }

  /// The token a `!` query lists bangs for: `!<token>` being typed, or a
  /// confirmed one no candidate source owns (`!g rust` keeps listing `g`).
  /// Nil when the query is no bang, or a confirmed bang that swaps the pool
  /// to its source (`!f report`).
  private func bangListToken(input: ParsedCandidateInput) -> String? {
    if input.boundBang != nil {
      return nil
    }
    if let bang = input.parsedBang { return bang.token }
    // The raw query: a trailing space after a bare sigil dismisses the list
    // (`!` shows the bangs, `! ` does not).
    return input.bangCompletion?.token
  }

  /// The bang list for `token` without scoring every bang on the main
  /// thread: the index's prefix tier at once, completed by the full scorer
  /// off the main thread (with incremental narrowing) when that tier does not
  /// fill the display.
  private func showBangList(token: String, probe: LatencyProbe, startedAt t0: TimeInterval) {
    let epoch = finder.candidatesEpoch
    let sessionGeneration = finder.sessionGeneration
    let finish = { [self] (pool: Int, matches: Int, final: Bool) in
      finishFlashlightKey(
        probe, path: "bangs", pool: pool, matches: matches, startedAt: t0,
        fields: [("final", "\(final)")])
    }
    guard let resolved = bangCompletionIndex(epoch: epoch) else {
      applyCandidateMatches([])
      return finish(0, 0, true)
    }
    let index = resolved.index
    let indexGen = resolved.generation
    let normalized = NormalModeDispatcher.normalizedSearchText(token)
    let limit = max(commandBarSuggestionCount * 3, 30)
    if let complete = finder.bangCompletion, complete.epoch == epoch,
      complete.token == normalized
    {
      applyCandidateMatches(complete.matches)
      return finish(index.rows.count, complete.matches.count, true)
    }
    let listed = index.matches(
      normalizedToken: normalized, precedence: precedenceTable(), limit: limit)
    applyCandidateMatches(listed.matches)
    finish(index.rows.count, listed.matches.count, listed.final)
    guard !listed.final else { return }
    let generation = finder.indexGenerationCounter
    let precedence = precedenceTable()
    let ticket = finder.bangScoringTicket
    ticket.issue(generation)
    let activeIndices: [Int]?
    if let inc = finder.bangIncremental,
      inc.indexGen == indexGen,
      CandidateFinder.canReuseIncrementalCache(previousQuery: inc.token, nextQuery: normalized)
    {
      activeIndices = inc.matchedIndices
    } else {
      activeIndices = nil
    }
    finder.bangScoringQueue.async { [weak self] in
      guard ticket.isLatest(generation) else { return }
      let ranked = CandidateFinder.scoreAndRank(
        pool: index.rows,
        activeIndices: activeIndices,
        normalizedQuery: normalized,
        fuzzyScore: NormalModeDispatcher.fuzzyScorer(normalizedQuery: normalized),
        precedence: precedence,
        limit: limit,
        allowParallel: true)
      DispatchQueue.main.async {
        guard let self, ticket.isLatest(generation),
          self.finder.sessionGeneration == sessionGeneration,
          self.finder.candidatesEpoch == epoch
        else {
          return
        }
        self.finder.bangIncremental = (indexGen, normalized, ranked.matchedIndices)
        self.finder.bangCompletion = (epoch, normalized, ranked.display)
        self.scheduleCoalescedCandidateFinderRerender()
      }
    }
  }

  /// Return the resident AOT `BangCompletionIndex` when no session-local
  /// synthetic bang rows were injected into `finder.candidates`, else build a
  /// session-local index off-main.
  private func bangCompletionIndex(
    epoch: UInt64
  ) -> (index: BangCompletionIndex, generation: UInt64)? {
    let hasSessionBangs = finder.candidates.contains { $0.kind == CandidateFinder.bangKind }
    if !hasSessionBangs {
      let limit = max(commandBarSuggestionCount * 3, 30)
      let key = CandidateFinderSession.ResidentBangIndexKey(
        pluginVersion: pluginManager.hotSnapshotGeneration(),
        bangCatalogGeneration: wildcardBangCatalogGeneration(),
        userBangs: config.flashlight.bangs,
        limit: limit)
      if let resident = finder.residentBangIndex, resident.key == key {
        return (resident.index, resident.generation)
      }
      prewarmResidentBangIndex()
      if let stale = finder.residentBangIndex {
        return (stale.index, stale.generation)
      }
      // First cold `!` before AOT build lands: serve declared static bangs
      // immediately so the user never sees an empty flash.
      let immediate = BangCompletionIndex(
        candidates: CoreBangs.candidates
          + pluginManager.bangCandidates(in: sessionSelectorContext())
          + UserBangs.candidates(config.flashlight.bangs),
        precedence: precedenceTable(), limit: limit)
      return (immediate, 0)
    }
    let generation = finder.sessionGeneration
    if let built = finder.bangIndex, built.epoch == epoch,
      built.session == generation
    {
      return (built.index, epoch)
    }
    if let building = finder.bangIndexBuilding,
      building.epoch == epoch, building.session == generation
    {
      return finder.bangIndex.map { ($0.index, $0.epoch) }
    }
    finder.bangIndexBuilding = (epoch, generation)
    let candidates = finder.candidates
    let declared =
      CoreBangs.candidates
      + pluginManager.bangCandidates(in: sessionSelectorContext())
      + UserBangs.candidates(config.flashlight.bangs)
    let sessionWildcardBangs = pluginManager.filterWildcardBangRows(
      candidates.filter { $0.kind == CandidateFinder.bangKind },
      userBangs: config.flashlight.bangs)
    let precedence = precedenceTable()
    let limit = max(commandBarSuggestionCount * 3, 30)
    finder.preparationQueue.async { [weak self] in
      let index = BangCompletionIndex(
        candidates: declared + sessionWildcardBangs,
        precedence: precedence, limit: limit)
      DispatchQueue.main.async {
        guard let self,
          let building = self.finder.bangIndexBuilding,
          building.epoch == epoch, building.session == generation
        else { return }
        self.finder.bangIndexBuilding = nil
        guard self.finder.sessionGeneration == generation else { return }
        self.finder.bangIndex = (epoch, generation, index)
        self.scheduleCoalescedCandidateFinderRerender()
      }
    }
    return finder.bangIndex.map { ($0.index, $0.epoch) }
  }

  /// Build or return the pre-bucketed base-pool index (`byType`, `bySource`,
  /// `defaultPool`, `defaultEmptyTopK`) once per `basePoolEpoch` so switching
  /// scopes or rendering empty queries is O(1).
  private func basePoolBuckets(sortLimit: Int) -> CandidateFinderSession.BasePoolBuckets {
    if let existing = finder.basePoolBuckets, existing.baseEpoch == finder.basePoolEpoch {
      return existing
    }
    let precedence = precedenceTable()
    let types = sessionResourceTypesBySource()
    var defaultPool: [Candidate] = []
    defaultPool.reserveCapacity(finder.candidates.count)
    var byType: [String: [Candidate]] = [:]
    var bySource: [String: [Candidate]] = [:]
    for candidate in finder.candidates {
      guard candidate.kind != CandidateFinder.bangKind,
        candidate.kind != CandidateFinder.sourceKind,
        Self.candidateCanRenderInCommandBar(candidate)
      else { continue }
      let loweredSource =
        candidate.loweredSource.isEmpty
        ? candidate.source.lowercased() : candidate.loweredSource
      bySource[loweredSource, default: []].append(candidate)
      if let type = types[loweredSource] {
        byType[type, default: []].append(candidate)
      }
      if CandidateFinder.isDefaultFlashlightCandidate(candidate, precedence: precedence) {
        defaultPool.append(candidate)
      }
    }
    let hasHeavy = CandidateFinder.poolHasHeavyRows(defaultPool)
    let emptyTopK = CandidateFinder.sortedEmptyMatches(
      pool: defaultPool, precedence: precedence, limit: sortLimit)
    let buckets = CandidateFinderSession.BasePoolBuckets(
      baseEpoch: finder.basePoolEpoch,
      defaultPool: defaultPool,
      defaultHasHeavyRows: hasHeavy,
      defaultEmptyTopK: emptyTopK,
      byType: byType,
      bySource: bySource)
    finder.basePoolBuckets = buckets
    return buckets
  }

  /// O(1) scoped pool lookup combining pre-bucketed warm rows and any active
  /// live-query rows, with `hasHeavyRows` and `emptyTopK` cached once per
  /// `(candidatesEpoch, signature)`.
  private func filteredCandidatePoolEntry(
    scope: SourceScope?,
    sortLimit: Int
  ) -> CandidateFinderSession.PoolCacheEntry {
    let signature = scope?.signature ?? ""
    if let cached = finder.filteredPoolCache,
      cached.epoch == finder.candidatesEpoch,
      cached.signature == signature
    {
      return cached
    }
    let precedence = precedenceTable()
    let activeLive = finder.liveQuery.query
    let liveSourceIDs = activeLive.map { Set($0.sourceIDs) } ?? []
    let pool: [Candidate]
    let hasHeavy: Bool
    let emptyTopK: [CandidateMatch]

    if let scope {
      let buckets = basePoolBuckets(sortLimit: sortLimit)
      let warmSlice: [Candidate]
      switch scope {
      case .type(let type):
        warmSlice = buckets.byType[type] ?? []
      case .source(let source):
        warmSlice = buckets.bySource[source.lowercased()] ?? []
      }
      if liveSourceIDs.isEmpty {
        pool = warmSlice
      } else {
        let types = sessionResourceTypesBySource()
        let liveRows = finder.liveQuery.rows.filter { candidate in
          candidate.kind != CandidateFinder.bangKind
            && candidate.kind != CandidateFinder.sourceKind
            && Self.candidateCanRenderInCommandBar(candidate)
            && scope.matches(candidate, types: types)
        }
        if warmSlice.isEmpty {
          // Live-only scopes (`@files`, `@menus`, `@processes`, `@clipboard`,
          // `@windows`) skip touching `finder.candidates` completely: O(1).
          pool = liveRows
        } else {
          let nonOverlappingWarm = warmSlice.filter { !liveSourceIDs.contains($0.sourceID) }
          pool = nonOverlappingWarm + liveRows
        }
      }
      hasHeavy = CandidateFinder.poolHasHeavyRows(pool)
      emptyTopK = CandidateFinder.sortedEmptyMatches(
        pool: pool, precedence: precedence, limit: sortLimit)
    } else if liveSourceIDs.isEmpty {
      let buckets = basePoolBuckets(sortLimit: sortLimit)
      pool = buckets.defaultPool
      hasHeavy = buckets.defaultHasHeavyRows
      emptyTopK = buckets.defaultEmptyTopK
    } else {
      let buckets = basePoolBuckets(sortLimit: sortLimit)
      let liveRows = finder.liveQuery.rows.filter { candidate in
        candidate.kind != CandidateFinder.bangKind
          && candidate.kind != CandidateFinder.sourceKind
          && Self.candidateCanRenderInCommandBar(candidate)
          && CandidateFinder.isDefaultFlashlightCandidate(candidate, precedence: precedence)
      }
      pool = buckets.defaultPool.filter { !liveSourceIDs.contains($0.sourceID) } + liveRows
      hasHeavy = CandidateFinder.poolHasHeavyRows(pool)
      emptyTopK = CandidateFinder.sortedEmptyMatches(
        pool: pool, precedence: precedence, limit: sortLimit)
    }

    let entry = CandidateFinderSession.PoolCacheEntry(
      epoch: finder.candidatesEpoch,
      signature: signature,
      pool: pool,
      hasHeavyRows: hasHeavy,
      emptyTopK: emptyTopK)
    finder.filteredPoolCache = entry
    return entry
  }

  static func candidateCanRenderInCommandBar(_ candidate: Candidate) -> Bool {
    CandidateEmojiSupport.candidateCanRenderInCommandBar(candidate)
  }

  /// Session-cached pre-prepared `@<type>` completion rows.
  private func sessionSourceCompletionCandidates() -> [Candidate] {
    if !finder.sourceCompletionCandidates.isEmpty {
      return finder.sourceCompletionCandidates
    }
    let registered = registry?.registeredResourceTypeProviders() ?? []
    let prepared = CandidateFinder.prepare(
      CandidateFinder.sourceCompletionCandidates(registered: registered))
    finder.registeredTypes = registered.map(\.type)
    finder.sourceCompletionCandidates = prepared
    return prepared
  }

  /// Session-cached `ResourceTypeLabels` avoiding dictionary aggregation on
  /// every keystroke and arrow-key move.
  private func sessionResourceTypeLabels() -> ResourceTypeLabels {
    if let cached = finder.resourceTypeLabels { return cached }
    let labels = ResourceTypeLabels(types: sessionResourceTypesBySource())
    finder.resourceTypeLabels = labels
    return labels
  }

  func candidateFinderDisplayItems(windowSize: Int? = nil) -> [CandidateDisplayItem] {
    guard !finder.matches.isEmpty else { return [] }
    let window = CandidateFinder.displayWindow(
      count: finder.matches.count,
      selectedIndex: finder.selectedIndex,
      windowSize: windowSize ?? commandBarSuggestionCount)
    let labels = sessionResourceTypeLabels()
    let preparedHighlight =
      finder.currentQuery.isEmpty
      ? [] : NormalModeDispatcher.preparedHighlightQuery(finder.currentQuery)
    let defaultIcons = finder.defaultIconsBySource
    let internalSchemes = finder.navigationSchemes
    return finder.matches[window].enumerated().map { offset, match in
      let candidate = match.candidate
      let (title, detail) = labels.label(
        candidate,
        displayTitle: candidate.displayTitle.isEmpty
          ? candidateFinderDisplayTitle(candidate) : candidate.displayTitle)
      let loweredSource =
        candidate.loweredSource.isEmpty ? candidate.source.lowercased() : candidate.loweredSource
      return CandidateDisplayItem(
        title: title,
        detail: detail,
        highlightedRanges: preparedHighlight.isEmpty
          || candidate.kind == CandidateFinder.answerKind
          ? []
          : NormalModeDispatcher.fuzzyHighlightRanges(
            preparedQuery: preparedHighlight,
            candidate: title),
        isSelected: window.lowerBound + offset == finder.selectedIndex,
        icon: FlashlightIconCache.shared.icon(
          for: candidate,
          defaultIcon: defaultIcons[loweredSource],
          internalSchemes: internalSchemes,
          switcherIcon: { [weak self] pid in self?.windowLayoutManager.appIcon(for: pid) }))
    }
  }

  /// The pick's rows for `query`, as the list shows them.
  private func applyMenuMatches(query: String) {
    guard let menu = finder.menu else { return }
    finder.currentQuery = query.trimmingCharacters(in: .whitespaces)
    finder.matches = MenuChoice.matches(menu.candidates, query: query)
    finder.selectedIndex = 0
  }

  private func candidateFinderDisplayTitle(_ candidate: Candidate) -> String {
    CandidateFinder.displayTitle(candidate)
  }

  static func candidateFinderDisplayTitle(source: String, title: String) -> String {
    CandidateFinder.displayTitle(source: source, name: title)
  }

  /// Append a submitted command to the recall history (most-recent last),
  /// dropping a consecutive duplicate and bounding the size. Records every
  /// submission, success or not. Resets the recall cursor so the next up/down
  /// starts from the newest entry.
  func recordCommandLineHistory(_ rawInput: String) {
    // Persist so recall survives the next restart/reinstall.
    if commandLineHistory.record(rawInput) {
      commandHistoryStore?.save(commandLineHistory.entries)
    }
  }

  /// `variant` is a modified Return (Shift- or Option-Return); only the
  /// flashlight's clipboard rows read it.
  func submitCommandLine(_ rawInput: String, variant: CommandLineSubmitVariant? = nil) {
    // `#` output-capture modifier (`:#aws whoami`): strip it up front so all
    // downstream parsing sees a clean command line, and remember to route the
    // command's output onto the clipboard rather than just a toast.
    let (raw, captureOutput) =
      NormalModeDispatcher.commandLineClipboardModifier(rawInput)
    // Record the verb against the frecency store so the empty-`:`
    // completion list surfaces what the user actually runs. We record
    // before dispatch so even an unknown command (typo or
    // half-finished plugin install) still gets a frequency mark — the
    // user's intent is what matters; the cost of a bad mark is bounded
    // by the same decay all other frecency entries pay.
    recordCommandLineFrecency(rawInput: raw)
    recordCommandLineHistory(rawInput)
    if NormalModeDispatcher.commandLineCandidateQuery(raw) != nil {
      actOnSelectedCandidateFinderCandidate(submit: false, allowFinisher: true, variant: variant)
      return
    }
    // A row the user moved to is what Enter runs, whatever the text
    // resolves to. `applySelected…` clears the completion state before
    // recursing, so the recursive call resolves the inserted words.
    if finder.completions.selection.isChosen, applySelectedCommandLineCompletion() {
      return
    }
    // Otherwise the words resolve as the completion list showed them, and as
    // `flash` resolves the same words in a terminal: an exact command, an ex
    // command, or each word by its unique prefix. The list's highlighted
    // row, when there is one, is that same resolution.
    let words = NormalModeDispatcher.commandLineWords(raw)
    var invocation = CommandInvocation(
      words: words, workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path)
    invocation.capturesOutput = captureOutput
    let inventory = commandLineInventory()
    let resolution = NormalModeDispatcher.resolveCommandWords(words, inventory: inventory)
    switch resolution {
    case .empty:
      finishCommandLineInteraction(reason: "command_empty")
    case .incomplete, .ambiguous, .unknown:
      // Nothing runs. A highlighted row — the unique word an incomplete
      // line names (`:ta` inserts `tab `) — is applied; otherwise the list,
      // when there is one, stays up as the feedback: the candidates of an
      // ambiguous word, or the words the typed text resembles.
      let topLevelEmpty = finder.completions.isTopLevelEmpty
      if !topLevelEmpty, applySelectedCommandLineCompletion() {
        return
      }
      if !finder.completions.isEmpty, !topLevelEmpty {
        FlashLog.debug("[command] nothing to run for \(raw); the list shows the candidates")
        return
      }
      finishCommandLineInteraction(reason: "command_unknown")
      if !NormalModeDispatcher.commandLineBodyIsEmpty(raw) { warnUnsupportedCommand(raw) }
    case .commands, .plugin, .query, .open, .flashlight, .shell, .normalKeys:
      finishCommandLineInteraction(reason: "command_submit")
      // What `@:` runs again, and what a recording keeps for the `:`.
      macros.noteCommandLine(rawInput)
      performResolution(
        resolution, invocation: invocation, inventory: inventory, surface: .commandLine
      ) { [weak self] result in
        self?.presentCommandLineResult(result, invocation: invocation)
      }
    }
  }

  private func applySelectedCommandLineCompletion() -> Bool {
    guard let completion = finder.completions.selected else { return false }
    let newBuffer = finder.completions.buffer(inserting: completion)
    switch completion.kind {
    case .acceptsArgs:
      refreshCommandLine(text: newBuffer, cursorIndex: newBuffer.count)
      return true
    case .terminal, .pluginSubcommand:
      clearCommandLineCompletionState()
      submitCommandLine(newBuffer)
      return true
    }
  }

  /// Insert the selected completion's **value** (`insertion`) into the
  /// command line without submitting — the `<tab>` half of the
  /// candidate contract. The visible `label` is purely cosmetic; what
  /// lands in the buffer is always the value. With no row highlighted (an
  /// ambiguous word), Tab takes the first, as vim's completion cycles from
  /// the top. Returns false when no completion list is active so the caller
  /// can fall back to selection movement (the candidate finder keeps its
  /// documented tab-to-cycle).
  func applySelectedCommandLineCompletionInPlace() -> Bool {
    guard !finder.completions.isEmpty else { return false }
    finder.completions.selection = finder.completions.selection.tabbed(
      count: finder.completions.matches.count)
    guard let completion = finder.completions.selected else { return false }
    let newBuffer = finder.completions.buffer(inserting: completion)
    refreshCommandLine(text: newBuffer, cursorIndex: newBuffer.count)
    return true
  }

  /// Single act-on-selection entry point for the flashlight surface.
  /// `<cr>` and `<tab>` call with `submit=false` (insert-first).
  /// Return passes `allowFinisher=true`, so source-owned finishers and
  /// exact primary-title matches can open. Tab passes `allowFinisher=false`
  /// but `submitFinalDestinations=true`, so location rows behave like an
  /// explicit Command-Return while partial/source rows still rewrite the
  /// buffer. `<cmd+cr>` calls with `submit=true`, the explicit force-submit
  /// path for real candidates.
  /// Synthetic source-filter rows are always insert-only. `variant` rides
  /// along to a clipboard row (Shift-Return: plain text, Option-Return: copy).
  func actOnSelectedCandidateFinderCandidate(
    submit: Bool,
    allowFinisher: Bool = true,
    submitFinalDestinations: Bool = false,
    variant: CommandLineSubmitVariant? = nil
  ) {
    let selectedIsSourceCompletion =
      finder.matches.indices.contains(finder.selectedIndex)
      && finder.matches[finder.selectedIndex].candidate.kind == CandidateFinder.sourceKind
    let bypassesInitialBarrier =
      CandidateFinder.parseBangState(activeCandidateFinderInputText()).map {
        $0.confirmed && bangBypassesInitialBarrier(token: $0.token)
      } ?? false
    let initialSnapshotPending =
      finder.initialBarrier != nil && !selectedIsSourceCompletion && !bypassesInitialBarrier
    let evaluationInFlight = finder.queryEvaluationInFlightGeneration
    if initialSnapshotPending || evaluationInFlight != nil {
      finder.submissionDeferral.deferAction(
        CandidateSubmissionDeferral.Action(
          submit: submit,
          allowFinisher: allowFinisher,
          submitFinalDestinations: submitFinalDestinations,
          variant: variant),
        sessionGeneration: finder.sessionGeneration,
        query: activeCandidateFinderInputText(),
        evaluationGeneration: initialSnapshotPending ? nil : evaluationInFlight)
      FlashLog.trace(
        "[flashlight] action_deferred session=\(finder.sessionGeneration) "
          + "query_generation=\(evaluationInFlight.map(String.init) ?? "initial")")
      return
    }
    if let menu = finder.menu {
      // Answer first: the close that follows then finds no pick to cancel.
      guard
        let picked = MenuChoice.pick(
          matches: finder.matches, selectedIndex: finder.selectedIndex,
          query: finder.currentQuery)
      else { return }
      finder.menu = nil
      finishCommandLineInteraction(reason: "menu_pick")
      menu.complete(.success(picked))
      return
    }
    let typedBang = CandidateFinder.parseBang(finder.currentQuery)
    let isEmpty = finder.matches.isEmpty

    if isEmpty {
      if let typed = typedBang {
        // Tab (`!submit && !allowFinisher`) in confirmed bang-lock keeps the
        // prompt open so an accidental Tab never submits a half-written query.
        guard submit || allowFinisher else { return }
        submitTypedBang(typed: typed, variant: variant)
      } else {
        finishCommandLineInteraction(reason: "command_open_empty")
      }
      return
    }

    let candidate = finder.matches[
      min(finder.selectedIndex, finder.matches.count - 1)
    ]
    .candidate
    if candidate.kind == CandidateFinder.bangKind,
      let token = candidate.sourcePayload
    {
      let remainder = typedBang?.remainder ?? ""
      // Dispatch the search when force-submitted (`<cmd+cr>`) OR on plain `<cr>`
      // (allowFinisher) once a query is already typed — `!g paris weather`, or a
      // bang anywhere like `paris weather !g`, searches immediately. Only fall
      // back to canonicalizing `:flashlight !<token> ` when there's no query yet
      // (so "type `!g`, then the query" keeps working) or on `<tab>`.
      if submit || (allowFinisher && !remainder.isEmpty) {
        submitTypedBang(typed: (token: token, remainder: remainder), variant: variant)
        return
      }
      let buffer = ":flashlight !\(token) "
      refreshCommandLine(text: buffer, cursorIndex: buffer.count)
      return
    }
    if candidate.kind == CandidateFinder.sourceKind,
      let source = candidate.sourcePayload
    {
      // Source-completion row. Rewrite the in-progress `@<partial>`
      // token in the buffer with the canonical `@<type> ` so the
      // existing source-filter parser applies it to the next refresh,
      // and the cursor sits ready for the query. Source rows are
      // synthetic completions, not resolvable candidates, so Return,
      // Tab, and Command-Return all stop at insertion.
      replaceInProgressAtSourceToken(with: source)
      return
    }
    if CandidateFinder.selectionSubmits(
      candidate,
      query: finder.currentQuery,
      submit: submit,
      allowFinisher: allowFinisher,
      submitFinalDestinations: submitFinalDestinations)
    {
      let insertionTargetPID = finder.invocationTargetPID
      finishCommandLineInteraction(reason: "command_open")
      openSourceItem(candidate, insertionTargetPID: insertionTargetPID, variant: variant)
      return
    }
    replaceCommandLineCandidateQuery(
      with: CandidateFinder.commandInsertionText(
        candidate, types: sessionResourceTypesBySource()))
  }

  /// Replay a held selection only when both asynchronous first-row boundaries
  /// have settled for the same session, exact query, and evaluator generation.
  /// A user edit, cancel, or superseding evaluation discards the action.
  private func replayDeferredCandidateSubmissionIfReady() {
    let resolution = finder.submissionDeferral.resolve(
      sessionGeneration: finder.sessionGeneration,
      query: activeCandidateFinderInputText(),
      currentEvaluationGeneration: finder.queryEvaluationGeneration,
      initialSnapshotPending: finder.initialBarrier != nil,
      evaluationInFlightGeneration: finder.queryEvaluationInFlightGeneration)
    switch resolution {
    case .none, .waiting:
      return
    case .discarded:
      FlashLog.trace(
        "[flashlight] deferred_action_discarded session=\(finder.sessionGeneration)")
    case .replay(let action):
      FlashLog.trace(
        "[flashlight] deferred_action_replay session=\(finder.sessionGeneration)")
      actOnSelectedCandidateFinderCandidate(
        submit: action.submit,
        allowFinisher: action.allowFinisher,
        submitFinalDestinations: action.submitFinalDestinations,
        variant: action.variant)
    }
  }

  /// Exact user-visible candidate query, before `@type`/bang parsing rewrites
  /// `finder.currentQuery` for scoring. Using this for deferral identity
  /// preserves initial-barrier submission for explicit selectors and makes any
  /// intervening edit invalidate the held action.
  private func activeCandidateFinderInputText() -> String {
    switch overlay.inputMode {
    case .commandLine:
      return NormalModeDispatcher.commandLineCandidateQuery(overlay.commandLineText)
        ?? finder.currentQuery
    default:
      return finder.currentQuery
    }
  }

  /// Rewrite the trailing `@<partial>` token inside the live command
  /// line with `@<type> ` and re-render. Called by Tab/CR/Cmd+CR on
  /// a source-completion row so the user sees the canonical filter
  /// appear without leaving the surface.
  private func replaceInProgressAtSourceToken(with source: String) {
    let command = overlay.commandLineText
    guard let query = NormalModeDispatcher.commandLineCandidateQuery(command),
      let completion = CandidateFinder.parseAtSourceCompletion(query)
    else { return }
    // Map the `query`-relative @ range into the absolute command buffer
    // (the prompt + verb prefix the user can't see in `query`).
    let prefixLen = command.count - query.count
    let queryStart = command.index(command.startIndex, offsetBy: prefixLen)
    let atOffset = query.distance(from: query.startIndex, to: completion.atRange.lowerBound)
    let endOffset = query.distance(from: query.startIndex, to: completion.atRange.upperBound)
    let absoluteStart = command.index(queryStart, offsetBy: atOffset)
    let absoluteEnd = command.index(queryStart, offsetBy: endOffset)
    let replacement = "@\(source) "
    let buffer = command.replacingCharacters(in: absoluteStart..<absoluteEnd, with: replacement)
    let newCursor =
      command.distance(from: command.startIndex, to: absoluteStart) + replacement.count
    refreshCommandLine(text: buffer, cursorIndex: newCursor)
  }

  /// Replace the live `:flashlight` query with the selected candidate's
  /// canonical insertion text while keeping the
  /// command verb intact. Return reaches this path for non-finishers;
  /// Tab reaches it for non-final destinations. Command-Return is the
  /// explicit submit.
  private func replaceCommandLineCandidateQuery(with insertion: String) {
    let command = overlay.commandLineText
    guard let query = NormalModeDispatcher.commandLineCandidateQuery(command) else { return }
    let prefixLen = command.count - query.count
    let queryStart = command.index(command.startIndex, offsetBy: prefixLen)
    let buffer = String(command[..<queryStart]) + insertion
    refreshCommandLine(text: buffer, cursorIndex: buffer.count)
  }

  /// `<cmd+cr>` in bang mode. Dispatches whatever the user typed via
  /// `PluginManager.invokeBang`, which checks explicit-token
  /// registrations first then falls back to the catch-all (so
  /// `!google rust` reaches searchproviders even though `google` isn't
  /// declared in any plugin's manifest). If a candidate row is
  /// selected AND its token equals the typed token, we still go
  /// through `invokeBang` — its lookup is the same — so this path
  /// is unified.
  private func submitTypedBang(
    typed: (token: String, remainder: String),
    variant: CommandLineSubmitVariant? = nil
  ) {
    // Any source-bound bang (core OR plugin) locks in and keeps the bar open
    // for that scope's selectable rows identically.
    if bangCandidateScope(token: typed.token) != nil {
      let buffer = ":flashlight !\(typed.token.lowercased()) \(typed.remainder)"
      refreshCommandLine(text: buffer, cursorIndex: buffer.count)
      return
    }
    let insertionTargetPID = finder.invocationTargetPID
    // The user's own bang, unless a plugin declares the token by name: it
    // then keeps its owner, as the loader told a bundled plugin's would.
    let context = pluginSelectorContext()
    if !pluginManager.declaresBang(token: typed.token, in: context),
      let bang = UserBangs.bang(token: typed.token, in: config.flashlight.bangs)
    {
      if let url = UserBangs.url(template: bang.url, query: typed.remainder) {
        FlashLog.debug("[normal] bang_user", fields: ["bang": typed.token.lowercased()])
        UserBangs.opener(url)
      } else {
        FlashLog.info("[normal] bang_user_unopenable", fields: ["bang": typed.token])
      }
      finishCommandLineInteraction(reason: "command_bang_submit")
      return
    }
    let dispatched = pluginManager.invokeBang(
      token: typed.token,
      query: typed.remainder,
      in: context,
      variant: variant,
      targetPID: insertionTargetPID
    ) { [weak self] result in
      guard result.ok, let self else { return }
      self.activateCommandTarget(result.targetPID, navigationURL: result.navigationURL)
      self.presentPluginResult(result)
    }
    if !dispatched {
      FlashLog.info("[normal] bang_unclaimed", fields: ["bang": typed.token])
    }
    finishCommandLineInteraction(reason: "command_bang_submit")
  }

  func finishCommandLineInteraction(reason: String) {
    // Drop the field editor explicitly so a cancel (Escape) closes the bar the
    // same way a submit does — a submit's app activation resigns our key window,
    // which the OS uses to tear the editor down; a cancel has no such trigger, so
    // without this the reused editor stayed associated and the next open showed
    // no caret.
    overlay.resignCommandTextFieldFocus()
    // The reducer pops the surface's recorded `restoreTo`; the resulting
    // base-mode entry effects tear down the command-line overlay.
    dispatchMode(.closeCommand(reason: reason))
  }

  func resetCommandLineState() {
    // Closed, or replaced by another open, without a pick.
    if let menu = finder.menu {
      finder.menu = nil
      menu.complete(.failure(.cancelled))
    }
    finder.invocationTargetPID = nil
    finder.selectorContext = nil
    overlay.commandLineText = ""
    overlay.commandLineCursorIndex = 0
    finder.scope = .all
    clearCandidateFinderState()
    clearCommandLineCompletionState()
    finder.commandLineInventory = nil
  }

  func clearCandidateFinderState() {
    cancelCandidateFinderSessionWork()
    finder.candidates = []
    finder.matches = []
    finder.selectedIndex = 0
    finder.followedRow = nil
    finder.currentQuery = ""
    finder.precedenceTable = .default
    finder.resourceTypesBySource = nil
    finder.resourceTypeLabels = nil
    finder.registeredTypes = []
    finder.sourceCompletionCandidates = []
    finder.defaultIconsBySource = [:]
    finder.navigationSchemes = FlashlightIconCache.defaultInternalNavigationSchemes
    finder.exclusiveQueryPrefixes = []
    finder.boundBangs = []
    finder.speculativePreloadedScopes.removeAll()
    finder.basePoolBuckets = nil
    finder.filteredPoolCache = nil
    finder.incrementalCache = nil
    finder.bangCompletion = nil
    finder.bangIndexBuilding = nil
  }

  /// A session that opens or closes owes nothing to a change that waited
  /// on the previous one.
  private func cancelWaitingLiveSourceChange() {
    guard !finder.liveChangeGate.waiting.isEmpty else { return }
    finder.liveChangeGate.cancelWaiting()
    liveSourceChangeDeadline.cancel()
  }

  func cancelCandidateFinderSessionWork() {
    // Bump the generation and cancel the UI deadline so in-flight plugin
    // replies cannot publish into a closed or superseded session.
    finder.sessionGeneration &+= 1
    finder.indexGenerationCounter &+= 1
    finder.bangScoringTicket.issue(finder.indexGenerationCounter)
    finder.liveQuery.cancel()
    cancelWaitingLiveSourceChange()
    invalidateCandidateQueryEvaluation()
    finder.resetInitialSnapshot()
    finder.submissionDeferral.cancel()
    finder.fetchedScopedSourceIDs.removeAll()
    finder.deferredScopedSnapshots.removeAll()
    finder.speculativePreloadedScopes.removeAll()
    finder.bangCompletion = nil
    finder.bangIndexBuilding = nil
  }

}

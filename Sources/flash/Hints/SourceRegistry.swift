import AppKit
import FlashCore
import FlashProviders
import Foundation

struct SourceDescriptor {
  let identifier: String
  let activationPolicy: FlashSourceActivationPolicy
  let make: () -> FlashSource
}

struct HintProviderPlan {
  /// Complete exclusive chain, ending at the first authoritative provider.
  let activationProviders: [FlashSource]
  /// Activation-time providers before prepared providers that cannot be
  /// represented by a prepared model.
  let uncachedProviders: [FlashSource]
  /// Continuous fallback providers safe to build and serve as one prepared model.
  let preparedProviders: [FlashSource]
  /// Activation-only providers positioned after prepared providers (e.g.
  /// `OCRHintSource` at priority 5). Never included in prepared models;
  /// consulted only during on-demand activations.
  let fallbackProviders: [FlashSource]
}

final class SourceRegistry {
  private let descriptors: [SourceDescriptor]
  private let isTerminalEmulator: (String) -> Bool
  private let runningApplicationsProvider: () -> [NSRunningApplication]
  private let pluginSourcesProvider: () -> [FlashSource]
  private let lock = NSLock()
  private var activeSourcesByID: [String: FlashSource] = [:]
  private var runningApplications: [NSRunningApplication] = []
  /// Bundle ids of `runningApplications`, resolved once per refresh so
  /// activation checks never touch `NSRunningApplication.bundleIdentifier`
  /// (a LaunchServices round trip on a cold instance) on a read path.
  private var runningBundleIDs: Set<String> = []
  private var runningApplicationsRefreshQueued = false
  /// The installed-app catalog's `ignored_apps` and `app_directories`.
  private var flashlight: Config.Flashlight

  init(
    descriptors: [SourceDescriptor]? = nil,
    flashlight: Config.Flashlight = .init(),
    isTerminalEmulator: @escaping (String) -> Bool = TerminalEmulators.contains,
    runningApplications: [NSRunningApplication]? = nil,
    runningApplicationsProvider: (() -> [NSRunningApplication])? = nil,
    pluginSourcesProvider: (() -> [FlashSource])? = nil,
    registersSource: RegisterFlashlightSource? = nil,
    windows: WindowListSource? = nil,
    ocrSource: OCRHintSource? = nil
  ) {
    let initialRunningApplications =
      runningApplications ?? runningApplicationsProvider?()
      ?? NSWorkspace.shared.runningApplications
    if let runningApplicationsProvider {
      self.runningApplicationsProvider = runningApplicationsProvider
    } else if runningApplications != nil {
      self.runningApplicationsProvider = { initialRunningApplications }
    } else {
      self.runningApplicationsProvider = { NSWorkspace.shared.runningApplications }
    }
    self.pluginSourcesProvider = pluginSourcesProvider ?? { [] }
    self.isTerminalEmulator = isTerminalEmulator
    self.flashlight = flashlight
    let builtIn =
      descriptors
      ?? [
        SourceDescriptor(identifier: "core.apps", activationPolicy: .always) {
          ApplicationSource(
            ignoredApps: flashlight.ignoredApps,
            appDirectories: flashlight.appDirectories)
        },
        SourceDescriptor(identifier: FileSearchSource.sourceID, activationPolicy: .always) {
          FileSearchSource()
        },
        SourceDescriptor(identifier: "accessibility", activationPolicy: .always) {
          AccessibilityProvider()
        },
      ]
    // Named Vim register rows (`clipboard.registers`), from the resident's `RegisterStore`.
    let clipboardSources: [SourceDescriptor] =
      registersSource.map { source in
        [
          SourceDescriptor(identifier: RegisterFlashlightSource.sourceID, activationPolicy: .always)
          {
            source
          }
        ]
      } ?? []
    // Every window the switcher knows, from the resident's catalog.
    let windowSources =
      windows.map { source in
        [
          SourceDescriptor(identifier: WindowListSource.sourceID, activationPolicy: .always) {
            source
          }
        ]
      } ?? []
    let ocrSources =
      ocrSource.map { source in
        [
          SourceDescriptor(
            identifier: OCRHintSource.sourceIdentifier, activationPolicy: .always
          ) {
            source
          }
        ]
      } ?? []
    self.descriptors = builtIn + ocrSources + clipboardSources + windowSources
    refreshRunningApplications(initialRunningApplications)
  }

  var ocrSource: OCRHintSource? {
    source(identifier: OCRHintSource.sourceIdentifier) as? OCRHintSource
  }

  func updateFlashlightConfig(_ flashlight: Config.Flashlight) {
    lock.lock()
    self.flashlight = flashlight
    let appSource = activeSourcesByID["core.apps"] as? ApplicationSource
    lock.unlock()
    appSource?.updateIgnoredApps(flashlight.ignoredApps)
    appSource?.updateAppDirectories(flashlight.appDirectories)
  }

  var sources: [FlashSource] {
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    return (builtIn + activePluginSources()).sorted { lhs, rhs in
      if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
      return lhs.identifier < rhs.identifier
    }
  }

  var environment: FlashSourceEnvironment {
    lock.lock()
    defer { lock.unlock() }
    return FlashSourceEnvironment(runningApplications: runningApplications)
  }

  /// Refresh the running-app set on `runningApplicationsQueue`. Event-driven
  /// (app launch / terminate / activation, config reload). Right after an
  /// activation every `NSRunningApplication` property read is a LaunchServices
  /// round trip, several milliseconds per enumeration, so it stays off main;
  /// requests arriving while one is queued share it.
  func scheduleRunningApplicationsRefresh() {
    lock.lock()
    let alreadyQueued = runningApplicationsRefreshQueued
    runningApplicationsRefreshQueued = true
    lock.unlock()
    guard !alreadyQueued else { return }
    Self.runningApplicationsQueue.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.runningApplicationsRefreshQueued = false
      self.lock.unlock()
      self.refreshRunningApplications()
    }
  }

  private static let runningApplicationsQueue = DispatchQueue(
    label: "flash.sources.running_apps", qos: .userInitiated)

  /// Refresh the running-app set from the workspace synchronously. Read paths
  /// use the cached set rather than re-enumerating the workspace per query.
  func refreshRunningApplications(_ applications: [NSRunningApplication]? = nil) {
    let applications = applications ?? runningApplicationsProvider()
    let bundleIDs = Set(applications.compactMap(\.bundleIdentifier))
    let activeIDs = Set(
      descriptors
        .filter { descriptor in
          Self.activationPolicyMatches(
            descriptor.activationPolicy,
            runningBundleIDs: bundleIDs,
            isTerminalEmulator: isTerminalEmulator)
        }
        .map(\.identifier))

    lock.lock()
    runningApplications = applications
    runningBundleIDs = bundleIDs
    for identifier in Array(activeSourcesByID.keys) where !activeIDs.contains(identifier) {
      activeSourcesByID.removeValue(forKey: identifier)
    }
    let missingDescriptors = descriptors.filter { descriptor in
      activeIDs.contains(descriptor.identifier) && activeSourcesByID[descriptor.identifier] == nil
    }
    let currentFlashlight = flashlight
    lock.unlock()

    guard !missingDescriptors.isEmpty else { return }

    // Construct sources and configure `ApplicationSource` outside `lock` so
    // `descriptor.make()` (kqueue `open` syscalls, internal locks) can neither
    // stall main-thread readers nor invert lock order with `SourceRegistry.lock`.
    var created: [(descriptor: SourceDescriptor, source: FlashSource)] = []
    created.reserveCapacity(missingDescriptors.count)
    for descriptor in missingDescriptors {
      let source = descriptor.make()
      if let appSource = source as? ApplicationSource {
        appSource.updateIgnoredApps(currentFlashlight.ignoredApps)
        appSource.updateAppDirectories(currentFlashlight.appDirectories)
      }
      created.append((descriptor, source))
    }

    var reconcileAppSources: [(ApplicationSource, Config.Flashlight)] = []
    lock.lock()
    let latestBundleIDs = runningBundleIDs
    let latestFlashlight = flashlight
    let flashlightChanged =
      latestFlashlight.ignoredApps != currentFlashlight.ignoredApps
      || latestFlashlight.appDirectories != currentFlashlight.appDirectories
    for (descriptor, source) in created {
      guard activeSourcesByID[descriptor.identifier] == nil,
        Self.activationPolicyMatches(
          descriptor.activationPolicy,
          runningBundleIDs: latestBundleIDs,
          isTerminalEmulator: isTerminalEmulator)
      else { continue }
      activeSourcesByID[descriptor.identifier] = source
      if flashlightChanged, let appSource = source as? ApplicationSource {
        reconcileAppSources.append((appSource, latestFlashlight))
      }
    }
    lock.unlock()

    for (appSource, updated) in reconcileAppSources {
      appSource.updateIgnoredApps(updated.ignoredApps)
      appSource.updateAppDirectories(updated.appDirectories)
    }
  }

  func chain(for context: AppContext) -> [FlashSource] {
    return
      sources
      .filter { $0.capabilities.contains(.jumpTargets) && $0.supports(context) }
      .sorted { lhs, rhs in
        let lhsPriority = lhs.priority(in: context)
        let rhsPriority = rhs.priority(in: context)
        if lhsPriority != rhsPriority { return lhsPriority > rhsPriority }
        return lhs.identifier < rhs.identifier
      }
  }

  /// Build the exclusive hint-provider plan for one focused context. Providers
  /// do not merge: the first non-empty result wins. A provider is followed by
  /// its lower-priority neighbor only when it explicitly declares that an empty
  /// result means "not applicable". This lets process-scoped providers such as
  /// tmux stay bundle-agnostic without swallowing AX hints in Firefox, Slack,
  /// or other unrelated apps.
  func hintProviderPlan(for context: AppContext) -> HintProviderPlan {
    var activationProviders: [FlashSource] = []
    for provider in chain(for: context) {
      if let previous = activationProviders.last,
        !previous.fallsBackOnEmptyDiscovery
      {
        break
      }
      activationProviders.append(provider)
    }

    guard
      let firstPreparedIndex = activationProviders.firstIndex(where: Self.canPrepareHints)
    else {
      return HintProviderPlan(
        activationProviders: activationProviders,
        uncachedProviders: activationProviders,
        preparedProviders: [],
        fallbackProviders: [])
    }

    var preparedProviders: [FlashSource] = []
    for provider in activationProviders[firstPreparedIndex...] {
      guard Self.canPrepareHints(provider) else { break }
      preparedProviders.append(provider)
    }
    let fallbackStart = firstPreparedIndex + preparedProviders.count
    return HintProviderPlan(
      activationProviders: activationProviders,
      uncachedProviders: Array(activationProviders[..<firstPreparedIndex]),
      preparedProviders: preparedProviders,
      fallbackProviders: Array(activationProviders[fallbackStart...]))
  }

  private static func canPrepareHints(_ source: FlashSource) -> Bool {
    source.readinessPolicy == .continuous && !source.resultsAreVolatile
  }

  func coreAppCandidates(scope: CandidateScope) -> [Candidate] {
    let env = environment
    guard let source = source(identifier: "core.apps") else { return [] }
    return CandidateFinder.prepare(source.candidates(in: env, scope: scope))
  }

  /// Candidates from in-process built-in sources for non-first-paint
  /// consumers. Flashlight first paint routes `core.apps` through
  /// `initialCandidateSnapshotSources()` so it can await only an already-running
  /// resident prewarm without performing activation-time I/O.
  func synchronousCandidates(scope: CandidateScope) -> [Candidate] {
    let env = environment
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    var raw: [Candidate] = []
    for source in builtIn where source.capabilities.contains(.candidates) {
      raw.append(contentsOf: source.candidates(in: env, scope: scope))
    }
    return CandidateFinder.prepare(raw)
  }

  /// Resolve one complete, ephemeral candidate snapshot synchronously.
  /// Built-in warm sources contribute their in-memory candidates; plugin
  /// warm catalogs are a host-owned store read (push-published, so nothing
  /// here waits on a plugin process).
  func snapshotCandidates(scope: CandidateScope) -> [Candidate] {
    var aggregate = synchronousCandidates(scope: scope)
    for source in activePluginSources() where source.capabilities.contains(.candidates) {
      aggregate.append(
        contentsOf: CandidateFinder.prepare(source.candidates(in: environment, scope: scope)))
    }
    return aggregate
  }

  /// Location-only variant for movement/mark resolution. Avoids pulling warm
  /// emoji, notes, contacts, and other non-navigational catalogs on every focus
  /// change.
  func locationSnapshotCandidates(scope: CandidateScope) -> [Candidate] {
    var aggregate = synchronousCandidates(scope: scope)
    for source in locationCandidateSources() {
      aggregate.append(
        contentsOf: CandidateFinder.prepare(source.candidates(in: environment, scope: scope)))
    }
    return aggregate
  }

  /// Plugin candidate sources that contribute navigable locations
  /// (`kind: .locations`) for movement-history and `app open --name=` resolution.
  /// Built-ins are excluded because callers gather them through their built-in path.
  func locationCandidateSources() -> [FlashSource] {
    return activePluginSources().filter { Self.isLocationCandidateSource($0) }
  }

  /// Warm (non-live) plugin candidate sources that contribute rows to bare
  /// (unscoped) flashlight results — every warm plugin except scoped-only
  /// catalogs (`emojis`, `searchproviders`), which stay lazy until `@<type>` or `!`.
  func defaultPoolCandidateSources() -> [FlashSource] {
    return activePluginSources().filter { Self.isDefaultPoolWarmCandidateSource($0) }
  }

  /// Every warm source whose complete snapshot must be frozen before the
  /// first flashlight publication: built-in warm sources (`core.apps`) and
  /// every warm plugin except scoped-only catalogs (`emojis`, `searchproviders`).
  /// `core.apps` may still be awaiting its resident-startup index and
  /// therefore participates in the same host deadline as plugins.
  func initialCandidateSnapshotSources() -> [FlashSource] {
    lock.lock()
    let builtIn = activeSourcesByID.values.filter(Self.isDefaultPoolWarmCandidateSource)
    lock.unlock()
    var byID: [String: FlashSource] = [:]
    for source in builtIn + defaultPoolCandidateSources() {
      byID[source.identifier] = source
    }
    return byID.values.sorted { $0.identifier < $1.identifier }
  }

  /// Warm candidate sources (built-in and plugin) kept out of the initial
  /// snapshot via `descriptor.defaultPool == false` (e.g. `@emojis` and bang
  /// catalogs like `searchproviders`), pulled lazily when scoped or when `!` is typed.
  func scopedOnlyCandidateSources(matching scope: SourceScope? = nil) -> [FlashSource] {
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    return (builtIn + activePluginSources()).filter { source in
      guard source.capabilities.contains(.candidates) else { return false }
      let scopedWarmDescriptors = source.candidateSourceDescriptors.filter {
        $0.live == nil && !$0.defaultPool
      }
      guard !scopedWarmDescriptors.isEmpty else { return false }
      return scope.map { scope in scopedWarmDescriptors.contains(where: scope.matches) } != false
    }
  }

  /// `per_scope` live sources (built-in and plugin) whose descriptors opt into
  /// bare (unscoped) flashlight's initial one-publish snapshot (`defaultPool == true`).
  /// Sources declaring `defaultPool: false` (e.g. `@menus`) or `live: .perQuery`
  /// (`@files` / Spotlight) stay behind their explicit scope or speculative
  /// preload so bare Flashlight opens stay instant.
  func defaultPoolLiveCandidateSources() -> [FlashSource] {
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    return (builtIn + activePluginSources()).filter { source in
      source.capabilities.contains(.candidates)
        && source.candidateSourceDescriptors.contains {
          $0.live == .perScope && $0.defaultPool
        }
    }
  }

  /// Sources (built-in and plugin) that serve live candidates and match the
  /// explicit scope filter.
  func liveCandidateSources(matching scope: SourceScope) -> [FlashSource] {
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    return (builtIn + activePluginSources()).filter { source in
      source.servesLiveCandidates
        && source.candidateSourceDescriptors.contains { descriptor in
          descriptor.live != nil && scope.matches(descriptor)
        }
    }
  }

  /// Exact declared live source names matching `scope` within `source`.
  static func matchingLiveSourceNames(
    in source: FlashSource, for scope: SourceScope
  ) -> [String] {
    source.candidateSourceDescriptors
      .filter { $0.live != nil && scope.matches($0) }
      .map(\.name)
  }

  /// True when any live descriptor matching `scope` across `sources` depends on
  /// query text (`per_query`). Evaluated per-descriptor so a plugin mixing
  /// `per_scope` and `per_query` sources only re-pulls on text edits for its
  /// `per_query` scope.
  static func liveScopeDependsOnText(
    _ scope: SourceScope, sources: [FlashSource]
  ) -> Bool {
    sources.contains { source in
      let matching = source.candidateSourceDescriptors.filter {
        $0.live != nil && scope.matches($0)
      }
      if matching.isEmpty { return source.liveCandidatesDependOnText }
      return matching.contains { $0.live == .perQuery }
    }
  }

  /// Declarative `CandidateSourceDescriptor` for a lowered source label.
  func descriptor(forSource name: String) -> CandidateSourceDescriptor? {
    let lowered = name.trimmed.lowercased()
    guard !lowered.isEmpty else { return nil }
    return registeredCandidateSourceDescriptors().first {
      $0.name.trimmed.lowercased() == lowered
    }
  }

  /// Declarative matching options (`preserve_emails`, `compact_digits`) for
  /// `scope` (or the union of default-pool sources when unscoped).
  func matchingOptions(for scope: SourceScope?) -> Set<CandidateMatchingOption> {
    var options: Set<CandidateMatchingOption> = []
    for descriptor in registeredCandidateSourceDescriptors() {
      if let scope {
        guard scope.matches(descriptor) else { continue }
      } else {
        guard descriptor.defaultPool else { continue }
      }
      options.formUnion(descriptor.matching)
    }
    return options
  }

  /// Every exclusive query-evaluation prefix declared by registered evaluators
  /// (e.g. `"="`), replacing hardcoded `"="` checks in the coordinator.
  func registeredQueryEvaluationPrefixes(
    for surface: QueryEvaluationSurface = .flashlight
  ) -> Set<String> {
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    var prefixes: Set<String> = []
    for source in builtIn + activePluginSources() {
      guard let evaluator = source as? FlashQueryEvaluator,
        evaluator.queryEvaluationSurfaces.contains(surface)
      else { continue }
      prefixes.formUnion(evaluator.queryEvaluationPrefixes)
    }
    return prefixes
  }

  /// Every registered internal navigation URL scheme across core and plugins.
  func registeredNavigationSchemes() -> Set<String> {
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    var schemes: Set<String> = ["flash", "window"]
    for source in builtIn + activePluginSources() {
      schemes.formUnion(source.navigationSchemes.map { $0.lowercased() })
    }
    return schemes
  }

  /// Map of lowered source name -> declarative `defaultIcon` across all sources.
  func defaultIconsBySource() -> [String: CandidateIcon] {
    var icons: [String: CandidateIcon] = [:]
    for descriptor in registeredCandidateSourceDescriptors() {
      if let icon = descriptor.defaultIcon {
        icons[descriptor.name.trimmed.lowercased()] = icon
      }
    }
    return icons
  }

  /// All active candidate sources (core and plugins) matching `scope` (or all
  /// active candidate sources when `scope == nil`).
  func allCandidateSources() -> [FlashSource] {
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    return (builtIn + activePluginSources()).filter { $0.capabilities.contains(.candidates) }
  }

  static func isLiveCandidateSource(_ source: FlashSource) -> Bool {
    source.servesLiveCandidates
  }

  /// Plugin adapters may stay resident while their owning applications are
  /// closed. Apply the same manifest activation policy as built-in descriptors
  /// before any snapshot or query so inactive browser plugins never join the
  /// flashlight fan-out.
  private func activePluginSources() -> [FlashSource] {
    lock.lock()
    let bundleIDs = runningBundleIDs
    lock.unlock()
    return pluginSourcesProvider().filter { source in
      Self.activationPolicyMatches(
        source.activationPolicy,
        runningBundleIDs: bundleIDs,
        isTerminalEmulator: isTerminalEmulator)
    }
  }

  private static func isLocationCandidateSource(_ source: FlashSource) -> Bool {
    source.capabilities.contains(.candidates)
      && source.candidateSourceDescriptors.contains { descriptor in
        descriptor.kind == .locations
      }
  }

  private static func isDefaultPoolWarmCandidateSource(_ source: FlashSource) -> Bool {
    guard source.capabilities.contains(.candidates) else { return false }
    let descriptors = source.candidateSourceDescriptors
    if descriptors.isEmpty { return !Self.isLiveCandidateSource(source) }
    return descriptors.contains { $0.live == nil && $0.defaultPool }
  }

  var snapshotEnvironment: FlashSourceEnvironment { environment }

  /// Evaluate one exact input against every plugin that registered for the
  /// requested surface. Results are ephemeral: the host returns at most once,
  /// after every evaluator settles or the fixed CPU-path budget expires, and
  /// ignores late replies. Callers own query generations and must discard a
  /// completion whose input is no longer current.
  func evaluateQuery(
    _ request: QueryEvaluationRequest,
    timeoutMs: Int = 50,
    completion: @escaping ([Candidate]) -> Void
  ) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.evaluateQuery(request, timeoutMs: timeoutMs, completion: completion)
      }
      return
    }
    guard !request.text.trimmed.isEmpty else {
      completion([])
      return
    }
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    let evaluators =
      (builtIn + activePluginSources())
      .compactMap { $0 as? FlashQueryEvaluator }
      .filter {
        guard $0.queryEvaluationSurfaces.contains(request.surface) else { return false }
        guard let exclusivePrefix = request.exclusivePrefix else { return true }
        return $0.queryEvaluationPrefixes.contains(exclusivePrefix)
      }
      .sorted { lhs, rhs in
        if lhs.queryEvaluationPriority != rhs.queryEvaluationPriority {
          return lhs.queryEvaluationPriority > rhs.queryEvaluationPriority
        }
        return lhs.queryEvaluatorIdentifier < rhs.queryEvaluatorIdentifier
      }
    guard !evaluators.isEmpty else {
      completion([])
      return
    }

    let env = environment
    var pending = evaluators.count
    var finished = false
    var results: [String: [Candidate]] = [:]
    var settled = Set<String>()
    var timeoutWorkItem: DispatchWorkItem?

    func finish(timedOut: Bool) {
      guard !finished else { return }
      finished = true
      timeoutWorkItem?.cancel()
      timeoutWorkItem = nil
      if timedOut, settled.count < evaluators.count {
        let missing =
          evaluators
          .map(\.queryEvaluatorIdentifier)
          .filter { !settled.contains($0) }
          .joined(separator: ",")
        FlashLog.warn(
          "[query] aggregate timeout_ms=\(max(1, timeoutMs)) pending=[\(missing)]")
      }
      let ordered = evaluators.flatMap {
        results[$0.queryEvaluatorIdentifier] ?? []
      }
      let prepared =
        ordered.contains(where: { $0.sortKey.isEmpty })
        ? CandidateFinder.prepare(ordered) : ordered
      completion(prepared)
    }

    let timeout = DispatchWorkItem {
      finish(timedOut: true)
    }
    timeoutWorkItem = timeout
    DispatchQueue.main.asyncAfter(
      deadline: .now() + .milliseconds(max(1, timeoutMs)), execute: timeout)

    func settle(_ evaluator: FlashQueryEvaluator, candidates: [Candidate]) {
      guard !finished else { return }
      let identifier = evaluator.queryEvaluatorIdentifier
      guard settled.insert(identifier).inserted else { return }
      results[identifier] = candidates
      pending -= 1
      if pending == 0 {
        finish(timedOut: false)
      }
    }

    for evaluator in evaluators {
      evaluator.evaluateQuery(request, in: env) { candidates in
        // PluginProcess already returns query responses on main. Avoid a
        // second main-queue hop: under a busy first-paint turn that extra hop
        // can land behind the aggregate deadline even though the plugin
        // completed in time. Non-plugin evaluators retain a queue-agnostic API.
        if Thread.isMainThread {
          settle(evaluator, candidates: candidates)
        } else {
          DispatchQueue.main.async {
            settle(evaluator, candidates: candidates)
          }
        }
      }
    }
  }

  /// The resource types `@` completes to, alphabetically, each with its
  /// providers (`ResourceTypes.provider`) by source name: the completion's
  /// detail.
  func registeredResourceTypeProviders() -> [(type: String, providers: [String])] {
    var providers: [String: [String]] = [:]
    for descriptor in registeredCandidateSourceDescriptors() where !descriptor.type.isEmpty {
      var list = providers[descriptor.type, default: []]
      if let provider = ResourceTypes.provider(of: descriptor.name, type: descriptor.type),
        !list.contains(provider)
      {
        list.append(provider)
      }
      providers[descriptor.type] = list
    }
    return providers.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
  }

  /// Every registered source's lowered name to its resource type: how a row,
  /// which carries its source's name, is matched against `@<type>`.
  func resourceTypesBySource() -> [String: String] {
    var seen = Set<String>()
    var types: [String: String] = [:]
    for source in sources where source.capabilities.contains(.candidates) {
      for descriptor in source.candidateSourceDescriptors {
        let key = descriptor.name.trimmed.lowercased()
        guard !key.isEmpty, seen.insert(key).inserted else { continue }
        if !descriptor.type.isEmpty {
          types[key] = descriptor.type
        }
      }
    }
    return types
  }

  func registeredCandidateSourceDescriptors() -> [CandidateSourceDescriptor] {
    var seen = Set<String>()
    var descriptors: [CandidateSourceDescriptor] = []
    for source in sources where source.capabilities.contains(.candidates) {
      for raw in source.candidateSourceDescriptors {
        var descriptor = raw
        descriptor.name = descriptor.name.trimmed
        let key = descriptor.name.lowercased()
        guard !descriptor.name.isEmpty, seen.insert(key).inserted else { continue }
        descriptors.append(descriptor)
      }
    }
    descriptors.sort { lhs, rhs in
      let left = lhs.name.lowercased()
      let right = rhs.name.lowercased()
      if left != right { return left < right }
      return lhs.name < rhs.name
    }
    return descriptors
  }

  /// Name resolution consults LaunchServices, the app folders on disk and
  /// every bundle's `Info.plist`, then prepares plugin catalogs, so it runs on
  /// `resolutionQueue`; the completion lands on main.
  func resolveCandidate(
    matching target: String,
    sourceID: String? = nil,
    precedence: CandidateFinder.PrecedenceTable? = nil,
    completion: @escaping (Candidate?) -> Void
  ) {
    Self.resolutionQueue.async {
      let table =
        precedence
        ?? CandidateFinder.PrecedenceTable(
          sources: self.registeredCandidateSourceDescriptors(), overrides: [:], aliveBonus: 10)
      let item = self.resolveCandidateOffMain(
        matching: target, sourceID: sourceID, precedence: table)
      DispatchQueue.main.async { completion(item) }
    }
  }

  private static let resolutionQueue = DispatchQueue(
    label: "flash.sources.resolve_name", qos: .userInitiated)

  private func resolveCandidateOffMain(
    matching target: String, sourceID: String?, precedence: CandidateFinder.PrecedenceTable
  ) -> Candidate? {
    let env = environment
    lock.lock()
    let builtIn = Array(activeSourcesByID.values)
    lock.unlock()
    let builtInSources = builtIn.filter { source in
      source.capabilities.contains(.appActivation)
        && (sourceID == nil || Self.source(source, owns: sourceID!))
    }
    // `app open --name=` means "activate application X". The app source resolves
    // names precisely (bundle id / exact running name / `<name>.app` lookup),
    // so consult it first — otherwise a higher-priority plugin shadows the app
    // with a loose substring match: e.g. a "[slack]" channel whose decorated
    // title contains the query. Skip rows with a host effect entirely so an
    // `app open` can never type or copy a row's text instead of switching.
    let ordered =
      builtInSources.filter { $0.identifier == "core.apps" }
      + builtInSources.filter { $0.identifier != "core.apps" }
    for source in ordered {
      guard let item = source.candidate(matching: target, in: env),
        item.effect == nil
      else { continue }
      return CandidateFinder.prepare(item)
    }

    // Plugin fallback: warm catalogs are a synchronous host-store read, ranked
    // with the flashlight's own scorer so `app open --name=<text>` lands on
    // the row the flashlight would list first for that text (exact tab or
    // window titles before partial hits, then source precedence), never on
    // whichever source happened to answer first with a substring.
    let plugins = activePluginSources().filter { source in
      source.capabilities.contains(.appActivation)
        && Self.isLocationCandidateSource(source)
        && (sourceID == nil || Self.source(source, owns: sourceID!))
    }
    var pool: [Candidate] = []
    for source in plugins {
      let prepared = CandidateFinder.prepare(source.candidates(in: env, scope: .all))
      pool.append(
        contentsOf: prepared.filter { candidate in
          candidate.isLocation && candidate.effect == nil
        })
    }
    guard !pool.isEmpty else { return nil }
    let normalizedQuery = NormalModeDispatcher.normalizedSearchText(target)
    guard !normalizedQuery.isEmpty else { return nil }
    let matches = CandidateFinder.scoreMatches(
      pool: pool,
      normalizedQuery: normalizedQuery,
      fuzzyScore: NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:),
      allowParallel: false)
    return CandidateFinder.sortedMatches(matches, precedence: precedence, limit: 1).first?
      .candidate
  }

  func candidate(forProcessID pid: pid_t) -> Candidate? {
    let env = environment
    for source in sources {
      if let item = source.candidate(forProcessID: pid, in: env) {
        return item.sortKey.isEmpty ? CandidateFinder.prepare(item) : item
      }
    }
    return nil
  }

  func currentLocation(in context: AppContext, candidates: [Candidate]) -> Candidate? {
    let locationCandidates =
      candidates
      .filter { $0.isLocation && $0.kind != CandidateFinder.sourceKind }
    let samePID = locationCandidates.filter { $0.pid == context.processID }
    let selected = samePID.filter(\.isCurrentLocation)
    if selected.count == 1 {
      return selected[0]
    }
    // Zero or one same-process locations are already unambiguous. Do not ask
    // the Accessibility source for a document URL: its native-app fallback may
    // walk up to 2,000 AX nodes, and cannot change which candidate wins here.
    if samePID.isEmpty {
      return candidate(forProcessID: context.processID)
    }
    if samePID.count == 1 {
      return samePID[0]
    }
    if let documentURL = documentURL(in: context),
      let current = location(in: samePID, matchingURLString: documentURL)
    {
      return current
    }
    if let app = samePID.first(where: { $0.kind == .app }) {
      return app
    }
    return candidate(forProcessID: context.processID)
  }

  /// Resolve `item` through its owning source (core, native plugin, or wire
  /// plugin) with full confirmation, submit variant, and target-process context.
  func resolveCandidate(
    _ item: Candidate,
    request: CandidateResolutionRequest,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    let env = environment
    guard let source = source(identifier: item.sourceID) else {
      DispatchQueue.main.async { completion(.unresolved) }
      return
    }
    source.resolveCandidate(item, request: request, in: env, completion: completion)
  }

  /// `confirmed`: the user answered the row's `confirm` first.
  func resolveCandidate(
    _ item: Candidate,
    confirmed: Bool = false,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    resolveCandidate(
      item, request: CandidateResolutionRequest(confirmed: confirmed), completion: completion)
  }

  /// Dispatch an in-place row action (`⌘P` pin toggle, etc.) to `item`'s owning
  /// source without hardcoding any source identifier in the overlay.
  func performRowAction(
    _ action: CandidateRowAction,
    on item: Candidate
  ) -> CandidateRowActionResult {
    let env = environment
    guard let source = source(identifier: item.sourceID) else { return .unhandled }
    return source.performRowAction(action, on: item, in: env)
  }

  func documentURL(in context: AppContext) -> String? {
    for source in chain(for: context)
    where source.capabilities.contains(.documentURL) {
      if let url = source.documentURL(in: context) {
        return url
      }
    }
    return nil
  }

  /// Dispatch `command` through the source chain. The first registered
  /// source whose ``FlashSource/commands`` declares its name and that
  /// supports the focused app gets to handle it; on `.unhandled` the next
  /// source runs; on `.performed` or `.failed` the chain stops and the
  /// result is reported.
  func perform(
    _ command: SourceCommand,
    in context: AppContext,
    completion: @escaping (SourceCommandResult) -> Void
  ) {
    performSourceCommand(command, context: context, completion: completion) { source, env, done in
      source.perform(command, in: context, environment: env, completion: done)
    }
  }

  func canRestoreNavigation(to url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
    return sources.contains { source in
      source.capabilities.contains(.navigationRoutes)
        && source.navigationSchemes.contains(scheme)
    }
  }

  func restoreNavigation(
    to url: URL,
    completion: @escaping (SourceCommandResult) -> Void
  ) {
    guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
      DispatchQueue.main.async { completion(.unhandled) }
      return
    }
    let env = environment
    let sourceSnapshot = sources.filter { source in
      source.capabilities.contains(.navigationRoutes)
        && source.navigationSchemes.contains(scheme)
    }
    guard !sourceSnapshot.isEmpty else {
      FlashLog.debug("[navigation] no route handler scheme=\(scheme)")
      DispatchQueue.main.async { completion(.unhandled) }
      return
    }

    func attempt(_ index: Int) {
      guard index < sourceSnapshot.count else {
        DispatchQueue.main.async { completion(.unhandled) }
        return
      }
      let source = sourceSnapshot[index]
      source.restoreNavigation(to: url, environment: env) { result in
        FlashLog.trace(
          "[navigation] source=\(source.identifier) scheme=\(scheme) disposition=\(result.disposition)"
        )
        switch result.disposition {
        case .performed, .failed:
          completion(result)
        case .unhandled:
          attempt(index + 1)
        }
      }
    }

    attempt(0)
  }

  func source(identifier: String) -> FlashSource? {
    lock.lock()
    if let builtIn = activeSourcesByID[identifier] {
      lock.unlock()
      return builtIn
    }
    lock.unlock()
    let pluginSources = activePluginSources()
    if let exact = pluginSources.first(where: { $0.identifier == identifier }) {
      return exact
    }
    return pluginSources.first { source in Self.source(source, owns: identifier) }
  }

  private static func source(_ source: FlashSource, owns identifier: String) -> Bool {
    source.identifier == identifier || identifier.hasPrefix(source.identifier + ".")
  }

  private func location(in candidates: [Candidate], matchingURLString raw: String) -> Candidate? {
    let normalized = Self.normalizedLocationURL(raw)
    guard !normalized.isEmpty else { return nil }
    return candidates.first { candidate in
      if let url = candidate.url, Self.normalizedLocationURL(url.absoluteString) == normalized {
        return true
      }
      if let navigationURL = candidate.navigationURL,
        Self.normalizedLocationURL(navigationURL.absoluteString) == normalized
      {
        return true
      }
      return false
    }
  }

  private static func normalizedLocationURL(_ raw: String) -> String {
    let trimmed = raw.trimmed
    guard !trimmed.isEmpty else { return "" }
    if let components = URLParsing.components(trimmed) {
      var normalized = components
      normalized.scheme = components.scheme?.lowercased()
      normalized.host = components.host?.lowercased()
      let rendered = normalized.string ?? trimmed
      if rendered.count > 1, rendered.hasSuffix("/") {
        return String(rendered.dropLast()).lowercased()
      }
      return rendered.lowercased()
    }
    return trimmed.lowercased()
  }

  private func performSourceCommand(
    _ command: SourceCommand,
    context: AppContext,
    completion: @escaping (SourceCommandResult) -> Void,
    action:
      @escaping (FlashSource, FlashSourceEnvironment, @escaping (SourceCommandResult) -> Void)
      -> Void
  ) {
    // Hot-path timing for source commands. Keep this summary compact even at
    // trace level: materializing a reason string for every excluded plugin was
    // measurable on each repeated normal-mode mapping.
    let startedNs = DispatchTime.now().uptimeNanoseconds
    // Sources complete on later main turns; each re-enters the interaction
    // that asked, so their lines and the caller's completion carry its id.
    let trace = Trace.current
    let env = environment
    let allSources = sources
    let sourceSnapshot = Self.commandChain(allSources, name: command.name, context: context)
    guard !sourceSnapshot.isEmpty else {
      FlashLog.trace(
        "[source] command=\(command) considered=\(allSources.count) "
          + "passing=0 unhandled "
          + "bundle=\(context.bundleIdentifier)")
      DispatchQueue.main.async { Trace.run(in: trace) { completion(.unhandled) } }
      return
    }
    FlashLog.trace(
      "[source] command=\(command) "
        + "considered=\(allSources.count) passing=\(sourceSnapshot.count) "
        + "chain=[\(sourceSnapshot.map(\.identifier).joined(separator: ","))]")

    func finish(_ result: SourceCommandResult, handledBy: String) {
      FlashLog.trace(
        "[source] command=\(command) handled_by=\(handledBy) "
          + "total_ms=\(Self.elapsedMs(since: startedNs)) disposition=\(result.disposition)"
          + (result.failureReason.map { " reason=\($0)" } ?? ""))
      completion(result.attributed(to: handledBy))
    }

    func attempt(_ index: Int) {
      guard index < sourceSnapshot.count else {
        finish(.unhandled, handledBy: "none")
        return
      }
      let source = sourceSnapshot[index]
      let attemptNs = DispatchTime.now().uptimeNanoseconds
      action(source, env) { result in
        Trace.run(in: trace) {
          FlashLog.trace(
            "[source] source=\(source.identifier) ms=\(Self.elapsedMs(since: attemptNs)) "
              + "disposition=\(result.disposition)")
          switch result.disposition {
          case .performed, .failed:
            // `.failed` also stops the chain: the source claimed the command
            // for this context, so a lower-priority source must not re-run
            // it (and the caller must not keystroke-fallback).
            finish(result, handledBy: source.identifier)
          case .unhandled:
            attempt(index + 1)
          }
        }
      }
    }
    attempt(0)
  }

  /// The sources that get to try the command `name` in `context`, in
  /// dispatch order: highest contextual priority first, then by identifier.
  static func commandChain(
    _ sources: [FlashSource], name: CommandName, context: AppContext
  ) -> [FlashSource] {
    sources
      .filter { $0.commands.contains(name) && $0.supports(context) }
      .sorted { lhs, rhs in
        let lhsPriority = lhs.priority(in: context)
        let rhsPriority = rhs.priority(in: context)
        if lhsPriority != rhsPriority { return lhsPriority > rhsPriority }
        return lhs.identifier < rhs.identifier
      }
  }

  /// The identifiers of the sources that would get first try at the command
  /// `name` in `context`, in order; a read for diagnostics that performs
  /// nothing.
  func claimants(of name: CommandName, in context: AppContext) -> [String] {
    Self.commandChain(sources, name: name, context: context).map(\.identifier)
  }

  private static func elapsedMs(since startNs: UInt64) -> Int {
    Int((DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000)
  }

  private static func activationPolicyMatches(
    _ policy: FlashSourceActivationPolicy,
    runningBundleIDs: Set<String>,
    isTerminalEmulator: (String) -> Bool
  ) -> Bool {
    switch policy {
    case .always:
      return true
    case .bundleIDs(let bundleIDs):
      return !bundleIDs.isDisjoint(with: runningBundleIDs)
    case .terminalBundles:
      return runningBundleIDs.contains(where: isTerminalEmulator)
    }
  }
}

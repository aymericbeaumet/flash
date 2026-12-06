import AppKit
import FlashCore
import XCTest

@testable import flash

final class FlashlightParityAndPreloadTests: XCTestCase {
  // MARK: - Helpers

  /// Lightweight `ManagedPlugin` mock for exercising `PluginFlashSource`
  /// speculative prewarming, coalescing, TCC gating, `immediateCandidates`,
  /// and `perform(.resolve)` parity without spawning a child process.
  private final class MockManagedPlugin: ManagedPlugin, @unchecked Sendable {
    let identifier: String
    let manifest: PluginManifest
    let origin: PluginOrigin = .official
    let settings: [String: PluginConfigValue] = [:]
    let requiredAppItemKinds: [HostAppItemKind]
    var onStatusChanged: (() -> Void)?
    var onLiveSourceChanged: ((String) -> Void)?

    var immediateRowsBySource: [String: [Candidate]] = [:]
    var immediateCandidatesAreAuthoritative: Bool = false

    private(set) var searchCalls: [(source: String, query: String, scoped: Bool)] = []
    private(set) var performRequests: [ProtocolV1.PerformParams] = []
    private var pendingSearchCompletions: [([Candidate]) -> Void] = []
    var autoAnswerRows: [Candidate]?

    init(
      id: String = "mock",
      manifest: PluginManifest,
      requiredAppItemKinds: [HostAppItemKind] = []
    ) {
      self.identifier = id
      self.manifest = manifest
      self.requiredAppItemKinds = requiredAppItemKinds
    }

    func completeNextSearch(with rows: [Candidate]) {
      precondition(!pendingSearchCompletions.isEmpty, "no pending search to complete")
      let completion = pendingSearchCompletions.removeFirst()
      completion(rows)
    }

    func listens(to name: String) -> Bool { false }
    func start() {}
    func stopAndWait(reason: String) {}
    func reload(reason: String) {}
    func setStatusObserved(_ observed: Bool) {}
    func setObservedStatusSegments(_ observed: Set<String>) {}
    func sendEvent(_ event: PluginEvent) {}
    func statusSnapshot() -> PluginStatus {
      PluginStatus(
        id: identifier, name: manifest.name, version: manifest.version,
        description: manifest.description, origin: origin.label, root: "",
        state: "running",
        activation: manifest.activation.rawValue, pid: nil, startedAtUnixMs: nil,
        sourceCount: manifest.sources.count, commandCount: manifest.pluginCommands.count,
        restartCount: 0, lastError: nil, lastLog: nil, cpuTimeMs: nil, memoryBytes: nil,
        onlyBundleIDs: manifest.onlyBundleIDs, priority: manifest.priority,
        commands: manifest.pluginCommands, statusSegments: [:])
    }
    func statusBarInfo() -> PluginStatusBarInfo {
      PluginStatusBarInfo(
        id: identifier, state: "running",
        hasError: false, statusSegments: [:])
    }
    func perform(
      _ request: ProtocolV1.PerformParams,
      timeoutMs: Int?,
      completion: @escaping (PluginPerformOutcome) -> Void
    ) {
      _ = timeoutMs
      performRequests.append(request)
      completion(.performed(pid: nil, navigationURL: nil, message: "ok", alert: nil))
    }
    func perform(
      kind: String,
      params: [String: Any],
      confirmed: Bool,
      timeoutMs: Int?,
      completion: @escaping (PluginPerformOutcome) -> Void
    ) {
      _ = (kind, params, confirmed, timeoutMs)
      completion(.unhandled)
    }
    func search(
      source: String,
      query: String,
      scoped: Bool,
      completion: @escaping ([Candidate]) -> Void
    ) {
      searchCalls.append((source: source, query: query, scoped: scoped))
      if let rows = autoAnswerRows {
        completion(rows)
      } else {
        pendingSearchCompletions.append(completion)
      }
    }
    func immediateCandidates(for source: String) -> [Candidate]? {
      immediateRowsBySource[source]
    }
    func evaluate(
      _ request: QueryEvaluationRequest,
      completion: @escaping ([Candidate]) -> Void
    ) {
      _ = request
      completion([])
    }
    func discoverTargets(context: AppContext, timeout: TimeInterval, resolveAtCommit: Bool)
      -> [JumpTarget]
    {
      _ = (context, timeout, resolveAtCommit)
      return []
    }
    func discoverTargets(
      context: AppContext,
      timeout: TimeInterval,
      resolveAtCommit: Bool,
      completion: @escaping ([JumpTarget]) -> Void
    ) {
      _ = (context, timeout, resolveAtCommit)
      completion([])
    }
    func textGrid(context: AppContext, completion: @escaping (PluginTextGrid?) -> Void) {
      _ = context
      completion(nil)
    }
  }

  private static func repoRoot() -> URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // Flashlight
      .deletingLastPathComponent()  // FlashTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // repo root
  }

  private func waitUntil(
    _ description: String, timeout: TimeInterval = 5, condition: @escaping () -> Bool
  ) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
      RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    XCTAssertTrue(condition(), "timed out waiting for: \(description)")
  }

  // MARK: - JIT Speculative Preloading (`SpeculativePreloadResolver`)

  func testSpeculativePreloadTriggersOneCharAwayAndUniquePrefixForBangs() {
    let boundBangs: [(token: String, scope: SourceScope)] = [
      (token: "f", scope: .type("files")),
      (token: "clip", scope: .type("clipboard")),
      (token: "pkill", scope: .source("processes.processes")),
      (token: "kill", scope: .source("processes.processes")),
      (token: "fh", scope: .source("firefox.history")),
      (token: "fb", scope: .source("firefox.bookmarks")),
      (token: "ch", scope: .source("chrome.history")),
      (token: "cb", scope: .source("chrome.bookmarks")),
    ]

    // 1 char away from `!pkill` -> preloads immediately before the second `l` and space.
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: nil, bangCompletionToken: "pkil",
        registeredTypes: [], boundBangs: boundBangs),
      [.source("processes.processes")])

    // Unique 2+ char prefix `!pk` -> preloads `!pkill` even earlier.
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: nil, bangCompletionToken: "pk",
        registeredTypes: [], boundBangs: boundBangs),
      [.source("processes.processes")])

    // Single `!p` does NOT trigger prematurely (ordinary bangs like `!python` start with `p`).
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: nil, bangCompletionToken: "p",
        registeredTypes: [], boundBangs: boundBangs),
      [])

    // `!kil` (1 char away from `!kill`) and `!cli` (1 char away from `!clip`).
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: nil, bangCompletionToken: "kil",
        registeredTypes: [], boundBangs: boundBangs),
      [.source("processes.processes")])
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: nil, bangCompletionToken: "cli",
        registeredTypes: [], boundBangs: boundBangs),
      [.type("clipboard")])

    // Exact 1-char `!f` preloads `@files` only — NOT `!fh`/`!fb`!
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: nil, bangCompletionToken: "f",
        registeredTypes: [], boundBangs: boundBangs),
      [.type("files")])

    // `!fh` preloads Firefox history.
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: nil, bangCompletionToken: "fh",
        registeredTypes: [], boundBangs: boundBangs),
      [.source("firefox.history")])
  }

  func testSpeculativePreloadTriggersOneCharAwayAndUniquePrefixForTypes() {
    let types = [
      "apps", "bangs", "bookmarks", "clipboard", "contacts", "emojis",
      "files", "history", "menus", "notes", "processes", "reminders", "tabs", "windows",
    ]

    // Unique 1-char prefixes trigger immediately.
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: "m", bangCompletionToken: nil,
        registeredTypes: types, boundBangs: []),
      [.type("menus")])
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: "menu", bangCompletionToken: nil,
        registeredTypes: types, boundBangs: []),
      [.type("menus")])
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: "p", bangCompletionToken: nil,
        registeredTypes: types, boundBangs: []),
      [.type("processes")])
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: "f", bangCompletionToken: nil,
        registeredTypes: types, boundBangs: []),
      [.type("files")])

    // Ambiguous `@b` (`bangs` vs `bookmarks`) waits until unambiguous or 1 char away.
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: "b", bangCompletionToken: nil,
        registeredTypes: types, boundBangs: []),
      [])
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: "bang", bangCompletionToken: nil,
        registeredTypes: types, boundBangs: []),
      [.type("bangs")])
    XCTAssertEqual(
      SpeculativePreloadResolver.scopesToPreload(
        sourceCompletionToken: "bo", bangCompletionToken: nil,
        registeredTypes: types, boundBangs: []),
      [.type("bookmarks")])
  }

  // MARK: - Speculative Prewarm Coalescing, One-Shot Handoff & TCC Safety

  func testPluginFlashSourceSpeculativePrewarmCoalescesWithConfirmedQueryAndIsOneShot() {
    let manifest = PluginManifest(
      id: "processes", name: "Processes", version: "0.1.0", description: "test",
      bangs: [
        PluginBangRegistration(token: "pkill", description: "Kill", source: "processes.processes")
      ],
      sources: [
        CandidateSourceDescriptor(
          name: "processes.processes", type: "processes", priority: .normal, live: .perScope)
      ])
    let plugin = MockManagedPlugin(id: "processes", manifest: manifest)
    let store = PluginCatalogStore()
    let source = PluginFlashSource(plugin: plugin, store: store)
    let env = FlashSourceEnvironment(runningApplications: [])
    let rowV1 = CandidateFinder.prepare(
      Candidate(
        kind: .plugin("process"), sourceID: "plugin:processes", source: "processes.processes",
        title: "node", subtitle: "pid 101"))
    let rowV2 = CandidateFinder.prepare(
      Candidate(
        kind: .plugin("process"), sourceID: "plugin:processes", source: "processes.processes",
        title: "python", subtitle: "pid 202"))

    // Case A: prewarm completes BEFORE user presses Space -> 0 ms hit, 1 total search, one-shot!
    source.prewarm(sources: ["processes.processes"], in: env, scope: .all)
    XCTAssertEqual(plugin.searchCalls.count, 1)
    XCTAssertEqual(plugin.searchCalls.first?.scoped, true)
    plugin.completeNextSearch(with: [rowV1])

    var deliveredA: [Candidate] = []
    source.liveCandidates(
      matching: "", sources: ["processes.processes"], in: env, scope: .all,
      explicitlyScoped: true
    ) { deliveredA = $0 }
    XCTAssertEqual(deliveredA.map(\.title), ["node"], "hit warm speculative cache synchronously")
    XCTAssertEqual(plugin.searchCalls.count, 1, "no duplicate plugin search on confirmed Space")

    // Second explicit query after consuming the one-shot cache reads fresh rows!
    var deliveredFresh: [Candidate] = []
    source.liveCandidates(
      matching: "", sources: ["processes.processes"], in: env, scope: .all,
      explicitlyScoped: true
    ) { deliveredFresh = $0 }
    XCTAssertEqual(plugin.searchCalls.count, 2, "subsequent explicit query refreshes live data")
    plugin.completeNextSearch(with: [rowV2])
    XCTAssertEqual(deliveredFresh.map(\.title), ["python"])

    // Case B: prewarm is STILL IN FLIGHT when user presses Space -> coalesces into 1 search!
    source.prewarm(sources: ["processes.processes"], in: env, scope: .all)
    XCTAssertEqual(plugin.searchCalls.count, 3)
    var deliveredB: [Candidate] = []
    source.liveCandidates(
      matching: "", sources: ["processes.processes"], in: env, scope: .all,
      explicitlyScoped: true
    ) { deliveredB = $0 }
    XCTAssertEqual(plugin.searchCalls.count, 3, "coalesced onto in-flight prewarm")
    XCTAssertTrue(deliveredB.isEmpty)

    plugin.completeNextSearch(with: [rowV1])
    XCTAssertEqual(deliveredB.map(\.title), ["node"])

    // Coalesced consumption must also be one-shot (never stashes stale rows for the next open).
    source.liveCandidates(
      matching: "", sources: ["processes.processes"], in: env, scope: .all,
      explicitlyScoped: true
    ) { _ in }
    XCTAssertEqual(plugin.searchCalls.count, 4)
    plugin.completeNextSearch(with: [])
  }

  func testSpeculativePrewarmNeverTriggersWhenTCCAccessNotGranted() {
    let manifest = PluginManifest(
      id: "notes", name: "Notes", version: "0.1.0", description: "test",
      sources: [
        CandidateSourceDescriptor(
          name: "notes.notes", type: "notes", priority: .normal, live: .perScope)
      ])
    let plugin = MockManagedPlugin(
      id: "notes", manifest: manifest, requiredAppItemKinds: [.notes])
    plugin.autoAnswerRows = []
    let store = PluginCatalogStore()
    var accessChecks = 0
    let source = PluginFlashSource(
      plugin: plugin, store: store,
      hasGrantedAppItemsAccess: { _, done in
        accessChecks += 1
        done(false)
      })
    let env = FlashSourceEnvironment(runningApplications: [])

    source.prewarm(sources: ["notes.notes"], in: env, scope: .all)
    XCTAssertEqual(accessChecks, 1)
    XCTAssertEqual(
      plugin.searchCalls.count, 0,
      "speculative prewarm must never fire search or prompt macOS when TCC access is ungranted")
  }

  /// End-to-end through the real `AppDelegate` + `PluginManager` + `NativeMenusPlugin`:
  /// typing `@men` triggers a single AX menu walk BEFORE `@menus `, and confirming
  /// `@menus ` consumes the prewarmed snapshot with ZERO additional AX walks.
  func testCoordinatorPreloadsMenusBeforeSpaceAndReusesWithoutDuplicateWalk() {
    let fixture = MenuBarFixture()
    fixture.set(fixture.bar, "AXMenuBar", nil, enabled: nil, [900_001])
    fixture.set(900_001, "AXMenuBarItem", "File", [900_010])
    fixture.set(900_010, "AXMenu", nil, [900_011])
    fixture.set(900_011, "AXMenuItem", "Export PDF…")

    var config = Config()
    config.plugins.enabled = ["menus"]
    config.plugins.watchingEnabled = false

    let delegate = AppDelegate()
    delegate.config = config
    delegate.pluginManager.hostRPC.axBroker = fixture.broker()
    delegate.pluginManager.start(config: config)
    defer { delegate.pluginManager.stop() }
    waitUntil("menus plugin loaded") {
      delegate.pluginManager.pluginStatuses().contains { $0.id == "menus" }
    }

    delegate.registry = SourceRegistry(
      descriptors: [],
      runningApplications: [],
      pluginSourcesProvider: { delegate.pluginManager.sources })
    delegate.overlay = OverlayPanel()
    delegate.overlay.coordinator = delegate
    defer { delegate.overlay.hide() }
    delegate.finder.publishInitialSnapshot()

    // Typing `@men` (before `us `) already fires one speculative AX menu walk (4 nodes).
    delegate.refreshCommandLine(text: "flashlight @men")
    waitUntil("speculative @men prewarm completed all 4 nodes") { fixture.reads.count == 4 }
    let readsAfterPrewarm = fixture.reads.count
    XCTAssertEqual(readsAfterPrewarm, 4)

    // Give main queue a turn so PluginFlashSource caches the completed prewarm rows.
    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))

    // Confirming `@menus ` consumes the prewarmed snapshot with ZERO additional AX walks!
    delegate.refreshCommandLine(text: "flashlight @menus ")
    waitUntil("confirmed @menus displays prewarmed row") {
      delegate.finder.matches.contains { $0.candidate.title == "File › Export PDF…" }
    }
    XCTAssertEqual(
      fixture.reads.count, readsAfterPrewarm,
      "confirming @menus must reuse prewarmed snapshot with zero duplicate AX reads")
  }

  /// End-to-end through the real `AppDelegate` + `PluginManager` + `NativeProcessesPlugin`:
  /// typing `!pkil` (1 char away from `!pkill`) prewarms `processes.processes` BEFORE
  /// the second `l` and Space, and confirming `!pkill ` serves the prewarmed rows immediately.
  func testCoordinatorPreloadsPkillOnOneCharAwayBeforeSecondLAndSpace() {
    final class CountingKernel: ProcessKernel, @unchecked Sendable {
      private let lock = NSLock()
      private var _pidListCalls = 0
      var pidListCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _pidListCalls
      }
      func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
      func pids() -> [pid_t] {
        lock.lock()
        _pidListCalls += 1
        lock.unlock()
        return [42_001]
      }
      func children(of parent: pid_t) -> [pid_t] { [] }
      func usage(of pid: pid_t) -> ProcessUsage? {
        guard pid == 42_001 else { return nil }
        return ProcessUsage(
          cpuNs: 1_000_000, residentBytes: 16 * 1024 * 1024,
          diskReadBytes: 0, diskWriteBytes: 0, startAbstime: 99_999)
      }
      func path(of pid: pid_t) -> String? {
        pid == 42_001 ? "/usr/local/bin/node" : nil
      }
      func threadCount(of pid: pid_t) -> Int { 1 }
      func socketCount(of pid: pid_t) -> Int { 0 }
      func startTime(of pid: pid_t) -> Int? { 1_700_000_000 }
    }

    let kernel = CountingKernel()
    var config = Config()
    config.plugins.enabled = ["processes"]
    config.plugins.watchingEnabled = false

    let delegate = AppDelegate()
    delegate.config = config
    delegate.pluginManager.hostRPC.processTable = HostProcessTable(kernel: kernel)
    delegate.pluginManager.start(config: config)
    defer { delegate.pluginManager.stop() }
    waitUntil("processes plugin loaded") {
      delegate.pluginManager.pluginStatuses().contains { $0.id == "processes" }
    }

    delegate.registry = SourceRegistry(
      descriptors: [],
      runningApplications: [],
      pluginSourcesProvider: { delegate.pluginManager.sources })
    delegate.monitor = AppMonitor(registry: delegate.registry, config: config)
    delegate.overlay = OverlayPanel()
    delegate.overlay.coordinator = delegate
    delegate.overlay.inputMode = .commandLine
    defer { delegate.overlay.hide() }

    // Open into `!pkil` (1 char away from `!pkill`): prewarm starts BEFORE `l ` is typed.
    delegate.enterCommandLineMode(initialText: "flashlight !pkil", candidateFinderScope: .all)
    delegate.overlay.inputMode = .commandLine
    waitUntil("!pkil kicked off process sampling before second l and space") {
      kernel.pidListCalls >= 1 && delegate.finder.initialSnapshotReady
    }

    // Confirming `!pkill ` coalesces with or consumes the prewarmed rows.
    delegate.refreshCommandLine(text: "flashlight !pkill ")
    waitUntil("!pkill populates live process rows") {
      delegate.finder.matches.contains { $0.candidate.title == "node" }
    }
    XCTAssertTrue(
      delegate.finder.matches.allSatisfy { $0.candidate.source == "processes.processes" }
    )
  }

  // MARK: - Resident AOT `BangCompletionIndex` Persistence

  func testResidentBangIndexPersistsAcrossSessionsAndServesFirstKeystroke() {
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.overlay.coordinator = delegate
    defer { delegate.overlay.hide() }
    delegate.registry = SourceRegistry(descriptors: [], runningApplications: [])
    delegate.config.flashlight.bangs["gh"] = Config.Flashlight.Bang(
      url: "https://github.com/search?q={query}", description: "GitHub")

    delegate.prewarmResidentBangIndex()
    waitUntil("resident bang index built") { delegate.finder.residentBangIndex != nil }

    // Closing a session clears session-scoped `bangIndex` but preserves `residentBangIndex`.
    delegate.clearCandidateFinderState()
    XCTAssertNil(delegate.finder.bangIndex)
    XCTAssertNotNil(delegate.finder.residentBangIndex)

    // Fresh session serves `!` on keystroke 1 straight from the resident AOT index.
    delegate.finder.publishInitialSnapshot()
    delegate.refreshCommandLine(text: "flashlight !")
    XCTAssertTrue(
      delegate.finder.matches.contains { $0.candidate.sourcePayload == "f" },
      "resident AOT bang index serves !f immediately on first keystroke of a new session")
    XCTAssertTrue(
      delegate.finder.matches.contains { $0.candidate.sourcePayload == "gh" },
      "resident AOT bang index serves user !gh immediately on first keystroke of a new session")
  }

  // MARK: - Core vs. Plugin Protocol & Runtime Parity

  func testPluginWireCodecDecodesAndEncodesParityItemFields() throws {
    let descriptor = CandidateSourceDescriptor(
      name: "demo.items", type: "demo", kind: .standard, priority: .normal,
      defaultPool: false, preserveOrder: true, matching: [.preserveEmails, .compactDigits],
      defaultIcon: .terminal)

    let item = ProtocolV1.Item(
      id: "row-1",
      source: "demo.items",
      title: "Worker Process",
      subtitle: "pid 777",
      url: nil,
      metadata: ["payload": "777:999", "kind": "process"],
      effect: nil,
      confirm: "Kill Worker?",
      priority: nil,
      order: 42,
      icon: .bundles(bundleIds: ["com.example.one", "com.example.two"], fallbackScheme: "https"),
      frecencyKey: "custom:demo:worker",
      variants: [
        "shift": ProtocolV1.ItemVariant(
          confirm: "Force kill Worker?", effect: nil, payload: "force:777"),
        "option": ProtocolV1.ItemVariant(
          confirm: "Copy Worker", effect: .copyText(text: "777"), payload: nil),
      ])

    let reply = ProtocolV1.ItemsQueryReply(items: [item])
    let encoded = reply.encodeBinary()
    let decodedRows = try XCTUnwrap(
      PluginWireCodec.searchRows(
        from: .ok(encoded),
        source: "demo.items",
        sourceID: "plugin:demo",
        descriptor: descriptor))
    XCTAssertEqual(decodedRows.count, 1)

    let row = decodedRows[0]
    XCTAssertEqual(row.sourceOrder, 42)
    XCTAssertEqual(
      row.icon,
      CandidateIcon.bundles(["com.example.one", "com.example.two"], fallbackScheme: "https"))
    XCTAssertEqual(row.explicitFrecencyKey, "custom:demo:worker")
    XCTAssertEqual(FrecencyMapper.itemKey(for: row), "custom:demo:worker")

    let shifted = row.applying(variant: .shift)
    XCTAssertEqual(shifted.confirm, "Force kill Worker?")
    XCTAssertEqual(shifted.sourcePayload, "force:777")

    let optioned = row.applying(variant: .option)
    XCTAssertEqual(optioned.confirm, "Copy Worker")
    XCTAssertEqual(optioned.effect, CandidateEffect.copyText("777"))

    // Round-trip back to wire `ProtocolV1.Item` preserves all parity fields.
    let wire = PluginWireCodec.wireItem(from: row)
    XCTAssertEqual(wire.order, 42)
    XCTAssertEqual(
      wire.icon,
      ProtocolV1.ItemIcon.bundles(
        bundleIds: ["com.example.one", "com.example.two"], fallbackScheme: "https"))
    XCTAssertEqual(wire.frecencyKey, "custom:demo:worker")
    XCTAssertEqual(wire.variants?["shift"]?.confirm, "Force kill Worker?")
    XCTAssertEqual(wire.variants?["shift"]?.payload, "force:777")

    // When `item.icon` and `order` are omitted on a `preserveOrder` descriptor,
    // `descriptor.defaultIcon` and 0-based `rowIndex` populate automatically.
    let bareItem0 = ProtocolV1.Item(
      id: "row-2", source: "demo.items", title: "First", subtitle: nil, url: nil,
      metadata: nil, effect: nil, confirm: nil, priority: nil, order: nil, icon: nil,
      frecencyKey: nil, variants: nil)
    let bareItem1 = ProtocolV1.Item(
      id: "row-3", source: "demo.items", title: "Second", subtitle: nil, url: nil,
      metadata: nil, effect: nil, confirm: nil, priority: nil, order: nil, icon: nil,
      frecencyKey: nil, variants: nil)
    let encodedBare = ProtocolV1.ItemsQueryReply(items: [bareItem0, bareItem1]).encodeBinary()
    let decodedBare = try XCTUnwrap(
      PluginWireCodec.searchRows(
        from: .ok(encodedBare),
        source: "demo.items",
        sourceID: "plugin:demo",
        descriptor: descriptor))
    XCTAssertEqual(decodedBare.map(\.icon), [CandidateIcon.terminal, CandidateIcon.terminal])
    XCTAssertEqual(decodedBare.map(\.sourceOrder), [0, 1])
  }

  func testBundledManifestsDeclareParityMetadata() throws {
    let pluginsDir = Self.repoRoot().appendingPathComponent("Plugins")

    let searchProviders = try PluginManifest.load(
      from: pluginsDir.appendingPathComponent("searchproviders"))
    XCTAssertEqual(searchProviders.defaultBangIcon, .scheme("https"))
    XCTAssertEqual(searchProviders.sources.first?.defaultPool, false)
    XCTAssertEqual(searchProviders.sources.first?.defaultIcon, .scheme("https"))

    let tmux = try PluginManifest.load(from: pluginsDir.appendingPathComponent("tmux"))
    XCTAssertEqual(tmux.sources.first?.defaultIcon, .terminal)

    let claude = try PluginManifest.load(from: pluginsDir.appendingPathComponent("claude"))
    let claudeBang = try XCTUnwrap(claude.bangs.first { $0.token == "claude" })
    XCTAssertTrue(claudeBang.bypassesInitialBarrier)
    XCTAssertNotNil(claudeBang.icon)

    let codex = try PluginManifest.load(from: pluginsDir.appendingPathComponent("codex"))
    for token in ["codex", "chatgpt", "cgpt"] {
      let bang = try XCTUnwrap(codex.bangs.first { $0.token == token }, token)
      XCTAssertTrue(bang.bypassesInitialBarrier, "\(token) must declare bypasses_initial_barrier")
      XCTAssertNotNil(bang.icon, "\(token) must declare bundle icon")
    }

    let webai = try PluginManifest.load(from: pluginsDir.appendingPathComponent("webai"))
    XCTAssertEqual(webai.defaultBangIcon, .scheme("https"))

    let menus = try PluginManifest.load(from: pluginsDir.appendingPathComponent("menus"))
    let emojis = try PluginManifest.load(from: pluginsDir.appendingPathComponent("emojis"))
    XCTAssertEqual(menus.sources.first?.defaultPool, false)
    XCTAssertEqual(emojis.sources.first?.defaultPool, false)
    XCTAssertEqual(emojis.sources.first?.catalogFile, "emojis.json")
    let contacts = try PluginManifest.load(from: pluginsDir.appendingPathComponent("contacts"))
    XCTAssertEqual(
      contacts.sources.first?.matching,
      [.preserveEmails, .compactDigits])
  }

  func testPluginManifestAllowsMixedLiveModesAndLiveLocationsAndTypeBangs() throws {
    let tmpDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-parity-manifest-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // Valid manifest mixing per_scope live locations + per_query live standard + type-scoped bang.
    let validJSON = """
      {
        "id": "paritydemo",
        "name": "Parity Demo",
        "version": "0.1.0",
        "description": "Tests unified plugin manifest capabilities",
        "binary": "flash-plugin-paritydemo",
        "sources": [
          {
            "name": "paritydemo.live_locs",
            "type": "demos",
            "kind": "locations",
            "priority": "high",
            "live": "per_scope",
            "default_pool": true,
            "preserve_order": true,
            "frecency": false,
            "default_icon": { "kind": "terminal" }
          },
          {
            "name": "paritydemo.live_query",
            "type": "docs",
            "kind": "default",
            "priority": "normal",
            "live": "per_query",
            "default_pool": false,
            "matching": ["preserve_emails", "compact_digits"]
          }
        ],
        "bangs": [
          {
            "token": "demoitems",
            "description": "Search demo items by type",
            "type": "docs",
            "icon": { "kind": "scheme", "scheme": "https" },
            "bypasses_initial_barrier": true
          }
        ]
      }
      """
    try validJSON.write(
      to: tmpDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    let manifest = try PluginManifest.load(from: tmpDir)
    XCTAssertEqual(manifest.sources.count, 2)
    XCTAssertEqual(manifest.sources[0].kind, .locations)
    XCTAssertEqual(manifest.sources[0].live, .perScope)
    XCTAssertTrue(manifest.sources[0].preserveOrder)
    XCTAssertFalse(manifest.sources[0].frecency)
    XCTAssertEqual(manifest.sources[0].defaultIcon, .terminal)
    XCTAssertEqual(manifest.sources[1].live, .perQuery)
    XCTAssertEqual(manifest.sources[1].matching, [.preserveEmails, .compactDigits])
    XCTAssertEqual(manifest.bangs.first?.type, "docs")
    XCTAssertEqual(manifest.bangs.first?.bypassesInitialBarrier, true)

    // Invalid bang specifying BOTH `source` and `type` must be rejected strictly.
    let invalidJSON = """
      {
        "id": "paritybad",
        "name": "Parity Bad",
        "version": "0.1.0",
        "description": "Invalid bang target",
        "binary": "flash-plugin-paritybad",
        "sources": [
          { "name": "paritybad.items", "type": "docs", "live": "per_scope" }
        ],
        "bangs": [
          {
            "token": "badbang",
            "description": "Both source and type",
            "source": "paritybad.items",
            "type": "docs"
          }
        ]
      }
      """
    try invalidJSON.write(
      to: tmpDir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    XCTAssertThrowsError(try PluginManifest.load(from: tmpDir))
  }

  func testNonContactSourceWithDeclarativeMatchingOptionsPreservesEmailsAndCompactDigits() {
    let ticket = CandidateFinder.prepare(
      Candidate(
        kind: .plugin("ticket"),
        sourceID: "plugin:tracker",
        source: "tracker.tickets",
        title: "Escalation",
        subtitle: "ops@example.test",
        searchAliases: "ops@example.test 4155550199"))

    let matching: Set<CandidateMatchingOption> = [.preserveEmails, .compactDigits]
    let emailQuery = CandidateFinder.normalizedScoringQuery(
      "ops@example.test", scope: .type("tickets"), matching: matching)
    let phoneQuery = CandidateFinder.normalizedScoringQuery(
      "415 555 0199", scope: .type("tickets"), matching: matching)
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)

    XCTAssertNotNil(
      CandidateFinder.evaluate(normalizedQuery: emailQuery, candidate: ticket, fuzzyScore: fuzzy),
      "arbitrary plugin source declaring preserve_emails matches full email address")
    XCTAssertNotNil(
      CandidateFinder.evaluate(normalizedQuery: phoneQuery, candidate: ticket, fuzzyScore: fuzzy),
      "arbitrary plugin source declaring compact_digits matches formatted phone digits")
  }

  func testPluginImmediateCandidatesAuthoritativeRendersSynchronouslyOnOpen() {
    let manifest = PluginManifest(
      id: "instant", name: "Instant", version: "0.1.0", description: "test",
      sources: [
        CandidateSourceDescriptor(
          name: "instant.rows", type: "system", priority: .normal, live: .perScope)
      ])
    let plugin = MockManagedPlugin(id: "instant", manifest: manifest)
    let row = CandidateFinder.prepare(
      Candidate(
        kind: .plugin("action"), sourceID: "plugin:instant", source: "instant.rows",
        title: "Lock Screen", subtitle: "System"))
    plugin.immediateRowsBySource["instant.rows"] = [row]
    plugin.immediateCandidatesAreAuthoritative = true

    let source = PluginFlashSource(plugin: plugin, store: PluginCatalogStore())
    let env = FlashSourceEnvironment(runningApplications: [])
    XCTAssertTrue(source.immediateCandidatesAreAuthoritative)
    XCTAssertEqual(source.immediateCandidates(in: env, scope: .all)?.map(\.title), ["Lock Screen"])

    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.overlay.coordinator = delegate
    defer { delegate.overlay.hide() }
    delegate.registry = SourceRegistry(
      descriptors: [],
      runningApplications: [],
      pluginSourcesProvider: { [source] })
    delegate.openCandidateFinderSession(scope: .all)

    // Frame-1 provisional seed is populated synchronously without waiting on any queue.
    XCTAssertEqual(delegate.finder.provisionalCandidates.map(\.title), ["Lock Screen"])
    waitUntil("authoritative plugin settles snapshot without async search") {
      delegate.finder.initialSnapshotReady
    }
    XCTAssertEqual(plugin.searchCalls.count, 0, "no redundant async search when authoritative")
    XCTAssertEqual(delegate.finder.candidates.map(\.title), ["Lock Screen"])
  }

  func testEmojisStayOutOfBareFlashlightEvenAfterScopedLookupAndSpeculativePreload() throws {
    let pluginsDir = try XCTUnwrap(
      PluginRepository.officialPluginRoots().first { $0.lastPathComponent == "emojis" })
    let emojisManifest = try PluginManifest.load(from: pluginsDir)
    let store = PluginCatalogStore()
    let emojiRow = Candidate(
      kind: .plugin("emoji"),
      sourceID: "plugin:emojis",
      source: "emojis.glyphs",
      title: "🔥 fire",
      subtitle: "emoji",
      effect: .insertText("🔥"))
    store.publishNative(pluginID: "emojis", rows: [emojiRow])
    let emojiPlugin = MockManagedPlugin(id: "emojis", manifest: emojisManifest)
    let emojiSource = PluginFlashSource(plugin: emojiPlugin, store: store)

    let appManifest = PluginManifest(
      id: "appsdemo", name: "Apps Demo", version: "0.1.0", description: "test",
      sources: [
        CandidateSourceDescriptor(
          name: "appsdemo.items", type: "appsdemo", kind: .locations, priority: .high)
      ])
    let appStore = PluginCatalogStore()
    appStore.publishNative(
      pluginID: "appsdemo",
      rows: [
        Candidate(
          kind: .plugin("app"), sourceID: "plugin:appsdemo", source: "appsdemo.items",
          title: "Firefox", subtitle: "app", isLocation: true)
      ])
    let appPlugin = MockManagedPlugin(id: "appsdemo", manifest: appManifest)
    let appSource = PluginFlashSource(plugin: appPlugin, store: appStore)

    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.overlay.coordinator = delegate
    delegate.overlay.inputMode = .commandLine
    defer { delegate.overlay.hide() }
    delegate.registry = SourceRegistry(
      descriptors: [],
      runningApplications: [],
      pluginSourcesProvider: { [appSource, emojiSource] })

    // 1. Bare open: emojis never enter provisional or settled bare results.
    delegate.openCandidateFinderSession(scope: .all)
    XCTAssertEqual(delegate.finder.provisionalCandidates.map(\.title), ["Firefox"])
    delegate.refreshCommandLine(text: "flashlight ")
    waitUntil("bare flashlight snapshot settles without emojis") {
      delegate.finder.initialSnapshotReady
    }
    delegate.refreshCommandLine(text: "flashlight fire")
    XCTAssertEqual(
      delegate.finder.matches.map(\.candidate.title), ["Firefox"],
      "bare search for 'fire' must not include emoji rows")

    // 2. Explicit `@emojis` scope surfaces emojis.
    delegate.refreshCommandLine(text: "flashlight @emojis fire")
    XCTAssertEqual(
      delegate.finder.matches.map(\.candidate.title), ["🔥 fire"],
      "@emojis scope must surface matching emojis")

    // 3. Clearing `@emojis` back to bare search in the same session keeps emojis hidden.
    delegate.refreshCommandLine(text: "flashlight fire")
    XCTAssertEqual(
      delegate.finder.matches.map(\.candidate.title), ["Firefox"],
      "returning to bare search after @emojis must not leak loaded emoji rows")

    // 4. Fresh session with speculative `@e` preload followed by backspace stays emoji-free.
    delegate.openCandidateFinderSession(scope: .all)
    delegate.refreshCommandLine(text: "flashlight ")
    waitUntil("second bare session settles") {
      delegate.finder.initialSnapshotReady
    }
    delegate.refreshCommandLine(text: "flashlight @e")
    delegate.refreshCommandLine(text: "flashlight fire")
    XCTAssertEqual(
      delegate.finder.matches.map(\.candidate.title), ["Firefox"],
      "speculatively preloaded emojis must not appear once @e is cleared")

    // 5. Opening pre-filled with `--query=@emojis` settles with emoji rows immediately.
    delegate.openCandidateFinderSession(scope: .all)
    delegate.refreshCommandLine(text: "flashlight @emojis fire")
    waitUntil("pre-scoped @emojis session settles with emoji rows") {
      delegate.finder.initialSnapshotReady
        && delegate.finder.matches.map(\.candidate.title) == ["🔥 fire"]
    }
    XCTAssertEqual(delegate.finder.matches.map(\.candidate.title), ["🔥 fire"])
  }

  func testResolveCandidateForwardsVariantAndTargetPIDToPlugin() {
    let manifest = PluginManifest(
      id: "actions", name: "Actions", version: "0.1.0", description: "test",
      sources: [
        CandidateSourceDescriptor(name: "actions.items", type: "system", live: .perScope)
      ])
    let plugin = MockManagedPlugin(id: "actions", manifest: manifest)
    let source = PluginFlashSource(plugin: plugin, store: PluginCatalogStore())
    let row = Candidate(
      kind: .plugin("item"), sourceID: "plugin:actions", source: "actions.items",
      title: "Sample", sourcePayload: "item-1")

    var resolved = false
    source.resolveCandidate(
      row,
      request: CandidateResolutionRequest(confirmed: true, variant: .shift, targetPID: 4242),
      in: FlashSourceEnvironment(runningApplications: [])
    ) { outcome in
      resolved = outcome.didResolve
    }

    XCTAssertTrue(resolved)
    XCTAssertEqual(plugin.performRequests.count, 1)
    if case .resolve(_, let confirmed, let variant, let targetPID) = plugin.performRequests.first {
      XCTAssertEqual(confirmed, true)
      XCTAssertEqual(variant, .shift)
      XCTAssertEqual(targetPID, 4242)
    } else {
      XCTFail("expected .resolve perform request")
    }
  }

  // MARK: - Constant-Time Scoring, Stale-While-Revalidate, Emoji Fast Path & Diffed Rendering

  func testOverlayPanelDiffedRenderingOnlyRetypesetsChangedRowsOnSelectionMove() {
    let overlay = OverlayPanel()
    defer { overlay.hide() }

    func makeItems(selected: Int) -> [CandidateDisplayItem] {
      (0..<8).map { idx in
        CandidateDisplayItem(
          title: "[apps] Item \(idx)",
          detail: "subtitle \(idx)",
          highlightedRanges: [7..<11],
          isSelected: idx == selected,
          icon: nil)
      }
    }

    overlay.displayCommandLine(":flashlight item", suggestions: makeItems(selected: 0))
    let afterFirstPaint = overlay.candidateFinderRowTypesetCount
    XCTAssertEqual(afterFirstPaint, 8, "initial paint typesets all 8 visible rows")

    // Re-rendering identical rows and selection typesets 0 rows.
    overlay.displayCommandLine(":flashlight item", suggestions: makeItems(selected: 0))
    XCTAssertEqual(
      overlay.candidateFinderRowTypesetCount - afterFirstPaint, 0,
      "identical frame performs zero CoreText re-typesets")

    // Moving selection from row 0 -> row 1 re-typesets ONLY old row 0 and new row 1 (delta = 2).
    overlay.displayCommandLine(":flashlight item", suggestions: makeItems(selected: 1))
    XCTAssertEqual(
      overlay.candidateFinderRowTypesetCount - afterFirstPaint, 2,
      "moving selection across 8 rows must only re-typeset the 2 rows whose selection changed")
  }

  func testCandidateLiveQueryStaleWhileRevalidateRefinesSameScopeAndClearsOnScopeSwitch() throws {
    var live = CandidateLiveQuery<String>()
    let t1 = try XCTUnwrap(
      live.begin(.init(filter: "type:files", text: "r", sourceIDs: ["core.files"])))
    XCTAssertTrue(live.receive(["report.pdf", "readme.md"], sourceID: "core.files", token: t1))
    XCTAssertEqual(live.rows, ["report.pdf", "readme.md"])

    // Refining text within the same `per_query` scope retains previous rows until new ones land.
    let t2 = try XCTUnwrap(
      live.begin(.init(filter: "type:files", text: "re", sourceIDs: ["core.files"])))
    XCTAssertEqual(
      live.rows, ["report.pdf", "readme.md"],
      "stale-while-revalidate preserves prior rows while refined query runs")
    XCTAssertTrue(live.receive(["readme.md"], sourceID: "core.files", token: t2))
    XCTAssertEqual(live.rows, ["readme.md"])

    // Switching to a different scope clears stale rows immediately.
    _ = try XCTUnwrap(
      live.begin(.init(filter: "type:menus", text: "", sourceIDs: ["plugin:menus"])))
    XCTAssertTrue(live.rows.isEmpty, "switching scopes must not leak previous scope's rows")
  }

  func testScoreAndRankIndexIncrementalMatchesFullScoreAndEmptyBuckets() {
    let descriptors = [
      CandidateSourceDescriptor(name: "core.apps", type: "apps", kind: .locations, priority: .high),
      CandidateSourceDescriptor(name: "emojis.glyphs", type: "emojis", kind: .standard),
    ]
    let precedence = CandidateFinder.PrecedenceTable(
      sources: descriptors, overrides: [:], aliveBonus: 15)

    var pool: [Candidate] = []
    for i in 0..<150 {
      pool.append(
        CandidateFinder.prepare(
          Candidate(
            kind: .app, sourceID: "core.apps", source: "core.apps",
            pid: i % 3 == 0 ? pid_t(1000 + i) : nil,
            title: i % 5 == 0 ? "Firefox Dev \(i)" : "App Tool \(i)",
            subtitle: "Application", isLocation: true)))
    }
    for i in 0..<50 {
      pool.append(
        CandidateFinder.prepare(
          Candidate(
            kind: .plugin("emoji"), sourceID: "plugin:emojis", source: "emojis.glyphs",
            title: "fire spark \(i)", subtitle: "emoji",
            searchAliases: "flame_\(i)", searchKeywords: "hot|burn")))
    }

    // Empty-query zero-copy `sortedEmptyMatches` matches `sortedMatches`.
    let emptyFast = CandidateFinder.sortedEmptyMatches(
      pool: pool, precedence: precedence, limit: 30)
    let emptyRef = CandidateFinder.sortedMatches(
      pool.map { CandidateMatch(candidate: $0, score: 0) }, precedence: precedence, limit: 30)
    XCTAssertEqual(emptyFast.map(\.candidate.title), emptyRef.map(\.candidate.title))

    // Incremental narrowing (`"fi"` -> `"fire"`) via bare `[Int]` matches full scoring identically.
    let q1 = CandidateFinder.normalizedScoringQuery("fi", scope: nil)
    let f1 = NormalModeDispatcher.fuzzyScorer(normalizedQuery: q1)
    let r1 = CandidateFinder.scoreAndRank(
      pool: pool, normalizedQuery: q1, fuzzyScore: f1, precedence: precedence, limit: 30,
      allowParallel: true)

    let q2 = CandidateFinder.normalizedScoringQuery("fire", scope: nil)
    let f2 = NormalModeDispatcher.fuzzyScorer(normalizedQuery: q2)
    let incremental = CandidateFinder.scoreAndRank(
      pool: pool, activeIndices: r1.matchedIndices, normalizedQuery: q2, fuzzyScore: f2,
      precedence: precedence, limit: 30, allowParallel: true)
    let full = CandidateFinder.scoreAndRank(
      pool: pool, activeIndices: nil, normalizedQuery: q2, fuzzyScore: f2,
      precedence: precedence, limit: 30, allowParallel: true)

    XCTAssertEqual(
      incremental.display.map { "\($0.candidate.title)|\($0.score)|\($0.tier)" },
      full.display.map { "\($0.candidate.title)|\($0.score)|\($0.tier)" })
  }

  func testPreparedFuzzyHighlightRangesParityWithStringOverload() {
    let queries = ["", "f", "fire", "gh flash", "café", "pdf export", "zzzz"]
    let candidates = [
      "Firefox", "GitHub · aymericbeaumet/flash", "Café Résumé",
      "File › Export › PDF…", "🔥 fire", "",
    ]
    for query in queries {
      let prepared = NormalModeDispatcher.preparedHighlightQuery(query)
      for candidate in candidates {
        XCTAssertEqual(
          NormalModeDispatcher.fuzzyHighlightRanges(preparedQuery: prepared, candidate: candidate),
          NormalModeDispatcher.fuzzyHighlightRanges(query: query, candidate: candidate),
          "diverged for query='\(query)' candidate='\(candidate)'")
      }
    }
  }

  func testEmojiSupportSkipsNonEmojiMiddleDotAndChevronRows() {
    let baseFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    for line in ["Firefox · https://example.com", "File › Export › PDF…", "plain ascii row"] {
      let attr = NSMutableAttributedString(string: line, attributes: [.font: baseFont])
      CandidateEmojiSupport.applyEmojiFont(to: attr, line: line, fontSize: 13)
      var appliedEmojiFont = false
      attr.enumerateAttribute(.font, in: NSRange(location: 0, length: attr.length)) { value, _, _ in
        if let font = value as? NSFont, font.fontName.contains("Emoji") {
          appliedEmojiFont = true
        }
      }
      XCTAssertFalse(appliedEmojiFont, "non-emoji line '\(line)' should bypass emoji font work")
    }

    let emojiLine = "🔥 fire"
    let emojiAttr = NSMutableAttributedString(string: emojiLine, attributes: [.font: baseFont])
    CandidateEmojiSupport.applyEmojiFont(to: emojiAttr, line: emojiLine, fontSize: 13)
    var foundEmojiFont = false
    emojiAttr.enumerateAttribute(.font, in: NSRange(location: 0, length: emojiAttr.length)) {
      value, _, _ in
      if let font = value as? NSFont, font.fontName.contains("Emoji") {
        foundEmojiFont = true
      }
    }
    XCTAssertTrue(foundEmojiFont, "real emoji row must still receive Apple Color Emoji font")
  }
}

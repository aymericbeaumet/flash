import FlashCore
import Foundation

final class CandidateFinderSession {
  var invocationTargetPID: pid_t?
  var indexGenerationCounter: UInt64 = 0
  var candidates: [Candidate] = [] {
    didSet {
      // Each flashlight session freezes one source snapshot. Bump the
      // epoch only when that snapshot's observable candidate identity
      // changes; selection movement and repeated renders should keep the
      // filter and incremental scoring caches intact.
      if Self.sameSourceRows(oldValue, candidates) {
        return
      }
      basePoolEpoch &+= 1
      candidatesEpoch &+= 1
      basePoolBuckets = nil
      filteredPoolCache = nil
      incrementalCache = nil
    }
  }

  /// Fast pool-equality probe for candidate-finder cache invalidation. It
  /// checks stable scalar identity only, avoiding attributed-display work while
  /// still noticing same-source tab/window rows whose titles or URLs changed.
  static func sameSourceRows(
    _ lhs: [Candidate],
    _ rhs: [Candidate]
  ) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for index in lhs.indices {
      let left = lhs[index]
      let right = rhs[index]
      if left.sourceID != right.sourceID
        || left.source != right.source
        || left.title != right.title
        || left.url != right.url
        || left.sourcePayload != right.sourcePayload
      {
        return false
      }
    }
    return true
  }
  /// Monotonic counter bumped only when the warm `candidates` snapshot changes
  /// (never on live-query revisions), keying `basePoolBuckets`.
  var basePoolEpoch: UInt64 = 0
  /// Monotonic counter bumped on every `candidates` or `liveQuery` change.
  var candidatesEpoch: UInt64 = 0

  /// Pre-bucketed warm catalog index built once per `basePoolEpoch`: O(1)
  /// lookup for bare open (`defaultPool` + pre-sorted `defaultEmptyTopK`),
  /// `@<type>` (`byType`), and bound `!bang` (`bySource`).
  struct BasePoolBuckets {
    let baseEpoch: UInt64
    let defaultPool: [Candidate]
    let defaultHasHeavyRows: Bool
    let defaultEmptyTopK: [CandidateMatch]
    let byType: [String: [Candidate]]
    let bySource: [String: [Candidate]]
  }

  /// One-slot cache for the active scope's candidate pool, precomputed
  /// `hasHeavyRows`, and O(1) pre-ranked `emptyTopK`.
  struct PoolCacheEntry {
    let epoch: UInt64
    let signature: String
    let pool: [Candidate]
    let hasHeavyRows: Bool
    let emptyTopK: [CandidateMatch]
  }

  var basePoolBuckets: BasePoolBuckets?
  var filteredPoolCache: PoolCacheEntry?
  /// Frozen alongside `candidates` when a flashlight session
  /// opens. Source descriptors come from plugin manifests/native sources, so
  /// do that lookup once per session instead of rebuilding the table on every
  /// keystroke.
  var precedenceTable: CandidateFinder.PrecedenceTable = .default
  /// Frozen alongside `precedenceTable` for the active flashlight session so
  /// display labeling and `@<type>` filtering never lock `SourceRegistry` or
  /// sort descriptors on every keystroke.
  var resourceTypesBySource: [String: String]?
  /// Session-cached display labeler (built once per session instead of per keystroke).
  var resourceTypeLabels: ResourceTypeLabels?
  /// Session-cached `@<type>` names & pre-prepared completion rows.
  var registeredTypes: [String] = []
  var sourceCompletionCandidates: [Candidate] = []
  /// Session-cached declarative icons, navigation schemes, exclusive evaluator
  /// prefixes, and source-bound bangs (core + plugin unified).
  var defaultIconsBySource: [String: CandidateIcon] = [:]
  var navigationSchemes: Set<String> = FlashlightIconCache.defaultInternalNavigationSchemes
  var exclusiveQueryPrefixes: Set<String> = []
  var boundBangs: [(token: String, scope: SourceScope)] = []
  /// Scope signatures already speculatively preloaded in this session so typing
  /// `@m` -> `@me` -> `@men` or `!pk` -> `!pki` -> `!pkil` fires prewarm once.
  var speculativePreloadedScopes = Set<String>()
  /// The plugin selector context frozen with the session: the focused app
  /// cannot change under an open command line, and resolving it per
  /// keystroke was a workspace lookup each.
  var selectorContext: PluginSelectorContext?
  /// Session-local candidate normalization is CPU-only but can take tens of
  /// milliseconds for installed apps or the full emoji catalog. Keep that work
  /// off AppKit's main thread; generation checks still publish only the active
  /// session's immutable prepared arrays.
  let preparationQueue = DispatchQueue(
    label: "com.flash.candidate-preparation",
    qos: .userInitiated,
    attributes: .concurrent)
  /// Zero-copy incremental-narrowing cache storing matched indices into the
  /// active `filteredPoolCache.pool` (bare `Int`s, zero `Candidate` struct
  /// copies). Invalidated when the pool epoch or scope signature changes.
  var incrementalCache: (normalizedQuery: String, indices: [Int], epoch: UInt64, signature: String)?
  var matches: [CandidateMatch] = []
  var selectedIndex = 0
  /// A clipboard row just pinned or unpinned: the selection follows it to
  /// its new place once the refreshed rows list it under `source`.
  var followedRow: (payload: String, source: String)?
  /// Ephemeral answer rows returned by query evaluators for the exact current
  /// input. They are deliberately separate from the frozen catalog so they can
  /// occupy a fixed lane above fuzzy matches without polluting later queries.
  var queryAnswers: [Candidate] = []
  var queryEvaluationText = ""
  var liveQuery = CandidateLiveQuery<Candidate>() {
    didSet {
      guard oldValue.revision != liveQuery.revision else { return }
      candidatesEpoch &+= 1
      filteredPoolCache = nil
      incrementalCache = nil
    }
  }
  /// Bounds the pulls plugins' `changed` notifications cause.
  var liveChangeGate = LiveSourceChangeGate()
  /// Independent from the flashlight-session generation: every bare query
  /// supersedes the prior evaluator fan-out even within one open surface.
  var queryEvaluationGeneration: UInt64 = 0
  /// The exact evaluator generation whose aggregate reply is still pending.
  /// Return/Tab/Cmd-Return use this to defer selection until the answer lane is
  /// final for the current input.
  var queryEvaluationInFlightGeneration: UInt64?
  /// A reply may have arrived while its answer rows are still waiting for the
  /// coalesced re-render. Keep submission gated until that render has actually
  /// rebuilt `matches`.
  var queryEvaluationSettledGeneration: UInt64?
  var currentQuery = ""
  var scope: CandidateScope = .all
  /// The command line's own list: what the word being typed completes to.
  var completions = CommandLineCompletionList()
  /// Session-local immutable completion catalog. Plugin registrations and help
  /// topics do not change while one command field is open, so rebuilding these
  /// collections on every character only adds input latency.
  var commandLineInventory: NormalModeDispatcher.CommandLineInventory?
  /// A `menu choose` pick the command line shows instead of the catalogs:
  /// its rows are the whole pool, and its answer waits on Return or a close.
  var menu: MenuSession?
  /// The open being measured as `[latency] flashlight_open`: armed when the
  /// session opens, spent when its first snapshot is drawn.
  var openProbe: LatencyProbe?
  /// When that open's prompt was laid out, before any candidate arrived.
  var openPromptAt: TimeInterval?
  /// When that open asked its sources for their candidates.
  var openAskedAt: TimeInterval?
  /// Bumped every time a flashlight session is (re)seeded. Plugin replies and
  /// the first-paint deadline capture this value so work from a closed or
  /// superseded session cannot publish a stale snapshot.
  var sessionGeneration: UInt64 = 0
  /// The session's initial catalog gather. Rows are collected behind a
  /// session-local fan-in barrier; the prompt renders while gathering, but the
  /// result list stays hidden until the barrier publishes one frozen snapshot.
  /// `ready` tells a valid empty snapshot from a gather that never started.
  enum InitialSnapshot {
    case idle
    /// `deadline` is the first-paint budget, armed once the sources start.
    case gathering(CandidateSnapshotBarrier, deadline: DispatchWorkItem?)
    case ready
  }

  private(set) var initialSnapshot = InitialSnapshot.idle
  /// Synchronous in-memory candidates gathered on frame 1 so bare flashlight
  /// displays default recommendations immediately while slower async sources
  /// finish inside the initial barrier. Cleared when the barrier publishes or
  /// resets.
  var provisionalCandidates: [Candidate] = []

  var initialBarrier: CandidateSnapshotBarrier? {
    if case .gathering(let barrier, _) = initialSnapshot { return barrier }
    return nil
  }

  var initialSnapshotReady: Bool {
    if case .ready = initialSnapshot { return true }
    return false
  }

  func beginInitialSnapshot(_ barrier: CandidateSnapshotBarrier) {
    cancelInitialDeadline()
    initialSnapshot = .gathering(barrier, deadline: nil)
  }

  func armInitialDeadline(_ work: DispatchWorkItem) {
    guard case .gathering(let barrier, let previous) = initialSnapshot else { return }
    previous?.cancel()
    initialSnapshot = .gathering(barrier, deadline: work)
  }

  func updateInitialBarrier(_ barrier: CandidateSnapshotBarrier) {
    guard case .gathering(_, let deadline) = initialSnapshot else { return }
    initialSnapshot = .gathering(barrier, deadline: deadline)
  }

  func cancelInitialDeadline() {
    guard case .gathering(let barrier, let deadline) = initialSnapshot else { return }
    deadline?.cancel()
    initialSnapshot = .gathering(barrier, deadline: nil)
  }

  func publishInitialSnapshot() {
    cancelInitialDeadline()
    provisionalCandidates = []
    initialSnapshot = .ready
  }

  func resetInitialSnapshot() {
    cancelInitialDeadline()
    provisionalCandidates = []
    initialSnapshot = .idle
  }
  /// Return/Tab/Cmd-Return pressed during either the initial catalog gather or
  /// the at-most-50-ms query evaluator fan-in is replayed against the exact
  /// completed query generation.
  var submissionDeferral = CandidateSubmissionDeferral()
  /// Scoped-only plugin stores already pulled into this flashlight session.
  /// Track providers individually so an explicit `@emojis` query does
  /// not deserialize every unrelated catalog, while a later `!` bang
  /// query can still fetch its own provider.
  var fetchedScopedSourceIDs = Set<String>()
  /// Resident-level AOT cache key for `BangCompletionIndex`, surviving across
  /// Flashlight sessions and rebuilding only when plugin bangs, the wildcard
  /// bang catalog, `[flashlight.bangs]`, or suggestion limit changes.
  struct ResidentBangIndexKey: Equatable {
    let pluginVersion: UInt64
    let bangCatalogGeneration: UInt64
    let userBangs: [String: Config.Flashlight.Bang]
    let limit: Int
  }

  /// Resident-persistent AOT bang index (never cleared on session close).
  var residentBangIndex:
    (key: ResidentBangIndexKey, generation: UInt64, index: BangCompletionIndex)?
  var residentBangIndexBuilding: ResidentBangIndexKey?
  var residentBangIndexGeneration: UInt64 = 0
  /// Incremental narrowing cache for off-main bang completion scoring.
  var bangIncremental: (indexGen: UInt64, token: String, matchedIndices: [Int])?
  /// Legacy per-session bang index slots kept for session-local synthetic bangs.
  var bangIndex: (epoch: UInt64, session: UInt64, index: BangCompletionIndex)?
  var bangIndexBuilding: (epoch: UInt64, session: UInt64)?
  /// A token's complete bang list, scored over every bang off the main
  /// thread when its prefix tier did not fill the display.
  var bangCompletion: (epoch: UInt64, token: String, matches: [CandidateMatch])?
  /// One completion at a time, and only the latest: a keystroke supersedes
  /// the scoring a previous one queued before it starts.
  let bangScoringQueue = DispatchQueue(label: "com.flash.bang-scoring", qos: .userInitiated)
  let bangScoringTicket = LatestTicket()
  /// Prepared opt-in replies that finished while the deterministic initial
  /// snapshot was still being normalized. They are published with that first
  /// snapshot instead of being overwritten or causing an extra intermediate
  /// render.
  var deferredScopedSnapshots: [String: [Candidate]] = [:]
  /// Which reply may stand for each source; see `CandidateSnapshotOrdering`.
  var snapshotOrdering = CandidateSnapshotOrdering()
  /// Scoped-only sources remain lazy and may reply in a burst after the user
  /// explicitly selects one. Coalesce those opt-in updates within a runloop
  /// turn; the initial snapshot never uses this incremental path.
  var mergeRerenderScheduled = false
}

/// The latest of a series of requests, readable from the queue that serves
/// them: a request superseded before it starts is skipped.
final class LatestTicket: @unchecked Sendable {
  private let lock = NSLock()
  private var latest: UInt64 = 0

  func issue(_ value: UInt64) {
    lock.lock()
    latest = value
    lock.unlock()
  }

  func isLatest(_ value: UInt64) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return latest == value
  }
}

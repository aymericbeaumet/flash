import Darwin
import FlashCore
import Foundation

struct PreparedModel {
  let pid: pid_t
  let targets: [JumpTarget]
  let hints: [AssignedHint]
  let computedAt: DispatchTime
  /// Structural dirty token captured when this walk started.
  let dirtyToken: UInt64
  /// Value/title churn token captured when this walk started. Only churn
  /// tokens (never structural dirty tokens) may serve stale-while-revalidate.
  let churnToken: UInt64
  let configRevision: UInt64
  /// Geometry/role digest of `targets`; equal digests across consecutive
  /// maintenance walks are the evidence that lets the freshness ceiling grow.
  let fingerprint: Int
  /// How long this model may be served without a refresh: the app's
  /// maintenance interval when it was walked (`AppMonitor.modelIntervalMs`).
  /// It starts at `AppMonitor.modelFreshnessMs` and doubles (to
  /// `modelFreshnessMaxMs`) for every maintenance walk that reproduces the
  /// previous model unchanged, so a static focused app is re-walked seconds
  /// apart instead of every 1.3 s, and for every walk slow enough to cost a
  /// tenth of a core at the current interval (`nextModelIntervalMs`).
  var freshnessMs: Int
  /// The walk found no visible region for the focused window: something
  /// covered all of it, or nothing of it was on screen. Such a model is never
  /// stored (`PreparedModelStore.store`).
  let occluded: Bool
  /// What covered the window when it was walked; a lookup must see the same.
  /// Nil when the walk had no window list, and then never served.
  let occlusion: WindowSnapshot.OcclusionSignature?
  /// True once focus has left `pid` while this model remained in the 4-app LRU,
  /// capping its servable age to `PreparedModelStore.unfocusedOrLightObservedMaxAgeMs`.
  var wasUnfocused: Bool

  init(
    pid: pid_t,
    targets: [JumpTarget],
    hints: [AssignedHint],
    computedAt: DispatchTime,
    dirtyToken: UInt64,
    churnToken: UInt64 = 0,
    configRevision: UInt64,
    fingerprint: Int,
    freshnessMs: Int,
    occluded: Bool,
    occlusion: WindowSnapshot.OcclusionSignature?,
    wasUnfocused: Bool = false
  ) {
    self.pid = pid
    self.targets = targets
    self.hints = hints
    self.computedAt = computedAt
    self.dirtyToken = dirtyToken
    self.churnToken = churnToken
    self.configRevision = configRevision
    self.fingerprint = fingerprint
    self.freshnessMs = freshnessMs
    self.occluded = occluded
    self.occlusion = occlusion
    self.wasUnfocused = wasUnfocused
  }

  var isEmptyReady: Bool { hints.isEmpty }
}

/// Why an activation could not be served from the prepared model, logged as
/// `miss_reason=` in `[latency] hints_visible` (see docs/performance.md).
enum PreparedModelMiss: String, Equatable {
  /// The app was never walked since it was stored, or the store was cleared.
  case absent
  /// A focus change discarded the model and its focus walk has not landed.
  case focus
  /// An AX event or a Flash action moved the dirty token since the walk.
  case invalidated
  /// The configuration changed since the walk.
  case config
  /// The window list no longer matches what the walk saw: the window was
  /// covered, uncovered, or had no window list at all.
  case occluded
  /// Older than its freshness window; maintenance did not replace it.
  case expired
  /// Current, but empty or collapsed against the app's healthy count.
  case degenerate
  /// No model because Flash chose not to warm the app: an AX event storm, the
  /// empty-walk gate or an on-demand declaration.
  case suppressed
  /// A volatile provider (tmux) owned the hints; the model was not consulted.
  case provider
}

/// What Flash was doing about an app's model when an activation missed it:
/// the evidence that says which misses a scheduling change would remove.
/// Logged on `[latency] hints_visible` (see docs/prepared-model.md).
struct PreparedModelMissContext: Equatable {
  /// What was armed to rebuild the model, the most imminent first.
  enum Pending: String, Equatable {
    /// Nothing: no walk was coming.
    case none
    /// A walk was already running.
    case walking
    /// A refresh was inside its debounce.
    case debounce
    /// A refresh was held back by the app's interval between walks.
    case throttled
    /// A readiness ladder was waiting for the app's tree.
    case readiness
    /// Maintenance was armed ahead of the model's freshness ceiling.
    case maintenance
    /// Maintenance fired while the user was idle and let the model expire.
    case suspended
    /// Flash was not warming the app: a storm, the empty-walk gate or an
    /// on-demand declaration.
    case suppressed
  }

  /// The age of the model the lookup rejected; nil when the app had none.
  var modelAgeMs: Int?
  /// How long the app had been without a model; nil when it had one, or
  /// never had one to lose.
  var noModelMs: Int?
  /// The app's maintenance interval (`modelIntervalMs`).
  var intervalMs: Int
  var pending: Pending
  /// How far away the pending wake was; nil when nothing was timed.
  var refreshInMs: Int?
  /// What last discarded the model: an Accessibility notification, a Flash
  /// action or an environment change, by name.
  var cause: String?
}

struct PreparedModelStore {
  /// Why an app has no model, since when, and what discarded it.
  struct Absence: Equatable {
    var miss: PreparedModelMiss
    var since: DispatchTime
    var cause: String?
  }

  struct RebuildTicket: Equatable {
    let pid: pid_t
    fileprivate let generation: UInt64
  }

  /// What a lookup found: the model, or why there is none to serve.
  enum Resolution {
    case model(PreparedModel)
    case miss(PreparedModelMiss)

    var model: PreparedModel? {
      if case .model(let model) = self { return model }
      return nil
    }

    var miss: PreparedModelMiss? {
      if case .miss(let miss) = self { return miss }
      return nil
    }
  }

  /// Maximum number of recently focused apps whose prepared models are retained
  /// across focus switches. Validated on return by occlusion signature (window
  /// frame + visible fragments + windowNumber + displays + syntheticOccluders),
  /// config revision, and structural dirty token.
  static let maxCachedApps = 4

  /// Maximum servable age for an LRU model whose app left focus or uses
  /// `lightObservedNotifications` (which omits layout/creation notifications).
  static let unfocusedOrLightObservedMaxAgeMs: Int = 2_000

  private var models: [pid_t: PreparedModel] = [:]
  /// Least-recently-used at index 0, most-recently-used at the end.
  private var lruOrder: [pid_t] = []
  /// Why an app has no model, from the discard that removed it, so a later
  /// lookup can say so; a stored model clears it.
  private var absences: [pid_t: Absence] = [:]
  private var rebuilding: [pid_t: RebuildTicket] = [:]
  private var queuedAfterRebuild: Set<pid_t> = []
  private var rebuildGeneration: UInt64 = 0

  /// Stored app PIDs in LRU order (oldest first, most-recent last).
  var cachedPIDs: [pid_t] { lruOrder }

  /// Store a completed walk's model. An occluded one is not stored, and it
  /// evicts the current model: whether the window is covered is window-list
  /// state no AX event reports, so nothing would invalidate the empty model
  /// once the covering window left, and a model walked before the window was
  /// covered no longer describes the screen. The next activation walks.
  @discardableResult
  mutating func store(_ model: PreparedModel) -> Bool {
    guard !model.occluded else {
      noteAbsence(pid: model.pid, because: .occluded, cause: nil, now: model.computedAt)
      models.removeValue(forKey: model.pid)
      lruOrder.removeAll { $0 == model.pid }
      return false
    }
    models[model.pid] = model
    absences.removeValue(forKey: model.pid)
    touch(pid: model.pid)
    while lruOrder.count > Self.maxCachedApps {
      let evicted = lruOrder.removeFirst()
      discardModel(pid: evicted, because: .focus, now: model.computedAt)
    }
    return true
  }

  /// Mark `pid`'s stored model as most-recently-used so brief switches across
  /// up to `maxCachedApps` apps keep their models warm.
  mutating func touch(pid: pid_t) {
    guard models[pid] != nil else { return }
    if let idx = lruOrder.firstIndex(of: pid) {
      lruOrder.remove(at: idx)
    }
    lruOrder.append(pid)
  }

  /// Record a focus transition to `activePID`: every other cached model in the
  /// LRU has now been unfocused and is capped to `unfocusedOrLightObservedMaxAgeMs`.
  mutating func noteFocusChanged(to activePID: pid_t) {
    for pid in lruOrder where pid != activePID {
      models[pid]?.wasUnfocused = true
    }
  }

  /// Drop `pid`'s model, remembering why for the next lookup. `cause` names
  /// what asked (`PreparedModelMissContext.cause`).
  mutating func discardModel(
    pid: pid_t, because miss: PreparedModelMiss, cause: String? = nil, now: DispatchTime = .now()
  ) {
    noteAbsence(pid: pid, because: miss, cause: cause, now: now)
    models.removeValue(forKey: pid)
    lruOrder.removeAll { $0 == pid }
  }

  /// Record why `pid` has no model without evicting a warm one that is still
  /// being served stale-while-revalidate.
  mutating func noteAbsenceIfMissing(
    pid: pid_t, because miss: PreparedModelMiss, cause: String? = nil, now: DispatchTime = .now()
  ) {
    guard models[pid] == nil else { return }
    noteAbsence(pid: pid, because: miss, cause: cause, now: now)
  }

  /// The latest discard says why; the absence dates from the one that took
  /// the model, so repeated discards of an app with none keep its start.
  private mutating func noteAbsence(
    pid: pid_t, because miss: PreparedModelMiss, cause: String?, now: DispatchTime
  ) {
    let since = models[pid] == nil ? absences[pid]?.since ?? now : now
    absences[pid] = Absence(miss: miss, since: since, cause: cause)
  }

  func absence(pid: pid_t) -> Absence? {
    absences[pid]
  }

  mutating func remove(pid: pid_t) {
    models.removeValue(forKey: pid)
    lruOrder.removeAll { $0 == pid }
    absences.removeValue(forKey: pid)
    rebuilding.removeValue(forKey: pid)
    queuedAfterRebuild.remove(pid)
  }

  mutating func removeAll() {
    models.removeAll()
    lruOrder.removeAll()
    absences.removeAll()
    rebuilding.removeAll()
    queuedAfterRebuild.removeAll()
  }

  func current(pid: pid_t) -> PreparedModel? {
    models[pid]
  }

  /// `occlusion` is what covers the window now; a model walked under
  /// another cover is a miss.
  func lookup(
    pid: pid_t,
    dirtyToken: UInt64,
    churnToken: UInt64 = 0,
    configRevision: UInt64,
    now: DispatchTime,
    occlusion: WindowSnapshot.OcclusionSignature?,
    allowStaleWhileRevalidating: Bool = false,
    staleFreshnessMs: Int? = nil,
    maxFreshnessMs: Int? = nil
  ) -> PreparedModel? {
    resolve(
      pid: pid, dirtyToken: dirtyToken, churnToken: churnToken, configRevision: configRevision,
      now: now, occlusion: occlusion, allowStaleWhileRevalidating: allowStaleWhileRevalidating,
      staleFreshnessMs: staleFreshnessMs, maxFreshnessMs: maxFreshnessMs
    ).model
  }

  /// The model for `pid` if it is still current, else why it is not. The
  /// checks run in the order the causes arise: no model, then the identities
  /// the walk captured (structural dirty token, churn token, configuration,
  /// occlusion signature), then age.
  ///
  /// Structural mutations (`dirtyToken != model.dirtyToken`) NEVER serve
  /// stale-while-revalidate. `allowStaleWhileRevalidating` applies strictly to
  /// `churnToken` (`AXValueChanged`, `AXTitleChanged`) and maintenance expiry
  /// while a background refresh is pending. Models that have been unfocused or
  /// are constrained by `maxFreshnessMs` (e.g. `lightObservedNotifications`)
  /// are strictly capped in age.
  func resolve(
    pid: pid_t,
    dirtyToken: UInt64,
    churnToken: UInt64 = 0,
    configRevision: UInt64,
    now: DispatchTime,
    occlusion: WindowSnapshot.OcclusionSignature?,
    allowStaleWhileRevalidating: Bool = false,
    staleFreshnessMs: Int? = nil,
    maxFreshnessMs: Int? = nil
  ) -> Resolution {
    guard let model = models[pid] else { return .miss(absences[pid]?.miss ?? .absent) }
    guard model.dirtyToken == dirtyToken else { return .miss(.invalidated) }
    if !allowStaleWhileRevalidating {
      guard model.churnToken == churnToken else { return .miss(.invalidated) }
    }
    guard model.configRevision == configRevision else { return .miss(.config) }
    guard let walked = model.occlusion, walked == occlusion else { return .miss(.occluded) }
    let ageNs =
      now.uptimeNanoseconds >= model.computedAt.uptimeNanoseconds
      ? now.uptimeNanoseconds - model.computedAt.uptimeNanoseconds
      : 0
    let ageMs = Double(ageNs) / 1_000_000
    var hardCapMs: Int? = maxFreshnessMs
    if model.wasUnfocused {
      hardCapMs =
        hardCapMs.map { min($0, Self.unfocusedOrLightObservedMaxAgeMs) }
        ?? Self.unfocusedOrLightObservedMaxAgeMs
    }
    let baseFreshnessMs = hardCapMs.map { min(model.freshnessMs, $0) } ?? model.freshnessMs
    let ceilingMs: Int
    if allowStaleWhileRevalidating, let staleFreshnessMs {
      let cappedStale = hardCapMs.map { min(staleFreshnessMs, $0) } ?? staleFreshnessMs
      // A bumped churn token caps the stale window strictly to `cappedStale`
      // so stale models cannot linger across value/title churn.
      ceilingMs =
        model.churnToken == churnToken
        ? max(baseFreshnessMs, cappedStale)
        : cappedStale
    } else {
      ceilingMs = baseFreshnessMs
    }
    guard ageMs <= Double(ceilingMs) else { return .miss(.expired) }
    return .model(model)
  }

  mutating func beginRebuild(pid: pid_t) -> RebuildTicket? {
    if rebuilding[pid] != nil {
      queuedAfterRebuild.insert(pid)
      return nil
    }
    rebuildGeneration &+= 1
    let ticket = RebuildTicket(pid: pid, generation: rebuildGeneration)
    rebuilding[pid] = ticket
    return ticket
  }

  /// Nil rejects an obsolete completion before it can consume a successor's
  /// waiter, publish a model or re-arm refresh work. False is a current walk
  /// that completed without a queued refresh.
  mutating func finishRebuild(_ ticket: RebuildTicket) -> Bool? {
    guard rebuilding[ticket.pid] == ticket else { return nil }
    rebuilding.removeValue(forKey: ticket.pid)
    return queuedAfterRebuild.remove(ticket.pid) != nil
  }

  func isRebuilding(pid: pid_t) -> Bool {
    rebuilding[pid] != nil
  }
}

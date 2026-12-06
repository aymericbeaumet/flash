import CoreGraphics
import Darwin
import FlashCore
import Foundation

/// Host-side runtime session for a single standalone out-of-process Rust plugin
/// (`manifest.binary`, owning its own `PluginChildConnection`).
///
/// Owns per-plugin lifecycle, handshake, pending RPCs (sending `Frame.cancel`
/// on timeout via `PluginDeadlineWheel`), `state.set`/`state.patch` off-queue
/// catalog preparation, dynamic host-filtered `sub` rules, status retention,
/// `PollScheduler` timers, and optional file watchers.
final class PluginProcess: @unchecked Sendable {
  typealias PollRegistration = PluginWireCodec.DecodedTimer

  // MARK: - Tunables & testability seams

  static var restartWindowAttempts = 5
  static var restartWindowSeconds: TimeInterval = 30
  static var idleBeforePingMs = PluginProtocol.idleBeforePingMs
  static var pingTimeoutMs = PluginProtocol.pingDeadlineMs
  static var queryDeadlineMs = PluginProtocol.queryDeadlineMs
  static var searchDeadlineMs = PluginProtocol.searchDeadlineMs
  static var startupTimeoutSeconds: Int { FlashTunables.pluginStartupTimeoutSeconds }
  static var statusReloadGraceSeconds: TimeInterval = 5
  static var statusRevalidateSeconds: TimeInterval = 5
  static var blueGreenDrainTimeoutMs = 500
  static var snapshotTimeoutMs = PluginProtocol.snapshotDeadlineMs
  static var restartDelaySeconds: (Int) -> Int = { attempt in
    min(10, 1 << max(0, attempt))
  }

  /// Pure event-rule predicate matcher evaluated host-side BEFORE encoding or
  /// queuing any event frame.
  static func matchesRule(_ rule: ProtocolV1.EventRule, event: PluginEvent) -> Bool {
    guard PluginPattern(rule.event).matches(event.name) else { return false }
    if let rulePID = rule.pid {
      let eventPID = event.pid ?? strictPID(event.payload["pid"])
      guard eventPID == rulePID else { return false }
    }
    if let ruleBundle = rule.bundleID {
      let eventBundle = event.bundleID ?? (event.payload["bundle_id"] as? String)
      guard eventBundle == ruleBundle else { return false }
    }
    if let allowed = rule.notifications {
      guard let notification = event.payload["notification"] as? String,
        allowed.contains(notification)
      else { return false }
    }
    return true
  }

  private static func strictPID(_ raw: Any?) -> pid_t? {
    if let pid = raw as? pid_t { return pid > 0 ? pid : nil }
    guard let number = raw as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID(), !CFNumberIsFloatType(number)
    else { return nil }
    return pid_t(exactly: number.int64Value).flatMap { $0 > 0 ? $0 : nil }
  }

  // MARK: - Immutable identity & configuration

  let root: URL
  let manifest: PluginManifest
  let origin: PluginOrigin
  let baseDataDir: URL
  let watchesFiles: Bool
  let sandboxExecPath: String
  let installLogDirectory: URL?
  private let environment: FlashProcessEnvironment
  private let scheduler: PollScheduler
  private(set) var settings: [String: PluginConfigValue]
  var identifier: String { manifest.id }

  var catalogStore: PluginCatalogStore?
  var runningApplicationsProvider: (() -> [[String: Any]])?
  /// Testability seam replacing `HintWindowSnapshot.current` during
  /// commit-time plugin target revalidation.
  var hintWindowSnapshotProvider: (@Sendable (pid_t, CGFloat) -> HintWindowSnapshot?)?
  var onStatusChanged: (() -> Void)?
  var onRawState: ((_ key: String, _ value: ProtocolV1Value) -> Void)?
  var onLiveSourceChanged: ((String) -> Void)?
  var onFilesChanged: (() -> Void)?
  var onSubscriptionsChanged: (() -> Void)?
  /// Fired whenever a running/launching standalone process tears down (crash,
  /// deactivation, unload, or stop) so the host immediately releases resources
  /// owned by that plugin (AX handles, power assertions, parked windows).
  var onProcessTeardown: ((String) -> Void)?
  var onHostRequest:
    (
      (
        _ method: ProtocolV1.MethodTag, _ params: Data,
        _ pluginID: String, _ scope: PluginHostRequestScope,
        _ reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
      ) -> Void
    )?

  /// Testability seam to inject an in-process `PluginChildConnection` (e.g.
  /// `socketpair` fake) for standalone tests without spawning a child binary.
  var standaloneConnectionFactory:
    (
      (_ onEvent: @escaping @Sendable (PluginChildConnection.Event) -> Void) throws
        -> PluginChildConnection
    )?

  // MARK: - Queues & concurrency state

  private let queue: DispatchQueue
  /// Per-plugin serial queue targeting the shared `PluginCatalogStore.prepareQueue`
  /// so `state.set` and `state.patch` preserve strict FIFO order while running
  /// `CandidateFinder.prepare` off both `queue` and `ioQueue`.
  private let catalogPrepareQueue: DispatchQueue
  private let lock = NSLock()
  private let declaredStatusSegments: Set<String>
  private let pushedSources: Set<String>
  private let liveSources: Set<String>

  private var lifecycle = PluginLifecycle()
  private var standaloneChannel: StandaloneChannel?
  private var nextChannelToken: UInt64 = 0
  private var shadowReload: ShadowReload?
  private var drainingChannels: [UInt64: DrainingChannel] = [:]
  private var pluginFilesDigest: PluginReloadCoordinator.PluginFilesDigest?

  private struct ShadowReload {
    let expectedGeneration: UInt64
    let channel: StandaloneChannel
    let mountCallID: UInt64
    let snapshotBytes: Int
    let reason: String
    let completion: ((PluginReloadCoordinator.ReloadOutcome) -> Void)?
  }

  private final class DrainingChannel {
    let channel: StandaloneChannel
    var pending: [UInt64: PendingCall]
    let deadline: PollDeadline

    init(channel: StandaloneChannel, pending: [UInt64: PendingCall], deadline: PollDeadline) {
      self.channel = channel
      self.pending = pending
      self.deadline = deadline
    }
  }

  /// Absolute path to this plugin's standalone binary, refusing symlink escapes.
  var binaryURL: URL? {
    PluginRepository.binaryURL(for: manifest, root: root)
  }

  private var pending: [UInt64: PendingCall] = [:]
  private var inFlightUserCallIDs: Set<UInt64> = []
  private var activeInboundServiceContexts: [UInt64: ProtocolV1.ServiceCallContext] = [:]
  private var hostCallCancelers: [UInt64: () -> Void] = [:]
  private var deferred: [DeferredRequest] = []
  private var inFlightHostRPCs = 0
  private var confirmedPerforms = ConfirmedPerforms()
  private var performedAtLeastOnce = false
  private var logWindowStartNs: UInt64 = 0
  private var logWindowCount = 0

  static let maxDeferredRequests = 64
  static let maxLogMessageBytes = 4_096
  static let maxLogFieldCount = 20
  static let maxLogFieldValueBytes = 512
  static let maxLogsPerWindow = 200
  static let logWindowDurationNs: UInt64 = 10_000_000_000

  // Subscription rules (initially seeded from manifest.listen, replaced by `sub` frames).
  private var eventRules: [ProtocolV1.EventRule]
  private var hasDynamicSub = false

  // Status & demand diagnostics.
  private var statusObserved: Bool
  private var demandSuppressed: Bool
  private var observedStatusSegments: [String]?
  private var deliveredStatusSegments: [String]?
  private var statusSegments: [String: PluginStatusSegment] = [:]
  private var releasedStatusSegments: Set<String> = []
  private var heldStatusSegments: Set<String> = []
  private var retainedReloadStatusSegments: Set<String> = []
  private var statusNotifyPending = false
  private var restartCount = 0
  private var lastError: String?
  private var lastLog: String?

  // Timers & file watchers.
  private var activePolls: [String: PollRegistration] = [:]
  private var firedPolls: Set<String> = []
  private var fileWatchers: [DispatchSourceFileSystemObject] = []
  private var watchedFileSnapshots: [String: WatchedFileSnapshot] = [:]

  private struct WatchedFileSnapshot: Equatable {
    var exists: Bool
    var inode: UInt64
    var mtimeNs: Int64
    var size: Int64

    static func capture(_ url: URL) -> WatchedFileSnapshot {
      var st = stat()
      guard lstat(url.path, &st) == 0 else {
        return WatchedFileSnapshot(exists: false, inode: 0, mtimeNs: 0, size: 0)
      }
      let mtimeNs = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
      return WatchedFileSnapshot(
        exists: true, inode: st.st_ino, mtimeNs: mtimeNs, size: st.st_size)
    }
  }

  private let instanceTag = UUID().uuidString
  private lazy var deadlineWheel = PluginDeadlineWheel<UInt64>(
    id: "core:plugin_rpc:\(manifest.id):\(instanceTag)",
    priority: .high,
    queue: queue,
    scheduler: scheduler)
  private lazy var retryDeadline = PollDeadline(
    "core:plugin_retry:\(manifest.id):\(instanceTag)", priority: .normal, on: queue,
    scheduler: scheduler)
  private lazy var statusRevalidateDeadline = PollDeadline(
    "core:plugin_status_revalidate:\(manifest.id):\(instanceTag)", priority: .normal, on: queue,
    scheduler: scheduler)
  private lazy var statusReloadGraceDeadline = PollDeadline(
    "core:plugin_status_grace:\(manifest.id):\(instanceTag)", priority: .normal, on: queue,
    scheduler: scheduler)
  private lazy var fileReloadDeadline = PollDeadline(
    "core:plugin_file_reload:\(manifest.id):\(instanceTag)", priority: .low, on: queue,
    scheduler: scheduler)
  private lazy var watchedFileDeadline = PollDeadline(
    "core:plugin_watched_file:\(manifest.id):\(instanceTag)", priority: .low, on: queue,
    scheduler: scheduler)
  private lazy var deferredDeadline = PollDeadline(
    "core:plugin_deferred:\(manifest.id):\(instanceTag)", priority: .high, on: queue,
    scheduler: scheduler)
  private lazy var shadowMountDeadline = PollDeadline(
    "core:plugin_shadow_mount:\(manifest.id):\(instanceTag)", priority: .high, on: queue,
    scheduler: scheduler)

  private struct PendingCall {
    let method: ProtocolV1.MethodTag
    let startedAt: DispatchTime
    let trace: String?
    let settleOnStop: Bool
    let completion: (ProtocolV1.ReplyOutcome?) -> Void
  }

  private struct DeferredRequest {
    let deadline: DispatchTime
    let run: () -> Void
    let cancel: () -> Void
  }

  init(
    root: URL,
    manifest: PluginManifest,
    origin: PluginOrigin,
    baseDataDir: URL,
    watchFiles: Bool = false,
    settings: [String: PluginConfigValue] = [:],
    statusObserved: Bool = true,
    demandSuppressed: Bool = false,
    observedStatusSegments: Set<String>? = nil,
    environment: FlashProcessEnvironment = .shared,
    sandboxExecPath: String = PluginSandbox.sandboxExecPath,
    installLogDirectory: URL? = nil,
    scheduler: PollScheduler = .shared
  ) {
    self.root = root
    self.manifest = manifest
    self.origin = origin
    self.baseDataDir = baseDataDir
    self.watchesFiles = watchFiles
    self.environment = environment
    self.sandboxExecPath = sandboxExecPath
    self.installLogDirectory = installLogDirectory
    self.scheduler = scheduler
    self.settings = settings
    self.statusObserved = statusObserved
    self.demandSuppressed = demandSuppressed
    self.declaredStatusSegments = Set(manifest.status)
    self.pushedSources = Set(manifest.pushedSources)
    self.liveSources = Set(manifest.sources.filter { $0.live != nil }.map(\.name))
    self.eventRules = manifest.listen.map { ProtocolV1.EventRule(event: $0) }
    self.observedStatusSegments = observedStatusSegments.map {
      Self.statusObservedSegments($0, declared: manifest.status)
    }
    self.queue = DispatchQueue(label: "flash.plugin.\(manifest.id)", qos: .userInitiated)
    self.catalogPrepareQueue = DispatchQueue(
      label: "flash.plugin.catalog.prepare.\(manifest.id)",
      target: PluginCatalogStore.prepareQueue)
  }

  /// True when this plugin's current activation policy requires spawning at startup.
  var wantsStartAtLaunch: Bool {
    lock.lock()
    defer { lock.unlock() }
    return spawnsAtStartLocked()
  }

  /// Live settings update without restarting the process when sandbox,
  /// `fs_read_settings`, and `fetch_settings` are unchanged. Also refreshes
  /// `watch_settings` file watchers.
  func updateSettings(_ newSettings: [String: PluginConfigValue]) {
    queue.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.settings = newSettings
      let isRunning = self.lifecycle.state == .running
      self.lock.unlock()
      self.installFileWatchersOnQueue()
      guard isRunning, let channel = self.activeChannel() else { return }
      let payload = ProtocolV1Value.object(PluginWireCodec.encodeConfig(newSettings))
      _ = channel.send(
        .event(name: HostEvent.configChanged.rawValue, payload: payload),
        coalescingKey: PluginProtocol.coalescingKey(
          eventName: HostEvent.configChanged.rawValue, pid: nil, notification: nil))
    }
  }

  // MARK: - ManagedPlugin lifecycle & queries

  var requiredAppItemKinds: [HostAppItemKind] { manifest.appItemsKinds }

  func listens(to name: String) -> Bool {
    if let cap = HostEvent(rawValue: name)?.requiredCapability, !manifest.capabilities.contains(cap)
    {
      return false
    }
    lock.lock()
    let rules = eventRules
    lock.unlock()
    return rules.contains { PluginPattern($0.event).matches(name) }
  }

  func matchesEvent(_ event: PluginEvent) -> Bool {
    if let cap = HostEvent(rawValue: event.name)?.requiredCapability,
      !manifest.capabilities.contains(cap)
    {
      return false
    }
    lock.lock()
    let rules = eventRules
    lock.unlock()
    return rules.contains { Self.matchesRule($0, event: event) }
  }

  func start() {
    queue.async { [weak self] in
      guard let self else { return }
      self.installFileWatchersOnQueue()
      self.applyLifecycle(.start(resident: self.spawnsAtStartLocked()))
    }
  }

  func stopAndWait(reason: String = "stop") {
    var connsToStop: [PluginChildConnection] = []
    queue.sync {
      self.removeFileWatchers()
      self.fileReloadDeadline.cancel()
      self.watchedFileDeadline.cancel()
      self.deferredDeadline.cancel()
      self.retryDeadline.cancel()
      self.statusRevalidateDeadline.cancel()
      self.statusReloadGraceDeadline.cancel()
      self.shadowMountDeadline.cancel()
      self.clearPollsOnQueue()
      self.failAllPendingOnQueue()
      self.cancelDeferredOnQueue()
      let cancelers = Array(self.hostCallCancelers.values)
      self.hostCallCancelers.removeAll()
      for cancel in cancelers { cancel() }
      self.activeInboundServiceContexts.removeAll()
      if let shadow = self.shadowReload {
        self.shadowReload = nil
        connsToStop.append(shadow.channel.connection)
        shadow.completion?(.rolledBack(reason: "stopped"))
      }
      for (_, draining) in self.drainingChannels {
        draining.deadline.cancel()
        for (_, call) in draining.pending where call.settleOnStop {
          call.completion(nil)
        }
        draining.pending.removeAll()
        connsToStop.append(draining.channel.connection)
      }
      self.drainingChannels.removeAll()
      self.lock.lock()
      _ = self.lifecycle.transition(
        .stop, now: Date().timeIntervalSinceReferenceDate,
        restartLimit: Self.restartWindowAttempts,
        restartWindow: Self.restartWindowSeconds,
        restartDelay: Self.restartDelaySeconds)
      self.statusSegments.removeAll()
      self.heldStatusSegments.removeAll()
      self.releasedStatusSegments.removeAll()
      self.retainedReloadStatusSegments.removeAll()
      if let conn = self.standaloneChannel?.connection {
        connsToStop.append(conn)
      }
      self.standaloneChannel = nil
      self.lock.unlock()
      PluginLivenessSweep.shared.leave(self)
    }
    for conn in connsToStop {
      FlashLog.debug(
        "[plugin] stopping standalone process", fields: ["id": manifest.id, "reason": reason])
      conn.shutdownAndWait()
    }
  }

  func reload(reason: String) {
    queue.async { [weak self] in
      guard let self else { return }
      FlashLog.info("[plugin] reloading", fields: ["id": self.manifest.id, "reason": reason])
      let resident = self.spawnsAtStartLocked()
      self.lock.lock()
      self.restartCount += 1
      if resident, !self.statusSegments.isEmpty {
        self.retainedReloadStatusSegments = Set(self.statusSegments.keys)
      }
      self.lock.unlock()
      self.applyLifecycle(.reload(resident: resident))
    }
  }

  /// Zero-drop blue-green dynamic reload for a running plugin:
  /// 1. Captures optional bounded state via `plugin.snapshot` (`<= 256 KiB`, 200 ms).
  /// 2. Spawns shadow Generation N+1 and mounts it with the snapshot while Gen N
  ///    keeps serving live requests.
  /// 3. On mount success, atomically swaps the active channel, retains status
  ///    segments across the transition (zero bar flicker), drains Gen N's
  ///    in-flight RPCs up to `blueGreenDrainTimeoutMs`, and closes Gen N (`SHUT_WR`).
  /// 4. On shadow spawn/mount failure, rolls back automatically leaving Gen N live.
  ///
  /// When the plugin is not currently `.running`, falls back to standard `reload`.
  func blueGreenReload(
    reason: String,
    completion: ((PluginReloadCoordinator.ReloadOutcome) -> Void)? = nil
  ) {
    let finish: (PluginReloadCoordinator.ReloadOutcome) -> Void = { outcome in
      guard let completion else { return }
      DispatchQueue.main.async { completion(outcome) }
    }
    queue.async { [weak self] in
      guard let self else {
        finish(.skipped(reason: "deallocated"))
        return
      }
      self.lock.lock()
      let state = self.lifecycle.state
      let expectedGen = self.lifecycle.generation
      self.lock.unlock()

      guard state == .running, self.standaloneChannel != nil,
        !self.manifest.capabilities.contains(.networkListen)
      else {
        self.reload(reason: reason)
        finish(.restarted)
        return
      }
      guard self.shadowReload == nil else {
        finish(.skipped(reason: "reload already in progress"))
        return
      }
      FlashLog.info(
        "[plugin] blue-green reload started", fields: ["id": self.manifest.id, "reason": reason])

      // Step 1: capture optional snapshot from current running generation.
      self.sendCallOnQueue(
        method: .pluginSnapshot,
        params: Data(),
        timeoutMs: Self.snapshotTimeoutMs,
        trace: nil
      ) { [weak self] outcome in
        guard let self else {
          finish(.skipped(reason: "deallocated"))
          return
        }
        guard self.currentGeneration() == expectedGen, self.isRunningOnQueue() else {
          finish(.skipped(reason: "generation changed during snapshot"))
          return
        }
        var snapshot: Data?
        if case .ok(let data) = outcome,
          let reply = try? ProtocolV1.PluginSnapshotReply.decodeBinary(data)
        {
          snapshot = PluginReloadCoordinator.validateSnapshot(
            reply.state, pluginID: self.manifest.id)
        }
        self.launchShadowOnQueue(
          expectedGeneration: expectedGen, snapshot: snapshot, reason: reason, completion: finish)
      }
    }
  }

  /// Explicitly activate a loaded plugin (e.g. `flash plugins load --id=<id>`),
  /// waking it even when dormant, idle, stopped, or previously failed.
  func forceLoad() {
    queue.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.demandSuppressed = false
      let effects = self.lifecycle.forceActivate()
      self.lock.unlock()
      self.installFileWatchersOnQueue()
      self.executeLifecycleEffectsOnQueue(effects, event: .activate)
    }
  }

  /// Explicitly unload a running plugin back to `.idle` without changing
  /// `flash.toml` (e.g. `flash plugins unload --id=<id>`).
  func forceUnload() {
    queue.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.performedAtLeastOnce = false
      let state = self.lifecycle.state
      self.lock.unlock()
      guard state == .running || state == .launching || state == .installing || state == .backoff
      else { return }
      FlashLog.info("[plugin] manually unloading plugin", fields: ["id": self.manifest.id])
      self.applyLifecycle(.deactivate)
      self.notifyStatus()
    }
  }

  func reportDefinitionError(_ message: String) {
    queue.async { [weak self] in
      guard let self else { return }
      self.setLastError(message)
      self.notifyStatus()
    }
  }

  func setStatusObserved(_ observed: Bool) {
    queue.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let wasObserved = self.statusObserved
      self.statusObserved = observed
      let state = self.lifecycle.state
      let performed = self.performedAtLeastOnce
      self.lock.unlock()
      guard wasObserved != observed else { return }
      if self.manifest.isStatusBound {
        if observed && state == .idle {
          self.applyLifecycle(.activate)
        } else if !observed && !performed && (state == .running || state == .launching) {
          self.applyLifecycle(.deactivate)
        }
      }
      self.notifyStatus()
    }
  }

  /// Updates `DemandGraph` dormancy suppression for app-scoped plugins (e.g.
  /// `only_bundle_ids` / `only_terminals` while none of their target apps is
  /// running). Wakes an idle plugin as soon as demand appears, and deactivates
  /// one with no active demand that hasn't been explicitly performed.
  func setDemandSuppressed(_ suppressed: Bool) {
    queue.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let wasSuppressed = self.demandSuppressed
      self.demandSuppressed = suppressed
      let state = self.lifecycle.state
      let performed = self.performedAtLeastOnce
      let wantsResident = self.manifest.activation(statusObserved: self.statusObserved)
        .spawnsAtStart
      self.lock.unlock()
      guard wasSuppressed != suppressed else { return }
      if !suppressed && wantsResident && state == .idle {
        self.applyLifecycle(.activate)
      } else if suppressed && !performed && (state == .running || state == .launching) {
        self.applyLifecycle(.deactivate)
      }
      self.notifyStatus()
    }
  }

  /// Evicts an idle on-demand plugin whose `idle_ttl_ms` countdown expired,
  /// returning it cleanly to `.idle` (zero spawned process, zero RAM) so a
  /// future `perform` or `search` re-activates it transparently.
  func evictForIdle() {
    queue.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let state = self.lifecycle.state
      self.performedAtLeastOnce = false
      self.lock.unlock()
      guard state == .running || state == .launching else { return }
      FlashLog.info("[plugin] evicting idle plugin", fields: ["id": self.manifest.id])
      self.applyLifecycle(.deactivate)
      self.notifyStatus()
    }
  }

  func setObservedStatusSegments(_ observed: Set<String>) {
    let segments = Self.statusObservedSegments(observed, declared: manifest.status)
    lock.lock()
    let changed = observedStatusSegments != segments
    let shownAgain = heldStatusSegments.intersection(segments).subtracting(
      observedStatusSegments ?? [])
    releasedStatusSegments.formUnion(observedStatusSegments ?? [])
    releasedStatusSegments.subtract(segments)
    observedStatusSegments = segments
    lock.unlock()
    guard changed else { return }
    queue.async { [weak self] in
      guard let self else { return }
      if !shownAgain.isEmpty { self.armStatusRevalidationOnQueue() }
      self.deliverObservedStatusSegmentsOnQueue()
    }
  }

  func setLogLevel(_ level: ProtocolV1.LogLevel) {
    queue.async { [weak self] in
      guard let self, self.isRunningOnQueue(), let channel = self.activeChannel() else { return }
      let payload = ProtocolV1Value.object(["level": .string(level.rawValue)])
      _ = channel.send(
        .event(name: HostEvent.logLevelChanged.rawValue, payload: payload),
        coalescingKey: PluginProtocol.coalescingKey(
          eventName: HostEvent.logLevelChanged.rawValue, pid: nil, notification: nil))
    }
  }

  func sendEvent(_ event: PluginEvent) {
    guard matchesEvent(event) else { return }
    queue.async { [weak self] in
      guard let self, self.isRunningOnQueue(), let channel = self.activeChannel() else { return }
      let payload = event.wireValue ?? PluginWireCodec.encodeAnyObject(event.wirePayload)
      let key = PluginProtocol.coalescingKey(
        eventName: event.name,
        pid: event.pid ?? Self.strictPID(event.payload["pid"]),
        notification: event.payload["notification"] as? String)
      _ = channel.send(
        .event(name: event.name, payload: payload),
        coalescingKey: key)
    }
  }

  func drainLifecycleQueue() {
    queue.sync {}
  }

  func runtimeStateSnapshot() -> PluginRuntimeState {
    lock.lock()
    defer { lock.unlock() }
    return lifecycle.runtimeState
  }

  func statusSnapshot() -> PluginStatus {
    let channel = activeChannel()
    let usage = channel?.sampleResourceUsage()
    lock.lock()
    let state = lifecycle.runtimeState
    let restartCount = self.restartCount
    let lastError = self.lastError
    let lastLog = self.lastLog
    let segments = self.statusSegments
    let activation = manifest.activation(statusObserved: statusObserved)
    lock.unlock()
    return PluginStatus(
      id: manifest.id,
      name: manifest.name,
      version: manifest.version,
      description: manifest.description,
      origin: origin.label,
      root: root.path,
      state: state.rawValue,
      activation: activation.rawValue,
      pid: channel?.pid.map(Int.init),
      startedAtUnixMs: channel?.startedAt.map { Int64($0.timeIntervalSince1970 * 1000) },
      sourceCount: manifest.sources.count,
      commandCount: manifest.pluginCommands.count,
      restartCount: restartCount,
      lastError: lastError,
      lastLog: lastLog,
      cpuTimeMs: usage?.cpuTimeMs,
      memoryBytes: usage?.memoryBytes,
      onlyBundleIDs: manifest.onlyBundleIDs,
      priority: manifest.priority,
      commands: manifest.pluginCommands,
      statusSegments: segments.mapValues(\.debugText))
  }

  func statusBarInfo() -> PluginStatusBarInfo {
    let timing = activeChannel()?.spawnTiming
    lock.lock()
    let state = lifecycle.runtimeState
    let hasError = state == .failed || lastError != nil
    let segments = statusSegments
    let held = heldStatusSegments
    lock.unlock()
    return PluginStatusBarInfo(
      id: manifest.id,
      state: state.rawValue,
      hasError: hasError,
      statusSegments: segments,
      heldStatusSegments: held,
      lastSpawn: timing)
  }

  // MARK: - Outbound RPCs (perform, items.query, hints.collect, hints.validate, hints.text_grid)

  func perform(
    _ request: ProtocolV1.PerformParams,
    timeoutMs: Int? = nil,
    completion: @escaping (PluginPerformOutcome) -> Void
  ) {
    let trace = Trace.current
    let finish: (PluginPerformOutcome) -> Void = { outcome in
      DispatchQueue.main.async {
        Trace.run(in: trace) { completion(outcome) }
      }
    }
    let confirmed: Bool = {
      switch request {
      case .resolve(_, let c, _, _): return c == true
      case .command(_, _, _, _, _, let c, _, _): return c == true
      case .navigate, .rowAction: return false
      }
    }()
    let budgetMs = timeoutMs ?? PluginProtocol.performDeadlineMs
    let startupBudgetMs = Self.startupTimeoutSeconds * 1_000

    queue.async { [weak self] in
      guard let self else {
        finish(.unhandled)
        return
      }
      guard self.manifest.hasRuntimeProcess else {
        finish(.unhandled)
        return
      }
      self.lock.lock()
      self.performedAtLeastOnce = true
      let state = self.lifecycle.state
      let onDemand =
        self.demandSuppressed
        || self.manifest.activation(statusObserved: self.statusObserved) == .onDemand
      self.lock.unlock()

      let dispatchNow = { [weak self] in
        guard let self else {
          finish(.failed("plugin stopped"))
          return
        }
        let encoded = request.encodeBinary()
        var confirmToken: UInt64?
        if confirmed {
          self.lock.lock()
          confirmToken = self.confirmedPerforms.begin()
          self.lock.unlock()
        }
        self.sendCallOnQueue(
          method: .perform,
          params: encoded,
          timeoutMs: budgetMs,
          trace: trace?.text
        ) { [weak self] outcome in
          if let token = confirmToken, let self {
            self.lock.lock()
            self.confirmedPerforms.end(token)
            self.lock.unlock()
          }
          guard let outcome else {
            finish(.failed("no reply within the perform deadline"))
            return
          }
          finish(PluginWireCodec.performOutcome(from: outcome))
        }
      }

      switch PluginLifecycle.performRoute(state: state, onDemand: onDemand) {
      case .dispatch:
        dispatchNow()
      case .unhandled:
        finish(.unhandled)
      case .wait:
        let deadline = DispatchTime.now() + .milliseconds(budgetMs)
        self.enqueueDeferredOnQueue(
          deadline: deadline, run: dispatchNow,
          cancel: { finish(.unhandled) })
      case .waitAndActivate:
        let deadline = DispatchTime.now() + .milliseconds(budgetMs + startupBudgetMs)
        self.enqueueDeferredOnQueue(
          deadline: deadline, run: dispatchNow,
          cancel: { finish(.unhandled) })
        self.applyLifecycle(.activate)
      }
    }
  }

  func perform(
    kind: String,
    params: [String: Any],
    confirmed: Bool,
    timeoutMs: Int?,
    completion: @escaping (PluginPerformOutcome) -> Void
  ) {
    let request: ProtocolV1.PerformParams
    switch kind {
    case "navigate":
      guard let url = params["url"] as? String else {
        DispatchQueue.main.async { completion(.failed("missing url")) }
        return
      }
      request = .navigate(url: url)
    case "command":
      let command = params["command"] as? String ?? ""
      let subcommand = params["subcommand"] as? String ?? ""
      let args = params["args"] as? [String] ?? []
      let count = (params["count"] as? Int).flatMap { $0 > 1 ? UInt32($0) : nil }
      var ctx: ProtocolV1.PerformContext?
      if let rawCtx = params["context"] as? [String: Any],
        let bundleID = rawCtx["bundle_id"] as? String,
        let pid = Self.strictPID(rawCtx["pid"])
      {
        var frame: ProtocolV1.Rect?
        if let f = rawCtx["front_window_frame"] as? [String: Any],
          let x = f["x"] as? Double, let y = f["y"] as? Double,
          let w = f["width"] as? Double, let h = f["height"] as? Double
        {
          frame = ProtocolV1.Rect(x: x, y: y, width: w, height: h)
        }
        ctx = ProtocolV1.PerformContext(bundleID: bundleID, pid: pid, frontWindowFrame: frame)
      }
      let variant = (params["variant"] as? String).flatMap(ProtocolV1.SubmitVariant.init(rawValue:))
      let targetPID = Self.strictPID(params["target_pid"])
      request = .command(
        command: command, subcommand: subcommand, args: args, context: ctx, count: count,
        confirmed: confirmed ? true : nil, variant: variant, targetPID: targetPID)
    case "resolve":
      let row = params["row"] as? [String: Any] ?? [:]
      let title = row["title"] as? String ?? ""
      let source = row["source"] as? String
      let url = row["url"] as? String
      let metadata = row["metadata"] as? [String: String]
      let confirm = row["confirm"] as? String
      let id = metadata?[CandidateMetadataKey.itemID] ?? url ?? title
      let variant = (params["variant"] as? String).flatMap(ProtocolV1.SubmitVariant.init(rawValue:))
      let targetPID = Self.strictPID(params["target_pid"])
      request = .resolve(
        item: ProtocolV1.Item(
          id: id, source: source, title: title, url: url, metadata: metadata, confirm: confirm),
        confirmed: confirmed ? true : nil, variant: variant, targetPID: targetPID)
    default:
      DispatchQueue.main.async { completion(.failed("unknown perform kind \(kind)")) }
      return
    }
    perform(request, timeoutMs: timeoutMs, completion: completion)
  }

  func search(
    source: String,
    query: String,
    scoped: Bool,
    completion: @escaping ([Candidate]) -> Void
  ) {
    let trace = Trace.current
    let finish: ([Candidate]) -> Void = { rows in
      DispatchQueue.main.async {
        Trace.run(in: trace) { completion(rows) }
      }
    }
    let timeoutMs = Self.searchDeadlineMs
    let descriptor = manifest.sources.first { $0.name == source }
    queue.async { [weak self] in
      guard let self else {
        finish([])
        return
      }
      self.lock.lock()
      let state = self.lifecycle.state
      let onDemand =
        self.demandSuppressed
        || self.manifest.activation(statusObserved: self.statusObserved) == .onDemand
      self.lock.unlock()

      let runSearch = { [weak self] in
        guard let self else {
          finish([])
          return
        }
        let encoded = ProtocolV1.ItemsQueryParams(source: source, query: query, scoped: scoped)
          .encodeBinary()
        self.sendCallOnQueue(
          method: .itemsQuery,
          params: encoded,
          timeoutMs: timeoutMs,
          trace: trace?.text
        ) { outcome in
          guard let outcome,
            let rows = PluginWireCodec.searchRows(
              from: outcome, source: source, sourceID: "plugin:\(self.manifest.id)",
              descriptor: descriptor)
          else {
            finish([])
            return
          }
          finish(CandidateFinder.prepare(rows))
        }
      }

      switch PluginLifecycle.performRoute(state: state, onDemand: onDemand) {
      case .dispatch:
        runSearch()
      case .wait:
        self.enqueueDeferredOnQueue(
          deadline: DispatchTime.now()
            + .milliseconds(timeoutMs + Self.startupTimeoutSeconds * 1_000),
          run: runSearch, cancel: { finish([]) })
      case .waitAndActivate:
        self.enqueueDeferredOnQueue(
          deadline: DispatchTime.now()
            + .milliseconds(timeoutMs + Self.startupTimeoutSeconds * 1_000),
          run: runSearch, cancel: { finish([]) })
        self.applyLifecycle(.activate)
      case .unhandled:
        finish([])
      }
    }
  }

  func evaluate(
    _ request: QueryEvaluationRequest,
    completion: @escaping ([Candidate]) -> Void
  ) {
    let trace = Trace.current
    let finish: ([Candidate]) -> Void = { rows in
      DispatchQueue.main.async {
        Trace.run(in: trace) { completion(rows) }
      }
    }
    queue.async { [weak self] in
      guard let self, self.isRunningOnQueue() else {
        finish([])
        return
      }
      let encoded = ProtocolV1.ItemsQueryParams(source: nil, query: request.text).encodeBinary()
      self.sendCallOnQueue(
        method: .itemsQuery,
        params: encoded,
        timeoutMs: Self.queryDeadlineMs,
        trace: trace?.text
      ) { outcome in
        guard let outcome,
          let rows = PluginWireCodec.queryAnswers(
            from: outcome, sourceID: "plugin:\(self.manifest.id)", source: self.manifest.id)
        else {
          finish([])
          return
        }
        finish(CandidateFinder.prepare(rows))
      }
    }
  }

  func discoverTargets(context: AppContext, timeout: TimeInterval, resolveAtCommit: Bool)
    -> [JumpTarget]
  {
    let sem = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: [JumpTarget] = []
    discoverTargets(context: context, timeout: timeout, resolveAtCommit: resolveAtCommit) {
      targets in
      result = targets
      sem.signal()
    }
    _ = sem.wait(timeout: .now() + timeout + 0.1)
    return result
  }

  func discoverTargets(
    context: AppContext,
    timeout: TimeInterval,
    resolveAtCommit: Bool,
    completion: @escaping ([JumpTarget]) -> Void
  ) {
    let trace = Trace.current
    let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
    let window =
      resolveAtCommit
      ? currentHintWindowSnapshot(pid: context.processID, primaryHeight: primaryHeight) : nil
    let timeoutMs = max(1, min(Int((timeout * 1_000).rounded()), PluginProtocol.hintsDeadlineMs))
    queue.async { [weak self] in
      guard let self, self.isRunningOnQueue() else {
        completion([])
        return
      }
      let encoded = PluginWireCodec.hintsCollectParams(from: context).encodeBinary()
      self.sendCallOnQueue(
        method: .hintsCollect,
        params: encoded,
        timeoutMs: timeoutMs,
        trace: trace?.text
      ) { outcome in
        guard let outcome,
          let wire = PluginWireCodec.hintTargets(
            from: outcome, sourceID: "plugin:\(self.manifest.id)", contextPID: context.processID)
        else {
          completion([])
          return
        }
        let targets = wire.map {
          self.hostJumpTarget(
            from: $0, context: context, window: window, primaryHeight: primaryHeight,
            timeout: timeout, resolveAtCommit: resolveAtCommit)
        }
        completion(targets)
      }
    }
  }

  private func validateTarget(
    context: AppContext, targetID: String, timeout: TimeInterval
  ) -> PluginWireCodec.HintValidationResult {
    let sem = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: PluginWireCodec.HintValidationResult = .failed
    let timeoutMs = max(1, min(Int((timeout * 1_000).rounded()), PluginProtocol.hintsDeadlineMs))
    let trace = Trace.current?.text
    queue.async { [weak self] in
      guard let self, self.isRunningOnQueue() else {
        sem.signal()
        return
      }
      let encoded = PluginWireCodec.hintsValidateParams(from: context, targetID: targetID)
        .encodeBinary()
      self.sendCallOnQueue(
        method: .hintsValidate,
        params: encoded,
        timeoutMs: timeoutMs,
        trace: trace
      ) { outcome in
        if let outcome {
          result = PluginWireCodec.hintValidation(from: outcome)
        } else {
          result = .failed
        }
        sem.signal()
      }
    }
    _ = sem.wait(timeout: .now() + timeout + 0.1)
    return result
  }

  private func currentHintWindowSnapshot(pid: pid_t, primaryHeight: CGFloat) -> HintWindowSnapshot?
  {
    if let provider = hintWindowSnapshotProvider {
      return provider(pid, primaryHeight)
    }
    return HintWindowSnapshot.current(pid: pid, primaryHeight: primaryHeight)
  }

  /// Materialise a wire-format target as host-owned geometry and semantics.
  /// Hint activation is never delegated back to the plugin: the host posts a
  /// real mouse event to the owning app for every committed target, and
  /// revalidates the target's live window & frame at commit when
  /// `resolveAtCommit` is true (preferring fast `hints.validate`, falling back
  /// to full `hints.collect` only when the plugin returns `unhandled`).
  private func hostJumpTarget(
    from wire: PluginWireTarget, context: AppContext, window: HintWindowSnapshot?,
    primaryHeight: CGFloat, timeout: TimeInterval, resolveAtCommit: Bool
  ) -> JumpTarget {
    let captured = wire.capturedTarget(contextPID: context.processID)
    guard resolveAtCommit else { return captured }
    return JumpTarget(
      id: captured.id, frame: captured.frame, role: captured.role,
      accessibilityLabel: captured.accessibilityLabel, url: captured.url,
      contextID: captured.contextID, pid: captured.pid,
      resolveClickPoint: { [weak self] preferred in
        guard let self, let window, window.frame == context.frontWindowFrame,
          let current = self.currentHintWindowSnapshot(
            pid: context.processID, primaryHeight: primaryHeight),
          current.number == window.number, current.layer == window.layer
        else { return nil }
        let currentContext = AppContext(
          bundleIdentifier: context.bundleIdentifier, processID: context.processID,
          runningApp: context.runningApp, frontWindowFrame: current.frame,
          allScreensFrame: context.allScreensFrame, displays: context.displays)
        switch self.validateTarget(context: currentContext, targetID: captured.id, timeout: timeout)
        {
        case .valid(let liveFrame):
          guard
            self.currentHintWindowSnapshot(pid: context.processID, primaryHeight: primaryHeight)
              == current
          else { return nil }
          let updated = JumpTarget(
            id: captured.id,
            frame: liveFrame ?? captured.frame,
            role: captured.role,
            accessibilityLabel: captured.accessibilityLabel,
            url: captured.url,
            contextID: captured.contextID,
            pid: captured.pid,
            isTextInput: captured.isTextInput,
            priority: captured.priority,
            providerID: captured.providerID)
          return captured.matchingClickPoint(preferred: preferred, among: [updated])
        case .invalid, .failed:
          return nil
        case .unhandled:
          let live = self.discoverTargets(
            context: currentContext, timeout: timeout, resolveAtCommit: false)
          guard
            self.currentHintWindowSnapshot(pid: context.processID, primaryHeight: primaryHeight)
              == current
          else { return nil }
          return captured.matchingClickPoint(preferred: preferred, among: live)
        }
      },
      isTextInput: captured.isTextInput, priority: captured.priority,
      providerID: captured.providerID)
  }

  func textGrid(context: AppContext, completion: @escaping (PluginTextGrid?) -> Void) {
    let trace = Trace.current
    let finish: (PluginTextGrid?) -> Void = { grid in
      DispatchQueue.main.async {
        Trace.run(in: trace) { completion(grid) }
      }
    }
    queue.async { [weak self] in
      guard let self, self.isRunningOnQueue() else {
        finish(nil)
        return
      }
      let encoded = PluginWireCodec.hintsTextGridParams(from: context).encodeBinary()
      self.sendCallOnQueue(
        method: .hintsTextGrid,
        params: encoded,
        timeoutMs: PluginProtocol.textGridDeadlineMs,
        trace: trace?.text
      ) { outcome in
        guard let outcome else {
          finish(nil)
          return
        }
        finish(PluginWireCodec.textGrid(from: outcome))
      }
    }
  }

  /// Self-diagnostic probe (`doctor.check`) invoked by `flash resident doctor`.
  /// Only probes an already-running process (never wakes dormant plugins).
  func doctorCheck(
    timeoutMs: Int = PluginProtocol.doctorDeadlineMs,
    completion: @escaping (ProtocolV1.DoctorCheckReply?) -> Void
  ) {
    queue.async { [weak self] in
      guard let self, self.isRunningOnQueue() else {
        completion(nil)
        return
      }
      self.sendCallOnQueue(
        method: .doctorCheck,
        params: Data(),
        timeoutMs: timeoutMs,
        trace: nil
      ) { outcome in
        guard case .ok(let data)? = outcome,
          let reply = try? ProtocolV1.DoctorCheckReply.decodeBinary(data)
        else {
          completion(nil)
          return
        }
        completion(reply)
      }
    }
  }

  /// Host-mediated peer service invocation (`service.call`), preserving
  /// `ServiceCallContext` for nested downstream calls and returning a cancel
  /// closure that propagates `Frame.cancel` and tears down any child calls.
  @discardableResult
  func invokeService(
    _ params: ProtocolV1.ServiceCallParams,
    timeoutMs: Int,
    completion: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) -> () -> Void {
    let trace = Trace.current?.text
    let stateLock = NSLock()
    nonisolated(unsafe) var settled = false
    nonisolated(unsafe) var dispatchedCallID: UInt64?
    let finish: (ProtocolV1.ReplyOutcome) -> Void = { outcome in
      stateLock.lock()
      let shouldDeliver = !settled
      settled = true
      stateLock.unlock()
      if shouldDeliver { completion(outcome) }
    }

    let budgetMs = max(1, min(timeoutMs, PluginProtocol.performDeadlineMs))
    let startupBudgetMs = Self.startupTimeoutSeconds * 1_000

    queue.async { [weak self] in
      guard let self else {
        finish(.error("plugin deallocated"))
        return
      }
      stateLock.lock()
      let alreadyCancelled = settled
      stateLock.unlock()
      guard !alreadyCancelled else { return }

      self.lock.lock()
      let state = self.lifecycle.state
      let onDemand =
        self.demandSuppressed
        || self.manifest.activation(statusObserved: self.statusObserved) == .onDemand
      self.lock.unlock()

      let dispatchNow = { [weak self] in
        guard let self else {
          finish(.error("plugin deallocated"))
          return
        }
        stateLock.lock()
        let isDone = settled
        stateLock.unlock()
        guard !isDone else { return }

        guard let channel = self.activeChannel() else {
          finish(.error(PluginProtocol.hostClosedError))
          return
        }
        let callID = channel.nextRequestID()
        stateLock.lock()
        dispatchedCallID = callID
        stateLock.unlock()

        let isHostUserCall = params.context.origin == ServiceRegistry.hostOrigin
        self.lock.lock()
        self.activeInboundServiceContexts[callID] = params.context
        if isHostUserCall { self.inFlightUserCallIDs.insert(callID) }
        self.lock.unlock()

        let encoded = params.encodeBinary()
        self.pending[callID] = PendingCall(
          method: .serviceCall, startedAt: DispatchTime.now(), trace: trace, settleOnStop: true
        ) { [weak self] outcome in
          self?.lock.lock()
          self?.activeInboundServiceContexts.removeValue(forKey: callID)
          if isHostUserCall { self?.inFlightUserCallIDs.remove(callID) }
          self?.lock.unlock()
          if let outcome {
            finish(outcome)
          } else {
            finish(.error(PluginProtocol.deadlineExceededError))
          }
        }
        self.deadlineWheel.schedule(id: callID, afterMs: budgetMs) { [weak self] in
          guard let self, let call = self.pending.removeValue(forKey: callID) else { return }
          self.lock.lock()
          self.activeInboundServiceContexts.removeValue(forKey: callID)
          if isHostUserCall { self.inFlightUserCallIDs.remove(callID) }
          self.lock.unlock()
          self.activeChannel()?.sendCancel(id: callID)
          call.completion(nil)
        }
        let frame = ProtocolV1.Frame.call(
          id: callID, method: .serviceCall, deadlineMs: UInt64(budgetMs), trace: trace,
          params: encoded)
        if !channel.send(frame, coalescingKey: nil) {
          if let call = self.pending.removeValue(forKey: callID) {
            self.deadlineWheel.cancel(id: callID)
            self.lock.lock()
            self.activeInboundServiceContexts.removeValue(forKey: callID)
            if isHostUserCall { self.inFlightUserCallIDs.remove(callID) }
            self.lock.unlock()
            call.completion(nil)
          }
        }
      }

      switch PluginLifecycle.performRoute(state: state, onDemand: onDemand) {
      case .dispatch:
        dispatchNow()
      case .unhandled:
        finish(.error("plugin '\(self.manifest.id)' is unavailable"))
      case .wait:
        let deadline = DispatchTime.now() + .milliseconds(budgetMs)
        self.enqueueDeferredOnQueue(
          deadline: deadline, run: dispatchNow,
          cancel: { finish(.error(PluginProtocol.deadlineExceededError)) })
      case .waitAndActivate:
        let deadline = DispatchTime.now() + .milliseconds(budgetMs + startupBudgetMs)
        self.enqueueDeferredOnQueue(
          deadline: deadline, run: dispatchNow,
          cancel: { finish(.error(PluginProtocol.deadlineExceededError)) })
        self.applyLifecycle(.activate)
      }
    }

    return { [weak self] in
      stateLock.lock()
      let alreadyDone = settled
      settled = true
      let id = dispatchedCallID
      stateLock.unlock()
      guard !alreadyDone, let self else { return }
      self.queue.async { [weak self] in
        guard let self else { return }
        if let id {
          _ = self.pending.removeValue(forKey: id)
          self.deadlineWheel.cancel(id: id)
          self.lock.lock()
          self.activeInboundServiceContexts.removeValue(forKey: id)
          self.lock.unlock()
          self.activeChannel()?.sendCancel(id: id)
        }
        let cancelers = Array(self.hostCallCancelers.values)
        self.hostCallCancelers.removeAll()
        for cancel in cancelers { cancel() }
      }
    }
  }

  /// Called by `PluginLivenessSweep` on its periodic tick for standalone
  /// running children that have been silent longer than `idleBeforePingMs`.
  func checkIdleLiveness() {
    queue.async { [weak self] in
      guard let self, self.isRunningOnQueue(), self.pending.isEmpty,
        let channel = self.activeChannel()
      else { return }
      let nowNs = DispatchTime.now().uptimeNanoseconds
      let silentMs = Int((nowNs &- channel.lastInboundAtNs) / 1_000_000)
      guard silentMs >= Self.idleBeforePingMs else { return }
      let gen = self.currentGeneration()
      self.sendCallOnQueue(
        method: .ping,
        params: Data(),
        timeoutMs: Self.pingTimeoutMs,
        trace: nil
      ) { [weak self] outcome in
        guard let self, self.currentGeneration() == gen else { return }
        if case .ok(let data) = outcome,
          let reply = try? ProtocolV1.PingReply.decodeBinary(data),
          reply.ok
        {
          return
        }
        FlashLog.plugin(.warn, pluginID: self.manifest.id, message: "[plugin] ping failed")
        self.setLastError("liveness ping failed")
        self.applyLifecycle(.interrupted(gen))
      }
    }
  }

  // MARK: - Internal lifecycle & transport state machine (queue-confined)

  private func spawnsAtStartLocked() -> Bool {
    if !demandSuppressed, manifest.capabilities.contains(.networkListen),
      let enabledKey = manifest.sandboxSpec?.loopbackListenEnabledSetting,
      case .bool(true) = settings[enabledKey]
    {
      return true
    }
    return !demandSuppressed && manifest.activation(statusObserved: statusObserved).spawnsAtStart
  }

  private func currentGeneration() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return lifecycle.generation
  }

  private func isRunningOnQueue() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return lifecycle.state == .running
  }

  private func activeChannel() -> StandaloneChannel? {
    lock.lock()
    defer { lock.unlock() }
    return standaloneChannel
  }

  private func setLastError(_ message: String?) {
    lock.lock()
    lastError = message
    lock.unlock()
  }

  private func applyLifecycle(_ event: PluginLifecycle.Event) {
    lock.lock()
    let effects = lifecycle.transition(
      event,
      now: Date().timeIntervalSinceReferenceDate,
      restartLimit: Self.restartWindowAttempts,
      restartWindow: Self.restartWindowSeconds,
      restartDelay: Self.restartDelaySeconds)
    lock.unlock()
    executeLifecycleEffectsOnQueue(effects, event: event)
  }

  private func executeLifecycleEffectsOnQueue(
    _ effects: [PluginLifecycle.Effect],
    event: PluginLifecycle.Event
  ) {
    for effect in effects {
      switch effect {
      case .teardown:
        teardownStandaloneOnQueue()
      case .start(let gen):
        beginStartOnQueue(generation: gen)
      case .retry(let gen, let delaySeconds):
        lock.lock()
        restartCount += 1
        lock.unlock()
        if delaySeconds <= 0 {
          queue.async { [weak self] in self?.applyLifecycle(.retry(gen)) }
        } else {
          retryDeadline.arm(after: TimeInterval(delaySeconds)) { [weak self] in
            self?.applyLifecycle(.retry(gen))
          }
        }
      case .park:
        catalogStore?.drop(pluginID: manifest.id)
        cancelDeferredOnQueue()
        statusReloadGraceDeadline.cancel()
        lock.lock()
        if case .interrupted = event {
          lastError = "restart loop exhausted (\(Self.restartWindowAttempts) attempts)"
        }
        statusSegments.removeAll()
        heldStatusSegments.removeAll()
        retainedReloadStatusSegments.removeAll()
        lock.unlock()
      case .rest:
        // publish_then_exit finished cleanly: keep catalog and watchers armed.
        break
      }
    }
    notifyStatus()
  }

  private func teardownStandaloneOnQueue() {
    retryDeadline.cancel()
    shadowMountDeadline.cancel()
    clearPollsOnQueue()
    failAllPendingOnQueue()
    let cancelers = Array(hostCallCancelers.values)
    hostCallCancelers.removeAll()
    for cancel in cancelers { cancel() }
    lock.lock()
    activeInboundServiceContexts.removeAll()
    lock.unlock()
    if let shadow = shadowReload {
      shadowReload = nil
      shadow.channel.connection.closeTransport()
      shadow.completion?(.rolledBack(reason: "teardown"))
    }
    for (_, draining) in drainingChannels {
      draining.deadline.cancel()
      for (_, call) in draining.pending where call.settleOnStop {
        call.completion(nil)
      }
      draining.pending.removeAll()
      draining.channel.connection.closeTransport()
    }
    drainingChannels.removeAll()
    inFlightHostRPCs = 0
    lock.lock()
    inFlightUserCallIDs.removeAll()
    confirmedPerforms = ConfirmedPerforms()
    deliveredStatusSegments = nil
    eventRules = manifest.listen.map { ProtocolV1.EventRule(event: $0) }
    hasDynamicSub = false
    if retainedReloadStatusSegments.isEmpty {
      statusSegments.removeAll()
      heldStatusSegments.removeAll()
    }
    let conn = standaloneChannel?.connection
    standaloneChannel = nil
    lock.unlock()
    PluginLivenessSweep.shared.leave(self)
    onProcessTeardown?(manifest.id)
    if let conn {
      // Close transport without blocking the plugin queue; graceful waits
      // happen synchronously inside `stopAndWait`.
      conn.closeTransport()
    }
  }

  private func allocateChannelTokenOnQueue() -> UInt64 {
    nextChannelToken &+= 1
    if nextChannelToken == 0 { nextChannelToken = 1 }
    return nextChannelToken
  }

  private enum SpawnFailure: Error {
    case executableMissing(String)
    case sandboxMissing(String)
    case failed(String)
  }

  private func spawnConnectionOnQueue(
    handler: @escaping @Sendable (PluginChildConnection.Event) -> Void
  ) throws -> PluginChildConnection {
    if let factory = standaloneConnectionFactory {
      do {
        return try factory(handler)
      } catch {
        throw SpawnFailure.failed("\(error)")
      }
    }
    let dataDir = baseDataDir.appendingPathComponent(manifest.id)
    do {
      try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    } catch {
      throw SpawnFailure.failed("\(error)")
    }
    guard let binaryURL = resolveStandaloneBinaryURL() else {
      throw SpawnFailure.executableMissing("executable not found for \(manifest.id)")
    }
    let executablePath = binaryURL.path
    let listener: PluginSocketTransport.HandshakeListener
    do {
      listener = try PluginSocketTransport.makeHandshakeListener()
    } catch {
      throw SpawnFailure.failed("\(error)")
    }
    let (profile, _) = PluginSandbox.resolvedSandboxProfile(
      manifest: manifest, settings: settings, root: root, dataDir: dataDir,
      executablePath: executablePath, handshakeSocketPath: listener.path)
    if profile != nil, !FileManager.default.isExecutableFile(atPath: sandboxExecPath) {
      Darwin.close(listener.serverFD)
      _ = Darwin.unlink(listener.path)
      throw SpawnFailure.sandboxMissing("required sandbox executable missing: \(sandboxExecPath)")
    }
    let argv =
      profile.map { [sandboxExecPath, "-p", $0, executablePath] }
      ?? [executablePath]
    let env = Self.sanitizedPluginEnvironment(
      base: environment.environment,
      overrides: [
        "FLASH_PLUGIN_ID": manifest.id,
        "FLASH_PLUGIN_VERSION": manifest.version,
        "FLASH_PLUGIN_DATA_DIR": dataDir.path,
      ])
    let spec = PluginChildConnection.SpawnSpec(
      argv: argv, environment: env, workingDirectory: root.path, label: manifest.id)
    do {
      return try PluginChildConnection.spawn(spec: spec, listener: listener, onEvent: handler)
    } catch {
      throw SpawnFailure.failed("\(error)")
    }
  }

  private func beginStartOnQueue(generation gen: UInt64) {
    if standaloneConnectionFactory == nil && environment.phase == .resolving {
      environment.whenResolved(on: queue) { [weak self] in
        guard let self, self.currentGeneration() == gen else { return }
        self.launchStandaloneOnQueue(generation: gen)
      }
      return
    }
    launchStandaloneOnQueue(generation: gen)
  }

  private func launchStandaloneOnQueue(generation gen: UInt64) {
    applyLifecycle(.installed(gen))
    guard currentGeneration() == gen else { return }

    let token = allocateChannelTokenOnQueue()
    let handler: @Sendable (PluginChildConnection.Event) -> Void = { [weak self] event in
      self?.queue.async { [weak self] in
        self?.handleChannelEventOnQueue(event, channelToken: token)
      }
    }

    let connection: PluginChildConnection
    do {
      connection = try spawnConnectionOnQueue(handler: handler)
    } catch SpawnFailure.executableMissing(let msg) {
      setLastError(msg)
      applyLifecycle(.interrupted(gen))
      return
    } catch SpawnFailure.sandboxMissing(let msg) {
      setLastError(msg)
      applyLifecycle(.reject(gen))
      return
    } catch SpawnFailure.failed(let msg) {
      setLastError("spawn failed: \(msg)")
      applyLifecycle(.interrupted(gen))
      return
    } catch {
      setLastError("spawn failed: \(error)")
      applyLifecycle(.interrupted(gen))
      return
    }

    let channel = StandaloneChannel(token: token, connection: connection)
    lock.lock()
    standaloneChannel = channel
    lock.unlock()
    sendMountOnQueue(generation: gen)
  }

  // MARK: - Blue-green shadow reload state machine (queue-confined)

  private func launchShadowOnQueue(
    expectedGeneration: UInt64,
    snapshot: Data?,
    reason: String,
    completion: @escaping (PluginReloadCoordinator.ReloadOutcome) -> Void
  ) {
    guard currentGeneration() == expectedGeneration, isRunningOnQueue() else {
      completion(.skipped(reason: "generation changed before shadow spawn"))
      return
    }
    let token = allocateChannelTokenOnQueue()
    let handler: @Sendable (PluginChildConnection.Event) -> Void = { [weak self] event in
      self?.queue.async { [weak self] in
        self?.handleChannelEventOnQueue(event, channelToken: token)
      }
    }
    let connection: PluginChildConnection
    do {
      connection = try spawnConnectionOnQueue(handler: handler)
    } catch {
      let msg = "shadow spawn failed: \(error)"
      FlashLog.warn(
        "[plugin] blue-green reload rolled back", fields: ["id": manifest.id, "error": msg])
      setLastError("blue-green reload rolled back: \(msg)")
      notifyStatus()
      completion(.rolledBack(reason: msg))
      return
    }

    let shadowChannel = StandaloneChannel(token: token, connection: connection)
    let mountCallID = shadowChannel.nextRequestID()
    let timeoutMs = Self.startupTimeoutSeconds * 1_000
    let params = ProtocolV1.PluginMountParams(
      protocolVersion: UInt32(PluginProtocol.version),
      logLevel: PluginProtocol.wireLogLevel(FlashLog.currentLevel),
      config: settings.isEmpty ? nil : PluginWireCodec.encodeConfig(settings),
      snapshot: snapshot,
      hostContext: mountHostContext())

    shadowReload = ShadowReload(
      expectedGeneration: expectedGeneration,
      channel: shadowChannel,
      mountCallID: mountCallID,
      snapshotBytes: snapshot?.count ?? 0,
      reason: reason,
      completion: completion)

    shadowMountDeadline.arm(afterMs: timeoutMs) { [weak self] in
      guard let self, self.shadowReload?.channel.token == token else { return }
      self.rollbackShadowOnQueue(reason: "shadow plugin.mount timed out")
    }

    let frame = ProtocolV1.Frame.call(
      id: mountCallID,
      method: .pluginMount,
      deadlineMs: UInt64(timeoutMs),
      trace: nil,
      params: params.encodeBinary())
    if !shadowChannel.send(frame, coalescingKey: nil) {
      rollbackShadowOnQueue(reason: "failed to send plugin.mount to shadow process")
    }
  }

  private func handleShadowEventOnQueue(_ event: PluginChildConnection.Event) {
    guard let shadow = shadowReload else { return }
    switch event {
    case .frame(let frame):
      let outcome: ProtocolV1.ReplyOutcome?
      switch frame {
      case .replyOk(let id, _, let payload) where id == shadow.mountCallID:
        outcome = .ok(payload)
      case .replyUnhandled(let id, _) where id == shadow.mountCallID:
        outcome = .unhandled
      case .replyError(let id, _, let message) where id == shadow.mountCallID:
        outcome = .error(message)
      default:
        outcome = nil
      }
      guard let outcome else { return }
      switch PluginWireCodec.mountResult(from: outcome) {
      case .accepted:
        commitShadowSwapOnQueue(shadow)
      case .versionMismatch(let pluginVersion):
        rollbackShadowOnQueue(
          reason:
            "protocol version mismatch: host v\(PluginProtocol.version), plugin v\(pluginVersion)")
      case .rejected(let message):
        rollbackShadowOnQueue(reason: "plugin.mount rejected: \(message)")
      }
    case .stderrLine(let line):
      FlashLog.plugin(.debug, pluginID: manifest.id, message: "[plugin] shadow \(line)")
    case .malformedFrame(let reason, _):
      rollbackShadowOnQueue(reason: "shadow malformed frame: \(reason)")
    case .transportError(let reason):
      rollbackShadowOnQueue(reason: "shadow transport error: \(reason)")
    case .exited(let status):
      rollbackShadowOnQueue(
        reason: "shadow exited before mount status=\(status.map(String.init) ?? "unknown")")
    }
  }

  private func commitShadowSwapOnQueue(_ shadow: ShadowReload) {
    shadowMountDeadline.cancel()
    shadowReload = nil

    lock.lock()
    guard let newGen = lifecycle.promoteBlueGreen(from: shadow.expectedGeneration),
      let oldChannel = standaloneChannel
    else {
      lock.unlock()
      shadow.channel.connection.closeTransport()
      shadow.completion?(.rolledBack(reason: "generation superseded before swap"))
      return
    }
    restartCount += 1
    if !statusSegments.isEmpty {
      retainedReloadStatusSegments = Set(statusSegments.keys)
    }
    standaloneChannel = shadow.channel
    inFlightUserCallIDs.removeAll()
    confirmedPerforms = ConfirmedPerforms()
    deliveredStatusSegments = nil
    eventRules = manifest.listen.map { ProtocolV1.EventRule(event: $0) }
    hasDynamicSub = false
    lastError = nil
    lock.unlock()

    // Move in-flight RPCs from oldChannel into a bounded drain window while
    // new requests immediately route to the shadow channel.
    clearPollsOnQueue()
    let oldPending = pending
    pending.removeAll()
    for id in oldPending.keys {
      deadlineWheel.cancel(id: id)
    }
    inFlightHostRPCs = 0

    let drainedCount = oldPending.count
    if oldPending.isEmpty {
      oldChannel.connection.closeTransport()
    } else {
      let oldToken = oldChannel.token
      let drainDeadline = PollDeadline(
        "core:plugin_drain:\(manifest.id):\(oldToken)", priority: .high, on: queue,
        scheduler: scheduler)
      let draining = DrainingChannel(
        channel: oldChannel, pending: oldPending, deadline: drainDeadline)
      drainingChannels[oldToken] = draining
      drainDeadline.arm(afterMs: Self.blueGreenDrainTimeoutMs) { [weak self] in
        self?.finishDrainingChannelOnQueue(token: oldToken, timedOut: true)
      }
    }

    FlashLog.info(
      "[plugin] blue-green swap committed",
      fields: [
        "id": manifest.id,
        "generation": "\(newGen)",
        "reason": shadow.reason,
        "snapshot_bytes": "\(shadow.snapshotBytes)",
        "draining_calls": "\(drainedCount)",
      ])
    PluginLivenessSweep.shared.join(self)
    armStatusReloadGraceIfNeededOnQueue()
    deliverPostMountStateOnQueue()
    flushDeferredOnQueue()
    notifyStatus()
    shadow.completion?(
      .swapped(snapshotBytes: shadow.snapshotBytes, drainedCalls: drainedCount))
  }

  private func rollbackShadowOnQueue(reason: String) {
    shadowMountDeadline.cancel()
    guard let shadow = shadowReload else { return }
    shadowReload = nil
    shadow.channel.connection.closeTransport()
    setLastError("blue-green reload rolled back: \(reason)")
    FlashLog.warn(
      "[plugin] blue-green reload rolled back; keeping active generation",
      fields: ["id": manifest.id, "reason": reason])
    notifyStatus()
    shadow.completion?(.rolledBack(reason: reason))
  }

  private func handleDrainingEventOnQueue(_ event: PluginChildConnection.Event, token: UInt64) {
    guard let draining = drainingChannels[token] else { return }
    switch event {
    case .frame(let frame):
      switch frame {
      case .replyOk(let id, _, let payload):
        if let call = draining.pending.removeValue(forKey: id) {
          call.completion(.ok(payload))
        }
      case .replyUnhandled(let id, _):
        if let call = draining.pending.removeValue(forKey: id) {
          call.completion(.unhandled)
        }
      case .replyError(let id, _, let message):
        if let call = draining.pending.removeValue(forKey: id) {
          call.completion(.error(message))
        }
      case .call(let id, let method, _, _, _):
        _ = draining.channel.send(
          .replyError(id: id, method: method, message: PluginProtocol.hostClosedError),
          coalescingKey: nil)
      default:
        break
      }
      if draining.pending.isEmpty {
        finishDrainingChannelOnQueue(token: token, timedOut: false)
      }
    case .malformedFrame(_, let callID):
      if let callID, let call = draining.pending.removeValue(forKey: callID) {
        call.completion(nil)
      }
      if draining.pending.isEmpty {
        finishDrainingChannelOnQueue(token: token, timedOut: false)
      }
    case .transportError, .exited:
      finishDrainingChannelOnQueue(token: token, timedOut: true)
    case .stderrLine(let line):
      FlashLog.plugin(.debug, pluginID: manifest.id, message: "[plugin] draining \(line)")
    }
  }

  private func finishDrainingChannelOnQueue(token: UInt64, timedOut: Bool) {
    guard let draining = drainingChannels.removeValue(forKey: token) else { return }
    draining.deadline.cancel()
    if timedOut, !draining.pending.isEmpty {
      let remaining = draining.pending
      draining.pending.removeAll()
      for (id, call) in remaining {
        draining.channel.sendCancel(id: id)
        if call.settleOnStop {
          call.completion(nil)
        }
      }
    }
    draining.channel.connection.closeTransport()
  }

  private func handleChannelEventOnQueue(_ event: PluginChildConnection.Event, channelToken: UInt64)
  {
    if shadowReload?.channel.token == channelToken {
      handleShadowEventOnQueue(event)
      return
    }
    if drainingChannels[channelToken] != nil {
      handleDrainingEventOnQueue(event, token: channelToken)
      return
    }
    guard activeChannel()?.token == channelToken else { return }
    handleStandaloneEventOnQueue(event, generation: currentGeneration())
  }

  private func resolveStandaloneBinaryURL() -> URL? {
    guard let url = binaryURL, FileManager.default.isExecutableFile(atPath: url.path) else {
      return nil
    }
    return url
  }

  private func mountHostContext() -> [String: ProtocolV1Value] {
    var context: [String: ProtocolV1Value] = [
      "host_pid": .int(Int64(getpid()))
    ]
    if let apps = runningApplicationsProvider?() {
      let encoded = apps.map { app -> ProtocolV1Value in
        var row: [String: ProtocolV1Value] = [:]
        if let bundleID = app["bundle_id"] as? String {
          row["bundle_id"] = .string(bundleID)
        }
        if let pid = app["pid"] as? Int {
          row["pid"] = .int(Int64(pid))
        } else if let pid = app["pid"] as? Int32 {
          row["pid"] = .int(Int64(pid))
        }
        if let name = app["localized_name"] as? String {
          row["localized_name"] = .string(name)
        }
        return .object(row)
      }
      context["running_applications"] = .array(encoded)
    }
    let browserEngines = BrowserEngines.declared.table.engines
    if !browserEngines.isEmpty {
      context["browser_engines"] = .object(
        browserEngines.mapValues { .string($0.rawValue) })
    }
    let terminalEmulators = TerminalEmulators.declared.all
    if !terminalEmulators.isEmpty {
      context["terminal_emulators"] = .array(
        terminalEmulators.sorted().map { .string($0) })
    }
    return context
  }

  private func sendMountOnQueue(generation gen: UInt64) {
    guard currentGeneration() == gen else { return }
    let params = ProtocolV1.PluginMountParams(
      protocolVersion: UInt32(PluginProtocol.version),
      logLevel: PluginProtocol.wireLogLevel(FlashLog.currentLevel),
      config: settings.isEmpty ? nil : PluginWireCodec.encodeConfig(settings),
      snapshot: nil,
      hostContext: mountHostContext())
    sendCallOnQueue(
      method: .pluginMount,
      params: params.encodeBinary(),
      timeoutMs: Self.startupTimeoutSeconds * 1_000,
      trace: nil
    ) { [weak self] outcome in
      guard let self, self.currentGeneration() == gen else { return }
      guard let outcome else {
        self.setLastError("plugin.mount timed out")
        self.applyLifecycle(.interrupted(gen))
        return
      }
      switch PluginWireCodec.mountResult(from: outcome) {
      case .accepted:
        self.setLastError(nil)
        self.armStatusReloadGraceIfNeededOnQueue()
        self.applyLifecycle(.initialized(gen))
        PluginLivenessSweep.shared.join(self)
        self.deliverPostMountStateOnQueue()
        self.flushDeferredOnQueue()
      case .versionMismatch(let pluginVersion):
        self.setLastError(
          "protocol version mismatch: host v\(PluginProtocol.version), plugin v\(pluginVersion)")
        self.applyLifecycle(.reject(gen))
      case .rejected(let message):
        self.setLastError("plugin.mount rejected: \(message)")
        self.applyLifecycle(.reject(gen))
      }
    }
  }

  private func deliverPostMountStateOnQueue() {
    if let provider = runningApplicationsProvider {
      let apps = provider()
      let event = PluginEvent.appsChanged(apps)
      if matchesEvent(event) {
        sendEvent(event)
      }
    }
    deliverObservedStatusSegmentsOnQueue()
  }

  private func armStatusReloadGraceIfNeededOnQueue() {
    lock.lock()
    let hasRetained = !retainedReloadStatusSegments.isEmpty
    lock.unlock()
    guard hasRetained else {
      statusReloadGraceDeadline.cancel()
      return
    }
    statusReloadGraceDeadline.arm(after: Self.statusReloadGraceSeconds) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let expired = self.retainedReloadStatusSegments
      self.retainedReloadStatusSegments.removeAll()
      var changed = false
      for name in expired {
        if self.statusSegments.removeValue(forKey: name) != nil { changed = true }
        self.heldStatusSegments.remove(name)
      }
      self.lock.unlock()
      if changed { self.notifyStatus() }
    }
  }

  // MARK: - Inbound frame dispatch (queue-confined)

  private func handleStandaloneEventOnQueue(
    _ event: PluginChildConnection.Event, generation gen: UInt64
  ) {
    guard currentGeneration() == gen else { return }
    switch event {
    case .frame(let frame):
      handleFrameOnQueue(frame, generation: gen)
    case .malformedFrame(let reason, let callID):
      setLastError("malformed frame: \(reason)")
      if let callID, let call = pending.removeValue(forKey: callID) {
        lock.lock()
        inFlightUserCallIDs.remove(callID)
        lock.unlock()
        deadlineWheel.cancel(id: callID)
        call.completion(nil)
      }
    case .stderrLine(let line):
      lock.lock()
      lastLog = line
      lock.unlock()
      FlashLog.plugin(.debug, pluginID: manifest.id, message: line)
    case .transportError(let reason):
      setLastError(reason)
      applyLifecycle(.interrupted(gen))
    case .exited(let status):
      lock.lock()
      let state = lifecycle.state
      lock.unlock()
      if manifest.lifecycle == .publishThenExit, state == .running, status == 0 {
        applyLifecycle(.completed(gen))
      } else {
        setLastError("process exited status=\(status.map(String.init) ?? "unknown")")
        applyLifecycle(.interrupted(gen))
      }
    }
  }

  private func handleFrameOnQueue(_ frame: ProtocolV1.Frame, generation gen: UInt64) {
    guard currentGeneration() == gen else { return }
    switch frame {
    case .replyOk(let id, _, let payload):
      completePendingReplyOnQueue(id: id, outcome: .ok(payload))

    case .replyUnhandled(let id, _):
      completePendingReplyOnQueue(id: id, outcome: .unhandled)

    case .replyError(let id, _, let message):
      completePendingReplyOnQueue(id: id, outcome: .error(message))

    case .call(let id, let method, _, _, let params):
      handleHostCallOnQueue(id: id, method: method, params: params, generation: gen)

    case .stateSet(let payload):
      handleStateSetOnQueue(payload: payload, generation: gen)

    case .statePatch(let patch):
      handleStatePatchOnQueue(patch: patch, generation: gen)

    case .sub(let rules):
      let allowedPatterns = manifest.listen.map(PluginPattern.init)
      let allowed = rules.filter { rule in
        allowedPatterns.contains { pattern in
          pattern.raw == rule.event || (!rule.event.contains("*") && pattern.matches(rule.event))
            || (pattern.raw == "*")
        }
      }
      if allowed.count != rules.count {
        let dropped = rules.count - allowed.count
        FlashLog.warn(
          "[plugin] dynamic sub dropped \(dropped) rule(s) outside manifest.listen allowlist",
          fields: ["id": manifest.id])
      }
      lock.lock()
      eventRules = allowed
      hasDynamicSub = true
      lock.unlock()
      onSubscriptionsChanged?()

    case .log(let level, let msg, let fields, let trace):
      let nowNs = DispatchTime.now().uptimeNanoseconds
      if logWindowStartNs == 0 || nowNs &- logWindowStartNs >= Self.logWindowDurationNs {
        logWindowStartNs = nowNs
        logWindowCount = 0
      }
      guard logWindowCount < Self.maxLogsPerWindow else { return }
      logWindowCount += 1
      let boundedMsg: String
      if msg.utf8.count > Self.maxLogMessageBytes {
        boundedMsg =
          String(decoding: msg.utf8.prefix(Self.maxLogMessageBytes), as: UTF8.self) + "…"
      } else {
        boundedMsg = msg
      }
      var boundedFields: [String: String] = [:]
      if !fields.isEmpty {
        boundedFields.reserveCapacity(min(fields.count, Self.maxLogFieldCount))
        for (key, value) in fields.sorted(by: { $0.key < $1.key }).prefix(Self.maxLogFieldCount) {
          let k =
            key.utf8.count > 128
            ? String(decoding: key.utf8.prefix(128), as: UTF8.self) : key
          let v =
            value.utf8.count > Self.maxLogFieldValueBytes
            ? String(decoding: value.utf8.prefix(Self.maxLogFieldValueBytes), as: UTF8.self) + "…"
            : value
          boundedFields[k] = v
        }
      }
      lock.lock()
      lastLog = boundedMsg
      lock.unlock()
      FlashLog.plugin(
        PluginProtocol.flashLogLevel(level), pluginID: manifest.id, message: boundedMsg,
        fields: boundedFields, trace: trace)

    case .cancel(let id):
      if let cancel = hostCallCancelers.removeValue(forKey: id) {
        cancel()
      }

    case .event:
      break
    }
  }

  private func completePendingReplyOnQueue(id: UInt64, outcome: ProtocolV1.ReplyOutcome) {
    guard let call = pending.removeValue(forKey: id) else { return }
    lock.lock()
    inFlightUserCallIDs.remove(id)
    lock.unlock()
    deadlineWheel.cancel(id: id)
    call.completion(outcome)
  }

  private func handleHostCallOnQueue(
    id: UInt64, method: ProtocolV1.MethodTag, params: Data, generation gen: UInt64
  ) {
    func replyFrame(for outcome: ProtocolV1.ReplyOutcome) -> ProtocolV1.Frame {
      switch outcome {
      case .ok(let data): return .replyOk(id: id, method: method, payload: data)
      case .unhandled: return .replyUnhandled(id: id, method: method)
      case .error(let message): return .replyError(id: id, method: method, message: message)
      }
    }
    func reply(_ outcome: ProtocolV1.ReplyOutcome) {
      queue.async { [weak self] in
        guard let self, self.currentGeneration() == gen, let channel = self.activeChannel() else {
          return
        }
        self.hostCallCancelers.removeValue(forKey: id)
        self.inFlightHostRPCs = max(0, self.inFlightHostRPCs - 1)
        _ = channel.send(replyFrame(for: outcome), coalescingKey: nil)
      }
    }
    guard inFlightHostRPCs < PluginProtocol.maxHostRPCs else {
      if let channel = activeChannel() {
        _ = channel.send(
          .replyError(id: id, method: method, message: PluginProtocol.hostCallCapacityError),
          coalescingKey: nil)
      }
      return
    }
    guard let onHostRequest else {
      if let channel = activeChannel() {
        _ = channel.send(
          .replyError(
            id: id, method: method, message: PluginProtocol.unknownMethodError(method.wireName)),
          coalescingKey: nil)
      }
      return
    }
    inFlightHostRPCs += 1
    let scope = PluginHostRequestScope(
      isCurrent: { [weak self] in self?.currentGeneration() == gen },
      claimConfirmedPerform: { [weak self] in
        guard let self else { return false }
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.confirmedPerforms.claim()
      },
      servesUser: { [weak self] in
        guard let self else { return false }
        self.lock.lock()
        defer { self.lock.unlock() }
        return !self.inFlightUserCallIDs.isEmpty || self.statusObserved
      },
      activeServiceContext: { [weak self] in
        guard let self else { return nil }
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let latestKey = self.activeInboundServiceContexts.keys.max() else { return nil }
        return self.activeInboundServiceContexts[latestKey]
      },
      registerCancel: { [weak self] cancel in
        guard let self else { return }
        self.queue.async { [weak self] in
          guard let self, self.currentGeneration() == gen else {
            cancel()
            return
          }
          self.hostCallCancelers[id] = cancel
        }
      })
    onHostRequest(method, params, manifest.id, scope, reply)
  }

  private func handleStateSetOnQueue(payload: ProtocolV1.StateSetPayload, generation gen: UInt64) {
    switch payload {
    case .catalog(let source, let items):
      if liveSources.contains(source) {
        DispatchQueue.main.async { [weak self] in self?.onLiveSourceChanged?(source) }
        return
      }
      let descriptor = manifest.sources.first { $0.name == source }
      guard
        let decoded = PluginWireCodec.catalogState(
          source: source, items: items, sourceID: "plugin:\(manifest.id)",
          allowedSources: pushedSources, descriptor: descriptor)
      else {
        FlashLog.plugin(
          .warn, pluginID: manifest.id,
          message: "[plugin] invalid catalog state.set catalog:\(source)")
        return
      }
      guard let store = catalogStore else { return }
      let pluginID = manifest.id
      catalogPrepareQueue.async { [weak self] in
        guard let self, self.currentGeneration() == gen else { return }
        _ = store.publish(pluginID: pluginID, decoded)
      }

    case .status(let segments):
      let updates = PluginWireCodec.statusSegments(
        from: segments, declared: declaredStatusSegments)
      applyStatusSegmentsOnQueue(updates)

    case .timers(let registrations):
      guard let next = PluginWireCodec.timerRegistrations(from: registrations) else {
        FlashLog.plugin(.warn, pluginID: manifest.id, message: "[plugin] invalid timers state.set")
        return
      }
      applyPollsOnQueue(next, generation: gen)

    case .raw(let key, let value):
      onRawState?(key, value)
    }
  }

  private func handleStatePatchOnQueue(
    patch: ProtocolV1.StatePatchPayload, generation gen: UInt64
  ) {
    let source = patch.source
    let descriptor = manifest.sources.first { $0.name == source }
    guard
      let decoded = PluginWireCodec.catalogPatch(
        source: source, upsert: patch.upsert, remove: patch.remove,
        sourceID: "plugin:\(manifest.id)", allowedSources: pushedSources, descriptor: descriptor)
    else {
      FlashLog.plugin(
        .warn, pluginID: manifest.id,
        message: "[plugin] invalid catalog state.patch catalog:\(source)")
      return
    }
    guard let store = catalogStore else { return }
    let pluginID = manifest.id
    catalogPrepareQueue.async { [weak self] in
      guard let self, self.currentGeneration() == gen else { return }
      _ = store.patch(pluginID: pluginID, decoded)
    }
  }

  // MARK: - Outbound call helper with PluginDeadlineWheel + Frame.cancel

  private func sendCallOnQueue(
    method: ProtocolV1.MethodTag,
    params: Data,
    timeoutMs: Int,
    trace: String?,
    settleOnStop: Bool = true,
    completion: @escaping (ProtocolV1.ReplyOutcome?) -> Void
  ) {
    guard let channel = activeChannel() else {
      completion(nil)
      return
    }
    guard pending.count < PluginProtocol.maxPendingRequests else {
      FlashLog.plugin(
        .warn, pluginID: manifest.id, message: "[plugin] pending request capacity exceeded")
      completion(nil)
      return
    }
    let id = channel.nextRequestID()
    let boundedMs = max(1, timeoutMs)
    let isUserCall = method == .perform || method == .itemsQuery
    pending[id] = PendingCall(
      method: method, startedAt: DispatchTime.now(), trace: trace,
      settleOnStop: settleOnStop, completion: completion)
    if isUserCall {
      lock.lock()
      inFlightUserCallIDs.insert(id)
      lock.unlock()
    }
    deadlineWheel.schedule(id: id, afterMs: boundedMs) { [weak self] in
      guard let self, let call = self.pending.removeValue(forKey: id) else { return }
      self.lock.lock()
      self.inFlightUserCallIDs.remove(id)
      self.lock.unlock()
      FlashLog.plugin(
        .warn, pluginID: self.manifest.id, message: "[plugin] request timed out",
        fields: ["id": "\(id)", "method": call.method.wireName], trace: call.trace)
      self.activeChannel()?.sendCancel(id: id)
      call.completion(nil)
    }
    let frame = ProtocolV1.Frame.call(
      id: id,
      method: method,
      deadlineMs: UInt64(boundedMs),
      trace: trace,
      params: params)
    if !channel.send(frame, coalescingKey: nil) {
      if let call = pending.removeValue(forKey: id) {
        lock.lock()
        inFlightUserCallIDs.remove(id)
        lock.unlock()
        deadlineWheel.cancel(id: id)
        call.completion(nil)
      }
    }
  }

  private func failAllPendingOnQueue() {
    deadlineWheel.cancelAll()
    let calls = pending
    pending.removeAll()
    lock.lock()
    inFlightUserCallIDs.removeAll()
    lock.unlock()
    for (_, call) in calls where call.settleOnStop {
      call.completion(nil)
    }
  }

  private func enqueueDeferredOnQueue(
    deadline: DispatchTime, run: @escaping () -> Void, cancel: @escaping () -> Void
  ) {
    if deferred.count >= Self.maxDeferredRequests {
      cancel()
      return
    }
    deferred.append(DeferredRequest(deadline: deadline, run: run, cancel: cancel))
    armDeferredDeadlineOnQueue()
  }

  private func armDeferredDeadlineOnQueue() {
    guard let earliest = deferred.map(\.deadline).min() else {
      deferredDeadline.cancel()
      return
    }
    let ms = Self.remainingMilliseconds(until: earliest)
    deferredDeadline.arm(afterMs: ms) { [weak self] in
      guard let self else { return }
      let now = DispatchTime.now()
      var remaining: [DeferredRequest] = []
      var expired: [DeferredRequest] = []
      for item in self.deferred {
        if item.deadline <= now {
          expired.append(item)
        } else {
          remaining.append(item)
        }
      }
      self.deferred = remaining
      for item in expired { item.cancel() }
      self.armDeferredDeadlineOnQueue()
    }
  }

  private func flushDeferredOnQueue() {
    deferredDeadline.cancel()
    let now = DispatchTime.now()
    let items = deferred
    deferred.removeAll()
    for item in items {
      if now < item.deadline { item.run() } else { item.cancel() }
    }
  }

  private func cancelDeferredOnQueue() {
    deferredDeadline.cancel()
    let items = deferred
    deferred.removeAll()
    for item in items { item.cancel() }
  }

  // MARK: - Status retention & observed segments

  /// Direct status update entry point used by unit tests to exercise status
  /// retention semantics without spinning up a child process.
  func applyStatusSegments(_ segments: [String: ProtocolV1.StatusValue]) {
    let updates = PluginWireCodec.statusSegments(from: segments, declared: declaredStatusSegments)
    queue.sync {
      applyStatusSegmentsOnQueue(updates)
    }
  }

  private func applyStatusSegmentsOnQueue(
    _ updates: [(name: String, segment: PluginWireCodec.DecodedStatusSegment)]
  ) {
    let listensObserved = listens(to: HostEvent.statusObserved.rawValue)
    var changed = false
    lock.lock()
    for (name, segment) in updates {
      switch segment {
      case .malformed:
        continue
      case .clear:
        retainedReloadStatusSegments.remove(name)
        if listensObserved, releasedStatusSegments.contains(name) {
          if statusSegments[name] != nil { heldStatusSegments.insert(name) }
          continue
        }
        heldStatusSegments.remove(name)
        if statusSegments.removeValue(forKey: name) != nil { changed = true }
      case .value(let val):
        retainedReloadStatusSegments.remove(name)
        heldStatusSegments.remove(name)
        if statusSegments[name] != val {
          statusSegments[name] = val
          changed = true
        }
      }
    }
    lock.unlock()
    if changed { notifyStatus() }
  }

  private func deliverObservedStatusSegmentsOnQueue() {
    guard isRunningOnQueue(), listens(to: HostEvent.statusObserved.rawValue),
      let channel = activeChannel()
    else { return }
    lock.lock()
    let known = observedStatusSegments
    let changed = known != deliveredStatusSegments
    if changed { deliveredStatusSegments = known }
    lock.unlock()
    guard changed, let segments = known else { return }
    let payload = ProtocolV1Value.object(["segments": .array(segments.map(ProtocolV1Value.string))])
    _ = channel.send(
      .event(name: HostEvent.statusObserved.rawValue, payload: payload),
      coalescingKey: PluginProtocol.coalescingKey(
        eventName: HostEvent.statusObserved.rawValue, pid: nil, notification: nil))
  }

  private func armStatusRevalidationOnQueue() {
    statusRevalidateDeadline.arm(after: Self.statusRevalidateSeconds) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let expired = self.heldStatusSegments.intersection(self.observedStatusSegments ?? [])
      for name in expired { self.statusSegments.removeValue(forKey: name) }
      self.heldStatusSegments.subtract(expired)
      self.lock.unlock()
      if !expired.isEmpty { self.notifyStatus() }
    }
  }

  private func notifyStatus() {
    lock.lock()
    if statusNotifyPending {
      lock.unlock()
      return
    }
    statusNotifyPending = true
    lock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.statusNotifyPending = false
      self.lock.unlock()
      self.onStatusChanged?()
    }
  }

  // MARK: - Timers (PollScheduler)

  struct PollPlan: Equatable {
    var arm: [String: PollRegistration]
    var release: Set<String>
    var fired: Set<String>
  }

  static func pollPlan(
    current: [String: PollRegistration],
    fired: Set<String>,
    next: [String: PollRegistration]
  ) -> PollPlan {
    var arm: [String: PollRegistration] = [:]
    let release = Set(current.keys).subtracting(next.keys)
    var nextFired = fired.intersection(next.keys)
    for (name, spec) in next {
      if current[name] == spec {
        continue
      }
      nextFired.remove(name)
      arm[name] = spec
    }
    return PollPlan(arm: arm, release: release, fired: nextFired)
  }

  static func pollClientID(pluginID: String, name: String) -> String {
    "plugin:\(pluginID):\(name)"
  }

  private func applyPollsOnQueue(_ next: [String: PollRegistration], generation gen: UInt64) {
    let plan = Self.pollPlan(current: activePolls, fired: firedPolls, next: next)
    for name in plan.release {
      scheduler.unregister(Self.pollClientID(pluginID: manifest.id, name: name))
    }
    activePolls = next
    firedPolls = plan.fired
    for (name, spec) in plan.arm {
      let clientID = Self.pollClientID(pluginID: manifest.id, name: name)
      let eventName = "\(ProtocolV1.HostEvents.pollPrefix)\(name)"
      switch spec.kind {
      case .every:
        scheduler.register(
          clientID, everyMs: spec.ms, priority: spec.priority, on: queue
        ) { [weak self] in
          guard let self, self.currentGeneration() == gen, self.isRunningOnQueue(),
            let channel = self.activeChannel()
          else { return }
          _ = channel.send(
            .event(name: eventName, payload: .object([:])),
            coalescingKey: eventName)
        }
      case .after:
        scheduler.scheduleOnce(
          clientID, afterMs: spec.ms, priority: spec.priority, on: queue
        ) { [weak self] in
          guard let self, self.currentGeneration() == gen, self.isRunningOnQueue(),
            let channel = self.activeChannel()
          else { return }
          self.firedPolls.insert(name)
          _ = channel.send(
            .event(name: eventName, payload: .object([:])),
            coalescingKey: nil)
        }
      }
    }
  }

  private func clearPollsOnQueue() {
    for name in activePolls.keys {
      scheduler.unregister(Self.pollClientID(pluginID: manifest.id, name: name))
    }
    activePolls.removeAll()
    firedPolls.removeAll()
  }

  // MARK: - File watchers

  private func installFileWatchersOnQueue() {
    removeFileWatchers()
    watchedFileSnapshots.removeAll()
    if watchesFiles {
      let manifestURL = root.appendingPathComponent("manifest.json")
      let binary = binaryURL
      pluginFilesDigest = PluginReloadCoordinator.PluginFilesDigest.capture(
        manifestURL: manifestURL, binaryURL: binary)
      watchPath(root) { [weak self] in self?.scheduleFileReload() }
      watchPath(manifestURL) { [weak self] in self?.scheduleFileReload() }
      if let binary {
        watchPath(binary) { [weak self] in self?.scheduleFileReload() }
        let binDir = binary.deletingLastPathComponent()
        if binDir.standardizedFileURL != root.standardizedFileURL {
          watchPath(binDir) { [weak self] in self?.scheduleFileReload() }
        }
      }
    }
    var watchedDirs: Set<String> = []
    let watchedURLs = Self.watchedSettingPaths(
      names: manifest.watchSettings, settings: settings, root: root, home: NSHomeDirectory())
    for url in watchedURLs {
      watchedFileSnapshots[url.path] = WatchedFileSnapshot.capture(url)
      watchPath(url) { [weak self] in self?.checkWatchedFilesAndReloadOnQueue(urls: watchedURLs) }
      let parent = url.deletingLastPathComponent()
      if watchedDirs.insert(parent.path).inserted {
        watchPath(parent) { [weak self] in
          self?.checkWatchedFilesAndReloadOnQueue(urls: watchedURLs)
        }
      }
    }
  }

  private func checkWatchedFilesAndReloadOnQueue(urls: [URL]) {
    var changed = false
    for url in urls {
      let latest = WatchedFileSnapshot.capture(url)
      if watchedFileSnapshots[url.path] != latest {
        watchedFileSnapshots[url.path] = latest
        changed = true
      }
    }
    guard changed else { return }
    // Re-attach vnode watchers in case the file was newly created or atomically replaced.
    installFileWatchersOnQueue()
    scheduleWatchedFileReload()
  }

  private func watchPath(_ url: URL, onEvent: @escaping () -> Void) {
    let fd = open(url.path, O_EVTONLY)
    guard fd >= 0 else { return }
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd,
      eventMask: [.write, .delete, .rename, .extend, .attrib],
      queue: queue)
    source.setEventHandler(handler: onEvent)
    source.setCancelHandler { close(fd) }
    source.resume()
    fileWatchers.append(source)
  }

  private func scheduleWatchedFileReload() {
    watchedFileDeadline.arm(afterMs: 300) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let stopped = self.lifecycle.state == .stopped
      self.lock.unlock()
      guard !stopped else { return }
      self.reload(reason: "watched_file_changed")
    }
  }

  private func scheduleFileReload() {
    fileReloadDeadline.arm(afterMs: 300) { [weak self] in
      guard let self else { return }
      self.lock.lock()
      let stopped = self.lifecycle.state == .stopped
      self.lock.unlock()
      guard !stopped else { return }
      let manifestURL = self.root.appendingPathComponent("manifest.json")
      let latest = PluginReloadCoordinator.PluginFilesDigest.capture(
        manifestURL: manifestURL, binaryURL: self.binaryURL)
      let change = PluginReloadCoordinator.classifyChange(
        previous: self.pluginFilesDigest, current: latest)
      self.pluginFilesDigest = latest
      // Re-attach vnode watchers in case the binary or manifest was atomically replaced.
      self.installFileWatchersOnQueue()
      switch change {
      case .none:
        return
      case .binaryOnly:
        self.blueGreenReload(reason: "binary_updated")
      case .manifestChanged:
        if let onFilesChanged = self.onFilesChanged {
          onFilesChanged()
        } else {
          self.blueGreenReload(reason: "plugin_files_changed")
        }
      }
    }
  }

  private func removeFileWatchers() {
    for watcher in fileWatchers { watcher.cancel() }
    fileWatchers.removeAll()
  }

  // MARK: - Pure static helpers

  static func statusObservedSegments(_ observed: Set<String>, declared: [String]) -> [String] {
    declared.filter { !$0.isEmpty && observed.contains($0) }.sorted()
  }

  static func remainingMilliseconds(
    until deadline: DispatchTime, now: DispatchTime = .now()
  ) -> Int {
    guard deadline.uptimeNanoseconds > now.uptimeNanoseconds else { return 1 }
    return max(1, Int((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000))
  }

  static func sanitizedPluginEnvironment(
    base: [String: String],
    overrides: [String: String]
  ) -> [String: String] {
    let allowed = [
      "HOME", "LANG", "LC_ALL", "LC_CTYPE", "LOGNAME", "PATH", "SHELL",
      "TERM", "TMPDIR", "USER", "__CF_USER_TEXT_ENCODING",
    ]
    var environment: [String: String] = [:]
    for key in allowed {
      if let value = base[key] { environment[key] = value }
    }
    if environment["PATH", default: ""].isEmpty {
      environment["PATH"] = FlashProcessEnvironment.fallbackPath
    }
    for (key, value) in overrides {
      environment[key] = value
    }
    return environment
  }

  static func watchedSettingPaths(
    names: [String], settings: [String: PluginConfigValue], root: URL, home: String
  ) -> [URL] {
    names.compactMap { name in
      guard case .string(let raw)? = settings[name] else { return nil }
      let path = raw.trimmed
      guard !path.isEmpty else { return nil }
      if path == "~" { return URL(fileURLWithPath: home) }
      if path.hasPrefix("~/") { return URL(fileURLWithPath: home + path.dropFirst(1)) }
      if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
      return root.appendingPathComponent(path)
    }
  }

  // MARK: - Standalone channel adapter

  private final class StandaloneChannel: @unchecked Sendable {
    let token: UInt64
    let connection: PluginChildConnection
    private let lock = NSLock()
    private var nextID: UInt64 = 0

    init(token: UInt64, connection: PluginChildConnection) {
      self.token = token
      self.connection = connection
    }

    var isConnected: Bool { connection.isRunning }
    var pid: pid_t? { connection.pid }
    var startedAt: Date? { connection.startedAt }
    var spawnTiming: PluginSpawnTiming? { connection.spawnTiming }
    var lastInboundAtNs: UInt64 { connection.lastInboundAtNs }

    func nextRequestID() -> UInt64 {
      lock.lock()
      defer { lock.unlock() }
      nextID &+= 1
      if nextID == 0 { nextID = 1 }
      return nextID
    }

    func send(_ frame: ProtocolV1.Frame, coalescingKey: String?) -> Bool {
      connection.send(frame, coalescingKey: coalescingKey)
    }

    func sendCancel(id: UInt64) {
      connection.sendCancel(id: id)
    }

    func sampleResourceUsage() -> (cpuTimeMs: Int, memoryBytes: Int)? {
      connection.sampleResourceUsage()
    }
  }
}

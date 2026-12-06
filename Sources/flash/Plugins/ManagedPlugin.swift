import AppKit
import FlashCore
import Foundation

/// Unified runtime interface shared by out-of-process `PluginProcess` instances
/// and zero-process `PluginDataPack` manifests. `PluginManager` and
/// `PluginFlashSource` operate strictly through this protocol so executable
/// plugins and declarative data packs behave identically across commands,
/// scopes, status segments, settings, reloads, and diagnostics.
protocol ManagedPlugin: AnyObject, Sendable {
  var identifier: String { get }
  var manifest: PluginManifest { get }
  var origin: PluginOrigin { get }
  var settings: [String: PluginConfigValue] { get }
  /// App-item kinds that must already be granted before bare (unscoped)
  /// flashlight queries pull live rows from this plugin.
  var requiredAppItemKinds: [HostAppItemKind] { get }
  var onStatusChanged: (() -> Void)? { get set }
  var onLiveSourceChanged: ((String) -> Void)? { get set }

  func listens(to name: String) -> Bool
  func matchesEvent(_ event: PluginEvent) -> Bool
  func start()
  func stopAndWait(reason: String)
  func reload(reason: String)
  func setStatusObserved(_ observed: Bool)
  func setObservedStatusSegments(_ observed: Set<String>)
  func setLogLevel(_ level: ProtocolV1.LogLevel)
  func sendEvent(_ event: PluginEvent)
  func statusSnapshot() -> PluginStatus
  func statusBarInfo() -> PluginStatusBarInfo
  func perform(
    _ request: ProtocolV1.PerformParams,
    timeoutMs: Int?,
    completion: @escaping (PluginPerformOutcome) -> Void)
  func perform(
    kind: String,
    params: [String: Any],
    confirmed: Bool,
    timeoutMs: Int?,
    completion: @escaping (PluginPerformOutcome) -> Void)
  func search(
    source: String,
    query: String,
    scoped: Bool,
    completion: @escaping ([Candidate]) -> Void)
  /// Synchronous already-prepared rows for `source` when available in memory
  /// without blocking I/O or IPC, matching core `FlashSource.immediateCandidates`.
  func immediateCandidates(for source: String) -> [Candidate]?
  /// Whether `immediateCandidates(for:)` is authoritative and complete without
  /// needing a follow-up async `search` on open.
  var immediateCandidatesAreAuthoritative: Bool { get }
  func evaluate(
    _ request: QueryEvaluationRequest,
    completion: @escaping ([Candidate]) -> Void)
  func discoverTargets(context: AppContext, timeout: TimeInterval, resolveAtCommit: Bool)
    -> [JumpTarget]
  func discoverTargets(
    context: AppContext,
    timeout: TimeInterval,
    resolveAtCommit: Bool,
    completion: @escaping ([JumpTarget]) -> Void)
  func textGrid(context: AppContext, completion: @escaping (PluginTextGrid?) -> Void)
}

extension ManagedPlugin {
  var requiredAppItemKinds: [HostAppItemKind] { [] }
  var immediateCandidatesAreAuthoritative: Bool { false }

  func immediateCandidates(for source: String) -> [Candidate]? {
    _ = source
    return nil
  }

  func matchesEvent(_ event: PluginEvent) -> Bool {
    listens(to: event.name)
  }

  func setLogLevel(_ level: ProtocolV1.LogLevel) {
    _ = level
  }

  func stopAndWait() {
    stopAndWait(reason: "stop")
  }

  func perform(
    _ request: ProtocolV1.PerformParams,
    completion: @escaping (PluginPerformOutcome) -> Void
  ) {
    perform(request, timeoutMs: nil, completion: completion)
  }

  func perform(
    kind: String,
    params: [String: Any],
    confirmed: Bool = false,
    completion: @escaping (PluginPerformOutcome) -> Void
  ) {
    perform(
      kind: kind, params: params, confirmed: confirmed, timeoutMs: nil, completion: completion)
  }

  func discoverTargets(context: AppContext, timeout: TimeInterval) -> [JumpTarget] {
    discoverTargets(context: context, timeout: timeout, resolveAtCommit: true)
  }

  func discoverTargets(
    context: AppContext,
    timeout: TimeInterval,
    completion: @escaping ([JumpTarget]) -> Void
  ) {
    discoverTargets(
      context: context, timeout: timeout, resolveAtCommit: true, completion: completion)
  }
}

extension PluginProcess: ManagedPlugin {}

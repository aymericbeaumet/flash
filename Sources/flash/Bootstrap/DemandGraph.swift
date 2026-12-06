import Foundation

/// Explicit pure state machine computing per-plugin and per-sub-module demand
/// plus `idle_ttl_ms` eviction deadlines.
///
/// Even when a plugin is listed in `[plugins] enabled`, `DemandGraph` keeps it
/// strictly dormant (zero spawned processes, zero RAM) until at least one live
/// demand signal applies — and evicts idle on-demand plugins/modules once their
/// configured `idle_ttl_ms` expires with no active demand.
struct DemandGraph: Sendable, Equatable {
  enum Reason: Hashable, Sendable, CustomStringConvertible {
    case pushedCatalog
    case queryEvaluator
    case statusSegment(String)
    case runningApp(String)
    case residentListener
    case explicitDemand(String)
    case activeModule(String)

    var description: String {
      switch self {
      case .pushedCatalog: return "pushed_catalog"
      case .queryEvaluator: return "query_evaluator"
      case .statusSegment(let s): return "status:\(s)"
      case .runningApp(let b): return "app:\(b)"
      case .residentListener: return "listener"
      case .explicitDemand(let tag): return "demand:\(tag)"
      case .activeModule(let id): return "module:\(id)"
      }
    }
  }

  struct PluginDemand: Equatable, Sendable {
    var isDemanded: Bool
    var activeModules: Set<String>
    var reasons: Set<Reason>
    var idleTTLMs: Int?
    var idleSinceNs: UInt64?
  }

  /// Active regular application bundle IDs currently running on the system.
  private(set) var runningBundleIDs: Set<String> = []
  /// Currently observed status segments grouped by plugin ID.
  private(set) var observedStatusSegments: [String: Set<String>] = [:]
  /// Active transient demands (in-flight command, bang, search, service.call),
  /// keyed by `pluginID -> set of demand tags`.
  private(set) var activeDemands: [String: Set<String>] = [:]
  /// Timestamp (monotonic uptime ns) when an on-demand plugin last had activity
  /// and entered idle countdown awaiting `idle_ttl_ms` eviction.
  private(set) var idleSinceByPlugin: [String: UInt64] = [:]

  mutating func setRunningBundleIDs(_ bundleIDs: Set<String>) {
    runningBundleIDs = bundleIDs
  }

  mutating func setObservedStatusSegments(_ segmentsByPlugin: [String: Set<String>]) {
    observedStatusSegments = segmentsByPlugin
  }

  mutating func beginDemand(pluginID: String, tag: String) {
    activeDemands[pluginID, default: []].insert(tag)
    idleSinceByPlugin.removeValue(forKey: pluginID)
  }

  mutating func endDemand(pluginID: String, tag: String, nowNs: UInt64) {
    guard var tags = activeDemands[pluginID] else { return }
    tags.remove(tag)
    if tags.isEmpty {
      activeDemands.removeValue(forKey: pluginID)
      idleSinceByPlugin[pluginID] = nowNs
    } else {
      activeDemands[pluginID] = tags
    }
  }

  mutating func recordActivity(pluginID: String, nowNs: UInt64) {
    if activeDemands[pluginID]?.isEmpty ?? true {
      idleSinceByPlugin[pluginID] = nowNs
    }
  }

  mutating func markEvicted(pluginID: String) {
    idleSinceByPlugin.removeValue(forKey: pluginID)
  }

  /// Evaluates current demand for every manifest.
  func evaluate(
    manifests: [PluginManifest],
    terminalBundleIDs: Set<String> = [],
    nowNs: UInt64
  ) -> [String: PluginDemand] {
    var result: [String: PluginDemand] = [:]
    result.reserveCapacity(manifests.count)

    for manifest in manifests {
      result[manifest.id] = evaluateOne(
        manifest, terminalBundleIDs: terminalBundleIDs, nowNs: nowNs)
    }
    return result
  }

  /// Evaluates demand for a single plugin manifest.
  func evaluateOne(
    _ manifest: PluginManifest,
    terminalBundleIDs: Set<String> = [],
    nowNs: UInt64
  ) -> PluginDemand {
    guard manifest.hasRuntimeProcess else {
      return PluginDemand(
        isDemanded: false, activeModules: [], reasons: [], idleTTLMs: nil, idleSinceNs: nil)
    }

    var reasons = Set<Reason>()
    var activeModules = Set<String>()

    let observedSegs = observedStatusSegments[manifest.id] ?? []
    for seg in observedSegs where manifest.status.contains(seg) {
      reasons.insert(.statusSegment(seg))
    }

    if let tags = activeDemands[manifest.id], !tags.isEmpty {
      for tag in tags {
        reasons.insert(.explicitDemand(tag))
      }
    }

    // Evaluate declarative sub-modules if present.
    for module in manifest.modules {
      let statusHit = module.onStatus.contains { observedSegs.contains($0) }
      let demandTags = activeDemands[manifest.id] ?? []
      let bangHit = module.onBang.contains { demandTags.contains("bang:\($0)") }
      let cmdHit = module.onCommand.contains { demandTags.contains("command:\($0)") }
      let sourceHit = module.onSource.contains { demandTags.contains("source:\($0)") }
      let serviceHit = module.onService.contains { demandTags.contains("service:\($0)") }
      if statusHit || bangHit || cmdHit || sourceHit || serviceHit {
        activeModules.insert(module.id)
        reasons.insert(.activeModule(module.id))
      }
    }

    // App-scoped resident plugins (declaring `only_bundle_ids` or `only_terminals`
    // or `browser_engines` with no global pushed catalog) stay dormant while
    // none of their target apps is running!
    let scopedBundleIDs = targetBundleIDs(for: manifest, terminalBundleIDs: terminalBundleIDs)
    let matchedRunningApps = scopedBundleIDs.intersection(runningBundleIDs)
    if !scopedBundleIDs.isEmpty {
      if !matchedRunningApps.isEmpty {
        for app in matchedRunningApps {
          reasons.insert(.runningApp(app))
        }
      }
    } else {
      if !manifest.pushedSources.isEmpty {
        reasons.insert(.pushedCatalog)
      }
      if manifest.query != nil {
        reasons.insert(.queryEvaluator)
      }
      let statusObserved = !observedSegs.isEmpty
      if !manifest.isStatusBound && !manifest.isLiveBound && !manifest.listen.isEmpty {
        reasons.insert(.residentListener)
      } else if manifest.isStatusBound && statusObserved {
        reasons.insert(.residentListener)
      }
    }

    // Compute effective idle TTL from modules (minimum positive TTL across
    // declared modules for on-demand plugins).
    let effectiveIdleTTLMs: Int? = {
      let ttls = manifest.modules.compactMap(\.idleTTLMs).filter { $0 > 0 }
      return ttls.min()
    }()

    let idleSince = reasons.isEmpty ? idleSinceByPlugin[manifest.id] : nil
    let stillWithinTTL: Bool
    if let idleSince, let ttlMs = effectiveIdleTTLMs {
      let elapsedMs = nowNs >= idleSince ? Int((nowNs - idleSince) / 1_000_000) : 0
      stillWithinTTL = elapsedMs < ttlMs
    } else {
      stillWithinTTL = false
    }

    return PluginDemand(
      isDemanded: !reasons.isEmpty || stillWithinTTL,
      activeModules: activeModules,
      reasons: reasons,
      idleTTLMs: effectiveIdleTTLMs,
      idleSinceNs: idleSince)
  }

  /// Returns plugin IDs whose idle countdown has reached or exceeded `idle_ttl_ms`.
  func expiredIdlePlugins(
    manifests: [PluginManifest],
    terminalBundleIDs: Set<String> = [],
    nowNs: UInt64
  ) -> [String] {
    var expired: [String] = []
    for manifest in manifests {
      guard let idleSince = idleSinceByPlugin[manifest.id] else { continue }
      let state = evaluateOne(manifest, terminalBundleIDs: terminalBundleIDs, nowNs: nowNs)
      guard state.reasons.isEmpty, let ttlMs = state.idleTTLMs else { continue }
      let elapsedMs = nowNs >= idleSince ? Int((nowNs - idleSince) / 1_000_000) : 0
      if elapsedMs >= ttlMs {
        expired.append(manifest.id)
      }
    }
    return expired.sorted()
  }

  /// Shortest remaining milliseconds until the next idle plugin TTL expires,
  /// or `nil` when no idle countdown is active (disarming the scheduler).
  func nextEvictionDelayMs(
    manifests: [PluginManifest],
    terminalBundleIDs: Set<String> = [],
    nowNs: UInt64
  ) -> Int? {
    var earliestMs: Int?
    for manifest in manifests {
      guard let idleSince = idleSinceByPlugin[manifest.id] else { continue }
      let state = evaluateOne(manifest, terminalBundleIDs: terminalBundleIDs, nowNs: nowNs)
      guard state.reasons.isEmpty, let ttlMs = state.idleTTLMs else { continue }
      let elapsedMs = nowNs >= idleSince ? Int((nowNs - idleSince) / 1_000_000) : 0
      let remaining = max(1, ttlMs - elapsedMs)
      earliestMs = earliestMs.map { min($0, remaining) } ?? remaining
    }
    return earliestMs
  }

  private func targetBundleIDs(
    for manifest: PluginManifest,
    terminalBundleIDs: Set<String>
  ) -> Set<String> {
    var ids = Set(manifest.selector.onlyBundleIDs)
    if manifest.selector.onlyTerminals {
      ids.formUnion(terminalBundleIDs)
    }
    if ids.isEmpty, !manifest.browserEngines.engines.isEmpty {
      ids.formUnion(manifest.browserEngines.engines.keys)
    }
    return ids
  }
}

import Foundation

/// Host-mediated router and security policy enforcer for plugin-to-plugin
/// `service.call` RPCs.
///
/// Design invariants:
/// - **Zero-decode relay**: raw binary `payload` bytes pass untouched from
///   `host.service_call` into `service.call` and straight back in
///   `ServiceCallReply`.
/// - **Visibility**: `.internal` services are callable only by `"host"`.
/// - **Cycle & depth**: rejects any target already in `callChain` and rejects
///   calls exceeding `maxDepth` (4).
/// - **Monotonic deadline**: child deadline never exceeds its parent deadline.
/// - **Information-flow taint gate**: untrusted taint labels (`untrusted_web`,
///   `clipboard`, `user_query`) block `.external` and `.destructive` services
///   unless a user confirmation token is present.
/// - **Destructive confirmation**: `.destructive` services always require a
///   user confirmation token (either claimed from the active confirmed perform
///   or propagated from an already-confirmed parent call).
final class ServiceRegistry: @unchecked Sendable {
  static let hostOrigin = "host"
  static let maxDepth: UInt32 = 4
  static let untrustedTaints: Set<String> = ["untrusted_web", "clipboard", "user_query"]

  struct Provider: Equatable, Sendable {
    var pluginID: String
    var declaration: PluginServiceDeclaration
    var priority: Int
  }

  enum RoutingError: Error, Equatable, Sendable {
    case unknownService(String)
    case internalService(String)
    case cycleDetected([String])
    case depthExceeded(UInt32)
    case deadlineExceeded
    case taintBlocked(service: String, effect: PluginServiceDeclaration.Effect, taint: [String])
    case confirmationRequired(service: String)

    var message: String {
      switch self {
      case .unknownService(let service):
        return "unknown service '\(service)'"
      case .internalService(let service):
        return "service '\(service)' is internal"
      case .cycleDetected(let chain):
        return "service call cycle detected: \(chain.joined(separator: " -> "))"
      case .depthExceeded(let depth):
        return "service call depth \(depth) exceeds maximum \(ServiceRegistry.maxDepth)"
      case .deadlineExceeded:
        return "service call deadline exceeded"
      case .taintBlocked(let service, let effect, let taint):
        return
          "service '\(service)' (\(effect.rawValue)) blocked by taint [\(taint.joined(separator: ", "))] without confirmation"
      case .confirmationRequired(let service):
        return "destructive service '\(service)' requires user confirmation"
      }
    }
  }

  struct DispatchPlan: Equatable, Sendable {
    var targetPluginID: String
    var declaration: PluginServiceDeclaration
    var nextContext: ProtocolV1.ServiceCallContext
    var effectiveTimeoutMs: Int
  }

  /// Pure routing and security evaluation for one `service.call` hop.
  static func evaluateCall(
    callerID: String,
    service: String,
    requestedTimeoutMs: UInt32?,
    parentContext: ProtocolV1.ServiceCallContext?,
    callerTaint: [String] = [],
    confirmedByUser: Bool = false,
    providers: [Provider],
    nowNs: UInt64
  ) -> Result<DispatchPlan, RoutingError> {
    guard let provider = resolveProvider(service: service, in: providers) else {
      return .failure(.unknownService(service))
    }

    // 1. Visibility check: `.internal` services are host-only.
    if provider.declaration.visibility == .internal && callerID != hostOrigin {
      return .failure(.internalService(service))
    }

    // 2. Cycle and max-depth checks.
    let currentChain = parentContext?.callChain ?? [callerID]
    let nextDepth = (parentContext?.depth ?? 0) &+ 1
    if currentChain.contains(provider.pluginID) {
      return .failure(.cycleDetected(currentChain + [provider.pluginID]))
    }
    if nextDepth > maxDepth {
      return .failure(.depthExceeded(nextDepth))
    }

    // 3. Monotonic deadline propagation.
    let requestedMs = min(
      max(1, Int(requestedTimeoutMs ?? UInt32(PluginProtocol.performDeadlineMs))),
      PluginProtocol.performDeadlineMs)
    let requestedDeadlineNs = nowNs &+ UInt64(requestedMs) &* 1_000_000
    let parentDeadlineNs = parentContext?.deadlineNs
    let effectiveDeadlineNs = min(parentDeadlineNs ?? UInt64.max, requestedDeadlineNs)
    guard effectiveDeadlineNs > nowNs else {
      return .failure(.deadlineExceeded)
    }
    let remainingMs = max(1, Int((effectiveDeadlineNs - nowNs) / 1_000_000))

    // 4. Information-flow taint and destructive confirmation gates.
    let mergedTaint = Set(parentContext?.taint ?? []).union(callerTaint).sorted()
    let confirmedToken: String?
    if let existingToken = parentContext?.confirmedToken, !existingToken.isEmpty {
      confirmedToken = existingToken
    } else if confirmedByUser {
      confirmedToken = UUID().uuidString
    } else {
      confirmedToken = nil
    }

    let effect = provider.declaration.effect
    let hasUntrustedTaint = !Set(mergedTaint).isDisjoint(with: untrustedTaints)
    if (effect == .destructive || effect == .external) && hasUntrustedTaint
      && confirmedToken == nil
    {
      return .failure(.taintBlocked(service: service, effect: effect, taint: mergedTaint))
    }
    if effect == .destructive && confirmedToken == nil {
      return .failure(.confirmationRequired(service: service))
    }

    let nextContext = ProtocolV1.ServiceCallContext(
      origin: parentContext?.origin ?? callerID,
      callChain: currentChain + [provider.pluginID],
      depth: nextDepth,
      deadlineNs: effectiveDeadlineNs,
      confirmedToken: confirmedToken,
      taint: mergedTaint)
    return .success(
      DispatchPlan(
        targetPluginID: provider.pluginID,
        declaration: provider.declaration,
        nextContext: nextContext,
        effectiveTimeoutMs: remainingMs))
  }

  /// Resolves either a bare interface (`"llm.v1"`) or an explicitly qualified
  /// `"<plugin_id>/<interface>"` name.
  static func resolveProvider(service: String, in providers: [Provider]) -> Provider? {
    let trimmed = service.trimmed
    guard !trimmed.isEmpty else { return nil }
    if let slash = trimmed.firstIndex(of: "/") {
      let targetPlugin = String(trimmed[..<slash])
      let interface = String(trimmed[trimmed.index(after: slash)...])
      return providers.first {
        $0.pluginID == targetPlugin && $0.declaration.interface == interface
      }
    }
    return
      providers
      .filter { $0.declaration.interface == trimmed }
      .sorted { lhs, rhs in
        if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
        return lhs.pluginID < rhs.pluginID
      }
      .first
  }

  /// Implicit taint labels inferred from a caller's declared capabilities.
  static func implicitTaint(for capabilities: Set<PluginCapability>) -> [String] {
    var taint: [String] = []
    if capabilities.contains(.networkFetch) {
      taint.append("untrusted_web")
    }
    if capabilities.contains(.clipboardRead) {
      taint.append("clipboard")
    }
    return taint
  }

  // MARK: - Live provider index

  private let lock = NSLock()
  private var providers: [Provider] = []

  func updateProviders(from manifests: [PluginManifest]) {
    var next: [Provider] = []
    for manifest in manifests {
      for decl in manifest.services {
        next.append(
          Provider(pluginID: manifest.id, declaration: decl, priority: manifest.priority))
      }
    }
    lock.lock()
    providers = next
    lock.unlock()
  }

  func currentProviders() -> [Provider] {
    lock.lock()
    defer { lock.unlock() }
    return providers
  }
}

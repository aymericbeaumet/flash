import Foundation

/// Result of optional post-transcription text polishing (`dictation.postprocess.v1`).
public struct TranscriptPolishResult: Equatable, Sendable {
  public let text: String
  public let wasEnhanced: Bool
  public let fallbackReason: String?
  public let durationMs: Double

  public init(
    text: String,
    wasEnhanced: Bool,
    fallbackReason: String? = nil,
    durationMs: Double = 0
  ) {
    self.text = text
    self.wasEnhanced = wasEnhanced
    self.fallbackReason = fallbackReason
    self.durationMs = durationMs
  }
}

/// Reachability and model readiness snapshot returned by an `llm.v1` service provider.
public struct LLMServiceStatus: Equatable, Sendable {
  public let reachable: Bool
  public let modelAvailable: Bool
  public let endpoint: String
  public let model: String
  public let locality: ExecutionLocality
  public let detail: String?

  public init(
    reachable: Bool,
    modelAvailable: Bool,
    endpoint: String,
    model: String,
    locality: ExecutionLocality = .local,
    detail: String? = nil
  ) {
    self.reachable = reachable
    self.modelAvailable = modelAvailable
    self.endpoint = endpoint
    self.model = model
    self.locality = locality
    self.detail = detail
  }

  /// Maps this status snapshot into the standard `CapabilityProvider` health shape.
  public func providerHealth() -> ProviderHealth {
    if reachable && modelAvailable {
      return ProviderHealth(
        available: true,
        locality: locality,
        detail: "LLM \(model) ready at \(endpoint).")
    }
    if reachable {
      return ProviderHealth(
        available: false,
        locality: locality,
        detail: detail ?? "Model \(model) is not pulled at \(endpoint).",
        missingFiles: model.isEmpty ? [] : [model])
    }
    return ProviderHealth(
      available: false,
      locality: locality,
      detail: detail ?? "LLM service not reachable at \(endpoint).")
  }
}

/// Post-transcription dictation enhancer backed by plugin services
/// (`dictation.postprocess.v1` and `llm.v1`) or an injected test double.
public protocol DictationPostProcessor: Sendable {
  /// Best-effort speculative model warmup fired when recording begins.
  func prewarm() async

  /// Polishes `raw` into cleaned prose, falling back losslessly to `raw` on any failure.
  func polish(raw: String, vocabulary: [String], timeoutMs: Int) async -> TranscriptPolishResult

  /// Probes underlying `llm.v1` service reachability and model availability for diagnostics.
  func checkLLMStatus() async -> LLMServiceStatus?
}

extension DictationPostProcessor {
  public func prewarm() async {}
  public func checkLLMStatus() async -> LLMServiceStatus? { nil }
}

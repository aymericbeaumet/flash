import Foundation

/// Where a capability provider executes inference or I/O.
public enum ExecutionLocality: String, Codable, Sendable, Equatable {
  case local
  case remote
}

/// Capabilities that a concrete `CapabilityProvider` can expose.
/// A single provider (e.g., an Ollama or multimodal runtime) may declare
/// multiple capabilities and conform to multiple sub-protocols simultaneously.
public enum ProviderCapability: String, Codable, Sendable, Hashable, CaseIterable {
  case ocr
  case stt
  case vad
  case llm
}

/// Standardized health snapshot returned by any `CapabilityProvider`.
public struct ProviderHealth: Equatable, Sendable {
  public let available: Bool
  public let locality: ExecutionLocality
  public let detail: String
  public let missingFiles: [String]

  public init(
    available: Bool,
    locality: ExecutionLocality,
    detail: String = "",
    missingFiles: [String] = []
  ) {
    self.available = available
    self.locality = locality
    self.detail = detail
    self.missingFiles = missingFiles
  }
}

/// Base contract for pluggable local or remote capability providers.
public protocol CapabilityProvider: Sendable {
  var id: String { get }
  var locality: ExecutionLocality { get }
  var capabilities: Set<ProviderCapability> { get }
  func healthCheck() async -> ProviderHealth
}

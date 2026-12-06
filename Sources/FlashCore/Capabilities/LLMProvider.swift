import Foundation

/// One chat turn passed to an `LLMProvider`.
public struct LLMMessage: Equatable, Sendable {
  public enum Role: String, Codable, Sendable {
    case system
    case user
    case assistant
  }

  public let role: Role
  public let content: String

  public init(role: Role, content: String) {
    self.role = role
    self.content = content
  }
}

/// General-purpose completion request accepted by any `LLMProvider`.
public struct LLMRequest: Equatable, Sendable {
  public let messages: [LLMMessage]
  public let temperature: Double
  public let topP: Double
  public let maxTokens: Int?
  public let contextWindow: Int?
  public let timeoutMs: Int

  public init(
    messages: [LLMMessage],
    temperature: Double = 0.1,
    topP: Double = 0.9,
    maxTokens: Int? = nil,
    contextWindow: Int? = nil,
    timeoutMs: Int = 5_000
  ) {
    self.messages = messages
    self.temperature = temperature
    self.topP = topP
    self.maxTokens = maxTokens
    self.contextWindow = contextWindow
    self.timeoutMs = timeoutMs
  }
}

/// Text completion response returned by an `LLMProvider`.
public struct LLMResponse: Equatable, Sendable {
  public let text: String
  public let latencyMs: Double

  public init(text: String, latencyMs: Double = 0) {
    self.text = text
    self.latencyMs = latencyMs
  }
}

/// Typed errors raised by `LLMProvider` implementations.
public enum LLMProviderError: Error, LocalizedError, Equatable, Sendable {
  case invalidEndpoint(String)
  case remoteEndpointNotAllowed(String)
  case encodeFailed
  case timeout
  case networkError(String)
  case invalidResponse
  case httpStatus(Int)
  case invalidJSON
  case emptyResponse

  public var errorDescription: String? {
    switch self {
    case .invalidEndpoint(let endpoint):
      return "Invalid LLM endpoint URL: \(endpoint)"
    case .remoteEndpointNotAllowed(let endpoint):
      return "Remote LLM endpoint is disabled unless allowRemote is true: \(endpoint)"
    case .encodeFailed:
      return "Failed to encode LLM request payload."
    case .timeout:
      return "LLM request timed out."
    case .networkError(let detail):
      return "LLM network error: \(detail)"
    case .invalidResponse:
      return "Non-HTTP response from LLM endpoint."
    case .httpStatus(let code):
      return "LLM endpoint returned HTTP \(code)."
    case .invalidJSON:
      return "Failed to decode LLM response JSON."
    case .emptyResponse:
      return "LLM returned an empty response."
    }
  }
}

/// Pluggable large language model capability provider.
public protocol LLMProvider: CapabilityProvider {
  func prewarm() async throws
  func complete(_ request: LLMRequest) async throws -> LLMResponse
}

extension LLMProvider {
  public var capabilities: Set<ProviderCapability> { [.llm] }
}

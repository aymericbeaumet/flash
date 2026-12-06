import Foundation

/// Transcription result produced by an `STTProvider` for one audio buffer.
public struct STTResult: Equatable, Sendable {
  public let text: String
  public let tokenCount: Int
  public let durationMs: Double

  public init(text: String, tokenCount: Int = 0, durationMs: Double = 0) {
    self.text = text
    self.tokenCount = tokenCount
    self.durationMs = durationMs
  }
}

/// Pluggable voice activity detection capability provider producing speech
/// probability `[0, 1]` per PCM frame.
public protocol VADProvider: CapabilityProvider {
  func prewarm() async throws
  func reset()
  func speechProbability(for samples: [Float]) throws -> Float
}

extension VADProvider {
  public var capabilities: Set<ProviderCapability> { [.vad] }
}

/// Pluggable speech-to-text capability provider transcribing mono PCM samples.
public protocol STTProvider: CapabilityProvider {
  func prewarm() async throws
  func transcribe(samples: [Float], sampleRate: Int) async throws -> STTResult
}

extension STTProvider {
  public var capabilities: Set<ProviderCapability> { [.stt] }
}

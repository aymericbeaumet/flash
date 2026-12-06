import FlashCore
import Foundation
import os

/// Host adapter bridging `DictationPipeline`'s `DictationPostProcessor` protocol
/// onto the plugin service bus (`dictation.postprocess.v1` -> `llm.v1`).
final class PluginDictationPostProcessor: DictationPostProcessor, @unchecked Sendable {
  typealias ServiceInvoker =
    @Sendable (
      _ service: String,
      _ method: String,
      _ payload: Data,
      _ timeoutMs: UInt32?,
      _ completion: @escaping (ProtocolV1.ReplyOutcome) -> Void
    ) -> () -> Void

  private let invoke: ServiceInvoker

  init(pluginManager: PluginManager) {
    self.invoke = { [weak pluginManager] service, method, payload, timeoutMs, completion in
      guard let pluginManager else {
        completion(.error("plugin manager unavailable"))
        return {}
      }
      return pluginManager.invokeServiceFromHost(
        service: service,
        method: method,
        payload: payload,
        timeoutMs: timeoutMs,
        completion: completion)
    }
  }

  init(invoke: @escaping ServiceInvoker) {
    self.invoke = invoke
  }

  func prewarm() async {
    _ = await callService(
      service: "dictation.postprocess.v1",
      method: "prewarm",
      payload: Data("{}".utf8),
      timeoutMs: 10_000)
  }

  func polish(raw: String, vocabulary: [String], timeoutMs: Int) async -> TranscriptPolishResult {
    let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedRaw.isEmpty else {
      return TranscriptPolishResult(text: raw, wasEnhanced: false, fallbackReason: "empty_input")
    }

    let clock = ContinuousClock()
    let start = clock.now
    let clampedTimeout = max(timeoutMs, 50)
    let request = PolishRequest(
      raw: trimmedRaw, vocabulary: vocabulary, timeoutMs: UInt32(clamping: clampedTimeout))
    guard let payload = try? JSONEncoder().encode(request) else {
      return TranscriptPolishResult(
        text: raw, wasEnhanced: false, fallbackReason: "encode_failed",
        durationMs: Self.durationMillis(start.duration(to: clock.now)))
    }

    let wireTimeout = UInt32(clamping: min(clampedTimeout + 1_500, 30_000))
    let outcome = await callService(
      service: "dictation.postprocess.v1",
      method: "polish",
      payload: payload,
      timeoutMs: wireTimeout)

    let wallElapsedMs = Self.durationMillis(start.duration(to: clock.now))
    switch outcome {
    case .ok(let data):
      guard
        let wireReply = try? ProtocolV1.ServiceCallReply.decodeBinary(data),
        let reply = try? JSONDecoder().decode(PolishReply.self, from: wireReply.payload)
      else {
        return TranscriptPolishResult(
          text: raw, wasEnhanced: false, fallbackReason: "invalid_json", durationMs: wallElapsedMs)
      }
      let durationMs = reply.durationMs > 0 ? reply.durationMs : wallElapsedMs
      if reply.wasEnhanced {
        let normalized = reply.text.precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty else {
          return TranscriptPolishResult(
            text: raw, wasEnhanced: false, fallbackReason: "empty_output", durationMs: durationMs)
        }
        return TranscriptPolishResult(
          text: normalized, wasEnhanced: true, fallbackReason: nil, durationMs: durationMs)
      }
      return TranscriptPolishResult(
        text: raw, wasEnhanced: false, fallbackReason: reply.fallbackReason ?? "provider_error",
        durationMs: durationMs)
    case .unhandled:
      return TranscriptPolishResult(
        text: raw, wasEnhanced: false, fallbackReason: "service_unhandled",
        durationMs: wallElapsedMs)
    case .error(let message):
      let reason = message.lowercased().contains("timeout") ? "timeout" : "service_unavailable"
      return TranscriptPolishResult(
        text: raw, wasEnhanced: false, fallbackReason: reason, durationMs: wallElapsedMs)
    }
  }

  func checkLLMStatus() async -> LLMServiceStatus? {
    let outcome = await callService(
      service: "llm.v1",
      method: "status",
      payload: Data("{}".utf8),
      timeoutMs: 4_000)
    switch outcome {
    case .ok(let data):
      guard
        let wireReply = try? ProtocolV1.ServiceCallReply.decodeBinary(data),
        let reply = try? JSONDecoder().decode(StatusReply.self, from: wireReply.payload)
      else {
        return LLMServiceStatus(
          reachable: false, modelAvailable: false, endpoint: "llm.v1", model: "",
          detail: "Invalid JSON response from llm.v1 status.")
      }
      let locality: ExecutionLocality = reply.locality == "remote" ? .remote : .local
      return LLMServiceStatus(
        reachable: reply.reachable,
        modelAvailable: reply.modelAvailable,
        endpoint: reply.endpoint,
        model: reply.model,
        locality: locality,
        detail: reply.detail)
    case .unhandled:
      return LLMServiceStatus(
        reachable: false, modelAvailable: false, endpoint: "llm.v1", model: "",
        detail: "llm.v1 status returned unhandled")
    case .error(let message):
      return LLMServiceStatus(
        reachable: false, modelAvailable: false, endpoint: "llm.v1", model: "",
        detail: message)
    }
  }

  private final class CancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var cancelAction: (() -> Void)?

    func install(_ action: @escaping () -> Void) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if cancelled { return false }
      cancelAction = action
      return true
    }

    func clear() {
      lock.lock()
      cancelAction = nil
      lock.unlock()
    }

    func cancel() {
      lock.lock()
      cancelled = true
      let action = cancelAction
      cancelAction = nil
      lock.unlock()
      action?()
    }

    var isCancelled: Bool {
      lock.lock()
      defer { lock.unlock() }
      return cancelled
    }
  }

  private func callService(
    service: String,
    method: String,
    payload: Data,
    timeoutMs: UInt32
  ) async -> ProtocolV1.ReplyOutcome {
    if Task.isCancelled {
      return .error("cancelled")
    }
    let cancelState = CancelState()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let finish: @Sendable (ProtocolV1.ReplyOutcome) -> Void = { outcome in
          let shouldResume = resumed.withLock { done -> Bool in
            guard !done else { return false }
            done = true
            return true
          }
          if shouldResume {
            continuation.resume(returning: outcome)
          }
        }
        if cancelState.isCancelled {
          finish(.error("cancelled"))
          return
        }
        let cancel = invoke(service, method, payload, timeoutMs) { outcome in
          cancelState.clear()
          finish(outcome)
        }
        if !cancelState.install(cancel) {
          cancel()
          finish(.error("cancelled"))
        }
      }
    } onCancel: {
      cancelState.cancel()
    }
  }

  private struct PolishRequest: Encodable {
    let raw: String
    let vocabulary: [String]
    let timeoutMs: UInt32

    enum CodingKeys: String, CodingKey {
      case raw
      case vocabulary
      case timeoutMs = "timeout_ms"
    }
  }

  private struct PolishReply: Decodable {
    let text: String
    let wasEnhanced: Bool
    let fallbackReason: String?
    let durationMs: Double

    enum CodingKeys: String, CodingKey {
      case text
      case wasEnhanced = "was_enhanced"
      case fallbackReason = "fallback_reason"
      case durationMs = "duration_ms"
    }
  }

  private struct StatusReply: Decodable {
    let reachable: Bool
    let modelAvailable: Bool
    let endpoint: String
    let model: String
    let locality: String?
    let detail: String?

    enum CodingKeys: String, CodingKey {
      case reachable
      case modelAvailable = "model_available"
      case endpoint
      case model
      case locality
      case detail
    }
  }

  private static func durationMillis(_ duration: Duration) -> Double {
    let comps = duration.components
    return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1e15
  }
}

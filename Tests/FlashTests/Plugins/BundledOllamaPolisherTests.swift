import FlashCore
import Foundation
import XCTest
import os

@testable import flash

/// Real sandboxed `polisher` -> `ollama` plugin-to-plugin `service.call`
/// integration over a stubbed `URLProtocol` (zero real network): proves
/// `dictation.postprocess.v1` -> `llm.v1` -> `host.fetch` (`POST` +
/// `fetch_loopback`), NFC normalization, lossless fallbacks, and `/api/tags`
/// health probing all work end to end.
final class BundledOllamaPolisherTests: XCTestCase {
  private var manager: PluginManager!
  private var dataDir: URL!

  private struct RecordedHTTPRequest: Sendable {
    let url: URL?
    let method: String?
    let contentType: String?
    let body: Data?
  }

  private final class OllamaStubProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest, Data?) -> Result<(HTTPURLResponse, Data), Error>

    private struct State: Sendable {
      var handler: Handler?
      var requests: [RecordedHTTPRequest] = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func install(handler: @escaping Handler) -> URLSessionConfiguration {
      state.withLock {
        $0.handler = handler
        $0.requests = []
      }
      let cfg = URLSessionConfiguration.ephemeral
      cfg.protocolClasses = [OllamaStubProtocol.self]
      return cfg
    }

    static func recordedRequests() -> [RecordedHTTPRequest] {
      state.withLock(\.requests)
    }

    static func reset() {
      state.withLock {
        $0.handler = nil
        $0.requests = []
      }
    }

    override class func canInit(with request: URLRequest) -> Bool {
      request.url?.host == "127.0.0.1" && request.url?.port == 11434
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
      let body = readBody(from: request)
      let reqURL = request.url
      let reqMethod = request.httpMethod
      let reqCT = request.value(forHTTPHeaderField: "Content-Type")
      let handler = Self.state.withLock { state -> Handler? in
        state.requests.append(
          RecordedHTTPRequest(
            url: reqURL,
            method: reqMethod,
            contentType: reqCT,
            body: body))
        return state.handler
      }
      guard let handler else {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        return
      }
      switch handler(request, body) {
      case .success(let (response, data)):
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
      case .failure(let error):
        client?.urlProtocol(self, didFailWithError: error)
      }
    }

    override func stopLoading() {}

    private func readBody(from request: URLRequest) -> Data? {
      if let body = request.httpBody { return body }
      guard let stream = request.httpBodyStream else { return nil }
      stream.open()
      defer { stream.close() }
      var data = Data()
      var buffer = [UInt8](repeating: 0, count: 4_096)
      while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count > 0 { data.append(buffer, count: count) } else { break }
      }
      return data
    }
  }

  private func makeConfig(ollamaSettings: [String: PluginConfigValue] = [:]) -> Config {
    var config = Config()
    config.plugins.enabled = ["ollama", "polisher"]
    config.plugins.watchingEnabled = false
    if !ollamaSettings.isEmpty {
      config.plugins.settings["ollama"] = ollamaSettings
    }
    return config
  }

  override func setUpWithError() throws {
    dataDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-ollama-polisher-\(UUID().uuidString)")
    manager = PluginManager(baseDataDir: dataDir)
  }

  override func tearDown() {
    manager?.stop()
    OllamaStubProtocol.reset()
    if let dataDir { try? FileManager.default.removeItem(at: dataDir) }
  }

  private func startManager(
    ollamaSettings: [String: PluginConfigValue] = [:],
    handler: @escaping OllamaStubProtocol.Handler
  ) {
    manager.hostRPC.hostFetchConfiguration = OllamaStubProtocol.install(handler: handler)
    manager.hostRPC.blockedLoopbackPortsProvider = { [4242, 4318] }
    manager.start(config: makeConfig(ollamaSettings: ollamaSettings))
    waitUntilTrue("ollama and polisher manifests loaded") {
      let ids = Set(self.manager.pluginStatuses().map(\.id))
      return ids.contains("ollama") && ids.contains("polisher")
    }
  }

  func testSandboxedPolisherToOllamaServiceCallAndNFCNormalization() async throws {
    let nfdContent = "Bonjour, un cafe\u{0301} avec FluidAudio."
    startManager { request, _ in
      let url = request.url!
      if url.path == "/api/tags" {
        let response = HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: nil,
          headerFields: ["Content-Type": "application/json"])!
        let data = Data(
          #"{"models":[{"name":"ministral-3:8b"},{"name":"llama3:latest"}]}"#.utf8)
        return .success((response, data))
      }
      if url.path == "/api/chat" {
        let response = HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: nil,
          headerFields: ["Content-Type": "application/json"])!
        let payload = try! JSONSerialization.data(
          withJSONObject: [
            "message": ["role": "assistant", "content": "<transcript>\(nfdContent)</transcript>"]
          ])
        return .success((response, payload))
      }
      return .failure(URLError(.badURL))
    }

    // Both service plugins start dormant (no running process) until invoked.
    for id in ["ollama", "polisher"] {
      let status = try XCTUnwrap(manager.pluginStatuses().first { $0.id == id })
      XCTAssertNotEqual(status.state, "running", "\(id) should stay dormant until service.call")
      XCTAssertNil(status.pid, "\(id) should have no PID before first service.call")
    }

    let processor = PluginDictationPostProcessor(pluginManager: manager)

    // 1. Prewarm flows polisher -> ollama -> POST /api/chat
    await processor.prewarm()

    // 2. Polish flows polisher -> ollama -> POST /api/chat and NFC-normalizes output.
    let result = await processor.polish(
      raw: "euh bonjour un cafe avec fluidaudio",
      vocabulary: ["FluidAudio", "Parakeet"],
      timeoutMs: 4_000)
    XCTAssertTrue(result.wasEnhanced, "expected enhanced result, got \(result)")
    XCTAssertNil(result.fallbackReason)
    XCTAssertEqual(result.text, "Bonjour, un café avec FluidAudio.")
    XCTAssertEqual(result.text, result.text.precomposedStringWithCanonicalMapping)

    // 3. Status probes GET /api/tags directly on llm.v1.
    let rawStatus = await processor.checkLLMStatus()
    let status = try XCTUnwrap(rawStatus)
    XCTAssertTrue(status.reachable)
    XCTAssertTrue(status.modelAvailable)
    XCTAssertEqual(status.model, "ministral-3:8b")
    XCTAssertEqual(status.locality, .local)

    // Verify wire HTTP calls captured at the host fetch seam.
    let requests = OllamaStubProtocol.recordedRequests()
    XCTAssertEqual(requests.count, 3)

    XCTAssertEqual(requests[0].method, "POST")
    XCTAssertEqual(requests[0].url?.path, "/api/chat")
    XCTAssertEqual(requests[0].contentType, "application/json")
    let prewarmJSON = try XCTUnwrap(
      JSONSerialization.jsonObject(with: try XCTUnwrap(requests[0].body)) as? [String: Any])
    XCTAssertEqual(prewarmJSON["model"] as? String, "ministral-3:8b")
    XCTAssertEqual(prewarmJSON["keep_alive"] as? String, "30m")
    XCTAssertEqual((prewarmJSON["messages"] as? [Any])?.count, 0)

    XCTAssertEqual(requests[1].method, "POST")
    XCTAssertEqual(requests[1].url?.path, "/api/chat")
    let chatJSON = try XCTUnwrap(
      JSONSerialization.jsonObject(with: try XCTUnwrap(requests[1].body)) as? [String: Any])
    XCTAssertEqual(chatJSON["stream"] as? Bool, false)
    let messages = try XCTUnwrap(chatJSON["messages"] as? [[String: String]])
    XCTAssertEqual(messages.count, 2)
    XCTAssertEqual(messages[0]["role"], "system")
    XCTAssertTrue(messages[0]["content"]?.contains("FluidAudio, Parakeet") == true)
    XCTAssertEqual(messages[1]["role"], "user")
    XCTAssertEqual(
      messages[1]["content"], "<transcript>\neuh bonjour un cafe avec fluidaudio\n</transcript>")

    XCTAssertEqual(requests[2].method, "GET")
    XCTAssertEqual(requests[2].url?.path, "/api/tags")
  }

  func testPolisherFallsBackLosslesslyOnOllamaHTTPErrorAndHallucinationExplosion() async {
    let raw = "Please deploy the server before noon."
    let mode = OSAllocatedUnfairLock(initialState: "http500")
    startManager { request, _ in
      let url = request.url!
      switch mode.withLock({ $0 }) {
      case "http500":
        let response = HTTPURLResponse(
          url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
        return .success((response, Data()))
      default:
        let exploded = String(repeating: "Sure! Here is a long helpful answer. ", count: 12)
        let response = HTTPURLResponse(
          url: url, statusCode: 200, httpVersion: nil,
          headerFields: ["Content-Type": "application/json"])!
        let payload = try! JSONSerialization.data(
          withJSONObject: ["message": ["role": "assistant", "content": exploded]])
        return .success((response, payload))
      }
    }

    let processor = PluginDictationPostProcessor(pluginManager: manager)

    let httpErr = await processor.polish(raw: raw, vocabulary: [], timeoutMs: 4_000)
    XCTAssertEqual(httpErr.text, raw)
    XCTAssertFalse(httpErr.wasEnhanced)
    XCTAssertEqual(httpErr.fallbackReason, "http_status_500")

    mode.withLock { $0 = "explosion" }
    let explosion = await processor.polish(raw: raw, vocabulary: [], timeoutMs: 4_000)
    XCTAssertEqual(explosion.text, raw)
    XCTAssertFalse(explosion.wasEnhanced)
    XCTAssertEqual(explosion.fallbackReason, "hallucination_explosion")
  }
}

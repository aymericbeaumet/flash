import FlashCore
import Foundation
import XCTest
import os

@testable import flash

/// End-to-end integration tests for the Seatbelt-sandboxed `telemetry` plugin:
/// loopback-only Seatbelt profile (`network_listen`, zero `network-outbound`),
/// live OTLP/HTTP JSON + safe-Swift gzip ingestion, security refusals, live
/// `telemetry:state` / `telemetry:values` raw-state pushes, `GET /api/telemetry`
/// snapshot, `metrics record` + `FlashTelemetry` mirroring, live token updates,
/// and `TelemetryExporter` loop-guard refusal.
final class BundledTelemetryPluginTests: XCTestCase {
  private var manager: PluginManager!
  private var coordinator: TelemetryCoordinator!
  private var dataDir: URL!

  private func makeConfig(enabled: Bool = true, port: Int = 0, token: String = "") -> Config {
    var config = Config()
    config.plugins.enabled = ["telemetry"]
    config.plugins.watchingEnabled = false
    config.telemetry.receiver.enabled = enabled
    config.telemetry.receiver.port = port
    config.telemetry.receiver.token = token
    return config
  }

  override func setUpWithError() throws {
    dataDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-telemetry-plugin-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    manager = PluginManager(baseDataDir: dataDir)
    coordinator = TelemetryCoordinator()
    manager.onPluginRawState = { [weak coordinator] pluginID, key, value in
      if pluginID == "telemetry" {
        coordinator?.handleRawState(key: key, value: value)
      }
    }
    coordinator.wire(
      pluginManager: manager,
      stateChanged: {},
      observedChanged: {})
  }

  override func tearDown() {
    coordinator?.stop()
    manager?.stop()
    if let dataDir { try? FileManager.default.removeItem(at: dataDir) }
  }

  private func post(
    port: Int, path: String, body: Data, contentType: String = "application/json",
    contentEncoding: String? = nil, headers: [String: String] = [:]
  ) throws -> (status: Int, body: Data) {
    let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)\(path)"))
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    if let contentEncoding {
      request.setValue(contentEncoding, forHTTPHeaderField: "Content-Encoding")
    }
    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
    let exp = expectation(description: "POST \(path)")
    let result = OSAllocatedUnfairLock<(Int, Data)?>(initialState: nil)
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    session.dataTask(with: request) { data, response, _ in
      if let http = response as? HTTPURLResponse {
        result.withLock { $0 = (http.statusCode, data ?? Data()) }
      }
      exp.fulfill()
    }.resume()
    wait(for: [exp], timeout: 8)
    return try XCTUnwrap(result.withLock { $0 })
  }

  func testSeatbeltProfileScopesLoopbackListenOnlyAndDeniesOutbound() throws {
    let root = TestPaths.repoRoot.appendingPathComponent("Plugins/telemetry")
    let manifest = try PluginManifest.load(from: root)
    XCTAssertTrue(manifest.capabilities.contains(.networkListen))
    XCTAssertFalse(manifest.capabilities.contains(.network))

    let enabledProfile = try XCTUnwrap(
      PluginSandbox.resolvedSandboxProfile(
        manifest: manifest,
        settings: ["enabled": .bool(true), "port": .int(4318)],
        root: root,
        dataDir: dataDir.appendingPathComponent("telemetry")
      ).profile)
    XCTAssertTrue(enabledProfile.contains("(allow system-socket (socket-domain AF_INET))"))
    XCTAssertTrue(enabledProfile.contains("(allow network-bind (local ip \"localhost:4318\"))"))
    XCTAssertTrue(enabledProfile.contains("(allow network-inbound (local ip \"localhost:4318\"))"))
    XCTAssertFalse(enabledProfile.contains("(allow network-outbound)"))

    let disabledProfile = try XCTUnwrap(
      PluginSandbox.resolvedSandboxProfile(
        manifest: manifest,
        settings: ["enabled": .bool(false), "port": .int(4318)],
        root: root,
        dataDir: dataDir.appendingPathComponent("telemetry")
      ).profile)
    XCTAssertFalse(disabledProfile.contains("network-bind"))
    XCTAssertFalse(disabledProfile.contains("network-inbound"))
    XCTAssertFalse(disabledProfile.contains("AF_INET"))
  }

  func testSandboxedOTLPReceiverIngestsPlainAndGzippedPayloadsObservesRecordsAndGuardsLoop() throws
  {
    let config = makeConfig(enabled: true, port: 0)
    coordinator.configure(config.telemetry)
    manager.start(config: config)

    waitUntilTrue("telemetry plugin bound loopback port") {
      self.coordinator.sink.receiverStateSnapshot().listeningPort != nil
    }
    let port = try XCTUnwrap(coordinator.sink.receiverStateSnapshot().listeningPort)
    XCTAssertGreaterThan(port, 0)

    // 1. Observe metrics via TelemetryPluginBridge before ingestion.
    coordinator.sink.observe(keys: [
      "flash.otel.count:flash.hints.latency[origin=key]",
      "flash.otel.total:flash.plugin.restarts[plugin=tmux][service.name=flash]",
      "flash.otel:disk.free",
    ])

    // 2. Post outbound-encoded & pure-safe-Swift-gzipped OTLP metrics (round-trips Swift gzip -> Rust gunzip!).
    let recorder = TelemetryRecorder(signals: [.metrics, .logs, .traces])
    recorder.record(.hintsLatency, 42, attributes: ["origin": "key", "surface": "targets"])
    recorder.record(.pluginRestarts, 2, attributes: ["plugin": "tmux"])
    let batch = recorder.drain(maxItems: 10)
    let metricsReq = TelemetryExportBuilder.metrics(
      batch.metrics ?? [], resource: ["service.name": "flash"], version: "1.0.0",
      startNs: recorder.startNs)
    let metricsJSON = try OTLPCodec.encode(metricsReq)
    let metricsGzip = OTLPCodec.gzip(metricsJSON)

    let gzipRes = try post(
      port: port, path: "/v1/metrics", body: metricsGzip, contentEncoding: "gzip")
    XCTAssertEqual(gzipRes.status, 200)

    // 3. Post official opentelemetry-proto logs & traces fixtures.
    let fixturesDir = TestPaths.testsDir.appendingPathComponent("TelemetryFixtures")
    let logsData = try Data(contentsOf: fixturesDir.appendingPathComponent("logs.json"))
    let tracesData = try Data(contentsOf: fixturesDir.appendingPathComponent("trace.json"))
    XCTAssertEqual(try post(port: port, path: "/v1/logs", body: logsData).status, 200)
    XCTAssertEqual(try post(port: port, path: "/v1/traces", body: tracesData).status, 200)

    // 4. Security refusals: protobuf 415, cross-origin 403, exporter loop-guard 403.
    XCTAssertEqual(
      try post(
        port: port, path: "/v1/metrics", body: Data("{}".utf8),
        contentType: "application/x-protobuf"
      ).status,
      415)
    XCTAssertEqual(
      try post(
        port: port, path: "/v1/metrics", body: Data("{}".utf8),
        headers: ["Origin": "https://evil.example"]
      ).status,
      403)
    XCTAssertEqual(
      try post(
        port: port, path: "/v1/metrics", body: Data("{}".utf8),
        headers: ["User-Agent": TelemetryExporter.exporterUserAgentPrefix + "1.0"]
      ).status,
      403)

    // 5. Record a local metric via `TelemetryCoordinator.record`.
    let diskMetric = MetricRecord(
      instrument: MetricInstrument(name: "disk.free", kind: .gauge, unit: "GB", summary: ""),
      value: 19,
      attributes: [:])
    coordinator.record(diskMetric, scope: MetricRecord.recordedScope)

    // 6. Verify pushed `"telemetry:values"` raw state arrives with zero-IPC synchronous reads.
    waitUntilTrue("observed telemetry values pushed") {
      let vals = self.coordinator.sink.values(for: [
        "flash.otel.count:flash.hints.latency[origin=key]",
        "flash.otel.total:flash.plugin.restarts[plugin=tmux][service.name=flash]",
        "flash.otel:disk.free",
      ])
      return vals["flash.otel.count:flash.hints.latency[origin=key]"] == "1"
        && vals["flash.otel.total:flash.plugin.restarts[plugin=tmux][service.name=flash]"] == "2"
        && vals["flash.otel:disk.free"] == "19"
    }

    // 7. Verify `GET /api/telemetry` snapshot returns metrics, logs, and spans.
    let snapExp = expectation(description: "snapshot HTTP")
    let snapBox = OSAllocatedUnfairLock<Data?>(initialState: nil)
    coordinator.serveSnapshotHTTP { status, _, body in
      XCTAssertEqual(status, "200 OK")
      snapBox.withLock { $0 = body }
      snapExp.fulfill()
    }
    wait(for: [snapExp], timeout: 6)
    let snapObj = try XCTUnwrap(
      JSONSerialization.jsonObject(with: try XCTUnwrap(snapBox.withLock { $0 })) as? [String: Any])
    XCTAssertFalse((snapObj["metrics"] as? [[String: Any]] ?? []).isEmpty)
    XCTAssertFalse((snapObj["logs"] as? [[String: Any]] ?? []).isEmpty)
    XCTAssertFalse((snapObj["spans"] as? [[String: Any]] ?? []).isEmpty)

    // 8. Verify `/api/state["telemetry"]` reflects listening port, counts, and refusals.
    let stateObj = coordinator.stateJSON(for: config.telemetry)
    let receiverObj = try XCTUnwrap(stateObj["receiver"] as? [String: Any])
    XCTAssertEqual(receiverObj["listening"] as? Bool, true)
    XCTAssertEqual(receiverObj["endpoint"] as? String, "http://127.0.0.1:\(port)")
    let refused = try XCTUnwrap(receiverObj["refused"] as? [String: Int])
    XCTAssertEqual(refused["415"], 1)
    XCTAssertEqual(refused["403"], 2)

    // 9. Live config update (adding a Bearer token) takes effect without dropping the port!
    let withToken = makeConfig(enabled: true, port: 0, token: "secret-loopback-token")
    manager.start(config: withToken)
    waitUntilTrue("bearer token enforced live") {
      (try? self.post(port: port, path: "/v1/metrics", body: Data("{}".utf8)).status) == 401
    }
    XCTAssertEqual(
      try post(
        port: port, path: "/v1/metrics", body: Data("{}".utf8),
        headers: ["Authorization": "Bearer secret-loopback-token"]
      ).status,
      200)
  }
}

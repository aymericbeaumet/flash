import Foundation
import XCTest

@testable import flash

/// Flash's own telemetry: what the recorder keeps, how it is batched, how
/// it encodes (round-tripped through the receiver's decoder), and when a
/// failed send is retried.
final class TelemetryExporterTests: XCTestCase {
  final class Clock {
    var uptime: TimeInterval = 500
    var wall = Date(timeIntervalSince1970: 1_800_000_000)
  }

  private func recorder(
    _ signals: Set<TelemetrySignal> = [.metrics, .logs, .traces], clock: Clock = Clock(),
    limits: TelemetryRecorder.Limits = .init()
  ) -> TelemetryRecorder {
    TelemetryRecorder(
      signals: signals, limits: limits, traceIDPrefix: 0xABCD,
      wallClock: { clock.wall }, uptime: { clock.uptime })
  }

  // MARK: Recording

  func testMetricsAggregateInPlace() throws {
    let recorder = recorder()
    recorder.record(.pluginRequestDuration, 3, attributes: ["plugin": "tmux", "method": "perform"])
    recorder.record(
      .pluginRequestDuration, 700, attributes: ["plugin": "tmux", "method": "perform"])
    recorder.record(.pluginRestarts, 1, attributes: ["plugin": "tmux"])
    recorder.record(.pluginRestarts, 1, attributes: ["plugin": "tmux"])
    recorder.record(.monitorValue, 40, attributes: ["monitor": "disk"])
    recorder.record(.monitorValue, 93, attributes: ["monitor": "disk"])
    recorder.record(.monitorValue, .nan, attributes: ["monitor": "disk"])
    let metrics = try XCTUnwrap(recorder.drain(maxItems: 10).metrics)
    let histogram = try XCTUnwrap(
      metrics.first { $0.instrument.name == FlashInstrument.pluginRequestDuration.rawValue })
    XCTAssertEqual(histogram.count, 2)
    XCTAssertEqual(histogram.sum, 703)
    XCTAssertEqual(histogram.min, 3)
    XCTAssertEqual(histogram.max, 700)
    // 3 ms in (2, 5], 700 ms in (500, 1000].
    XCTAssertEqual(histogram.buckets, [0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0])
    XCTAssertEqual(
      metrics.first { $0.instrument.name == FlashInstrument.pluginRestarts.rawValue }?.value, 2)
    XCTAssertEqual(
      metrics.first { $0.instrument.name == FlashInstrument.monitorValue.rawValue }?.value, 93)
    XCTAssertNil(recorder.drain(maxItems: 10).metrics, "nothing changed since")
  }

  func testNothingIsRecordedForASignalNotExported() {
    let recorder = recorder([.traces])
    recorder.record(.pluginRestarts, 1, attributes: [:])
    recorder.log(
      FlashLog.Record(
        level: .info, source: "core:x", message: "m", fields: [:], pid: 1, timeUnixMs: 1))
    let batch = recorder.drain(maxItems: 10)
    XCTAssertNil(batch.metrics)
    XCTAssertEqual(batch.logs, [])
  }

  func testPluginStderrIsNeverExported() {
    let recorder = recorder([.logs])
    recorder.log(
      FlashLog.Record(
        level: .warn, source: "plugin:x", message: "[plugin] stderr: token=secret", fields: [:],
        pid: 1, timeUnixMs: 1))
    recorder.log(
      FlashLog.Record(
        level: .warn, source: "plugin:x", message: "[plugin] stderr suppressed",
        fields: ["lines": "3"], pid: 1, timeUnixMs: 1))
    XCTAssertEqual(recorder.drain(maxItems: 10).logs, [])
  }

  func testFullQueuesDropAndCountWhatTheyDrop() throws {
    let recorder = recorder(limits: .init(maxSeries: 1, maxLogs: 2, maxSpans: 8))
    for index in 0..<5 {
      recorder.log(
        FlashLog.Record(
          level: .info, source: "core:x", message: "\(index)", fields: [:], pid: 1,
          timeUnixMs: 1))
    }
    recorder.record(.pluginErrors, 1, attributes: ["plugin": "a"])
    recorder.record(.pluginErrors, 1, attributes: ["plugin": "b"])
    let batch = recorder.drain(maxItems: 10)
    XCTAssertEqual(batch.logs.map(\.message), ["0", "1"])
    XCTAssertEqual(batch.dropped, [.logs: 3, .metrics: 1])
    // The drop counter is itself a series; with `maxSeries` full it is the
    // one stream that cannot be added, so it does not count itself.
    XCTAssertEqual(batch.metrics?.map(\.instrument.name), [FlashInstrument.pluginErrors.rawValue])
  }

  func testInteractionsBecomeSpansOnceSettled() throws {
    let clock = Clock()
    let recorder = recorder(clock: clock)
    let trace: UInt64 = 0x1234
    recorder.span(
      "plugin perform", trace: trace, startUptime: 499.9, endUptime: 500,
      attributes: ["plugin": "tmux"], failed: false, origin: nil)
    recorder.span(
      "hints visible", trace: trace, startUptime: 499.8, endUptime: 500.05,
      attributes: [:], failed: false, origin: .key)
    var batch = recorder.drain(maxItems: 10)
    XCTAssertEqual(batch.spans.map(\.name), ["plugin perform", "hints visible"])
    XCTAssertTrue(batch.spans.allSatisfy { $0.parentID == trace })
    XCTAssertTrue(batch.remaining, "the interaction is still settling")
    clock.uptime += TelemetryRecorder.settleSeconds
    batch = recorder.drain(maxItems: 10)
    let root = try XCTUnwrap(batch.spans.first)
    XCTAssertEqual(root.name, "flash.interaction")
    XCTAssertNil(root.parentID)
    XCTAssertEqual(root.spanID, trace)
    XCTAssertEqual(
      root.attributes, ["flash.trace": String(trace, radix: 36), "flash.origin": "key"])
    // It spans its children: from 499.8 to 500.05 uptime, in wall time.
    let wall = Double(TelemetryRecorder.nanoseconds(clock.wall))
    XCTAssertEqual(Double(root.startNs), wall - 200_000_000, accuracy: 10_000)
    XCTAssertEqual(Double(root.endNs), wall + 50_000_000, accuracy: 10_000)
    XCTAssertFalse(batch.remaining)
  }

  func testALogLineTiesItsInteractionToATrace() {
    let clock = Clock()
    let recorder = recorder(clock: clock)
    recorder.log(
      FlashLog.Record(
        level: .info, source: "core:x", message: "m", fields: [:], pid: 1,
        timeUnixMs: 1_800_000_000_000, trace: "abc"))
    clock.uptime += 2
    let batch = recorder.drain(maxItems: 10)
    XCTAssertEqual(batch.logs.first?.trace, UInt64("abc", radix: 36))
    XCTAssertEqual(batch.spans.map(\.name), ["flash.interaction"])
  }

  func testDrainSkipsASignalStillRetrying() {
    let recorder = recorder()
    recorder.log(
      FlashLog.Record(
        level: .info, source: "core:x", message: "kept", fields: [:], pid: 1, timeUnixMs: 1))
    var batch = recorder.drain(maxItems: 10, skip: [.logs])
    XCTAssertEqual(batch.logs, [])
    batch = recorder.drain(maxItems: 10)
    XCTAssertEqual(batch.logs.map(\.message), ["kept"])
  }

  func testTheFacadeRecordsNothingWithoutARecorder() {
    FlashTelemetry.install(nil)
    FlashTelemetry.record(.pluginErrors, 1, ["plugin": "x"])
    FlashTelemetry.span("x", trace: "abc", startUptime: 0, endUptime: 1)
    let recorder = recorder()
    FlashTelemetry.install(recorder)
    defer { FlashTelemetry.install(nil) }
    FlashTelemetry.record(.pluginErrors, 1, ["plugin": "x"])
    FlashTelemetry.span("plugin perform", trace: "abc", startUptime: 0, endUptime: 1)
    FlashTelemetry.span("untraced", trace: nil, startUptime: 0, endUptime: 1)
    let batch = recorder.drain(maxItems: 10)
    XCTAssertEqual(batch.metrics?.count, 1)
    XCTAssertEqual(batch.spans.map(\.name), ["plugin perform"])
  }

  // MARK: Encoding

  private let resource = ["service.name": "flash", "service.version": "1.2.0"]

  func testMetricsEncodeValidOTLPJSON() throws {
    let recorder = recorder()
    recorder.record(.hintsLatency, 42, attributes: ["origin": "key", "surface": "targets"])
    recorder.record(.pluginRestarts, 2, attributes: ["plugin": "tmux"])
    recorder.record(.monitorLevel, 1, attributes: ["monitor": "disk"])
    let states = try XCTUnwrap(recorder.drain(maxItems: 10).metrics)
    let request = TelemetryExportBuilder.metrics(
      states, resource: resource, version: "1.2.0", startNs: recorder.startNs)
    let body = try OTLPCodec.encode(request)
    let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let rm = try XCTUnwrap((root["resourceMetrics"] as? [[String: Any]])?.first)
    let sm = try XCTUnwrap((rm["scopeMetrics"] as? [[String: Any]])?.first)
    let metrics = try XCTUnwrap(sm["metrics"] as? [[String: Any]])
    XCTAssertEqual(
      metrics.compactMap { $0["name"] as? String },
      ["flash.hints.latency", "flash.monitor.level", "flash.plugin.restarts"])
  }

  func testLogsAndSpansEncodeWithHexIds() throws {
    let clock = Clock()
    let recorder = recorder(clock: clock)
    recorder.log(
      FlashLog.Record(
        level: .warn, source: "core:Plugin.x", message: "[plugin] slow request",
        fields: ["method": "perform"], pid: 1, timeUnixMs: 1_800_000_000_123, trace: "z"))
    recorder.span(
      "plugin perform", trace: 35, startUptime: 499, endUptime: 500, attributes: [:],
      failed: true, origin: nil)
    clock.uptime += 5
    let batch = recorder.drain(maxItems: 10)
    let logs = TelemetryExportBuilder.logs(
      batch.logs, resource: resource, version: "1.2.0", recorder: recorder)
    let traces = TelemetryExportBuilder.traces(
      batch.spans, resource: resource, version: "1.2.0", recorder: recorder)

    let logsText = String(decoding: try OTLPCodec.encode(logs), as: UTF8.self)
    XCTAssertTrue(logsText.contains(#""stringValue":"[plugin] slow request""#), logsText)
    XCTAssertTrue(logsText.contains(#""severityText":"WARN""#), logsText)
    XCTAssertTrue(logsText.contains(#""traceId":"000000000000abcd0000000000000023""#), logsText)

    let json = try OTLPCodec.encode(traces)
    let text = String(decoding: json, as: UTF8.self)
    // OTLP/JSON writes ids as lowercase hex and enums as integers.
    XCTAssertTrue(text.contains(#""traceId":"000000000000abcd0000000000000023""#), text)
    XCTAssertTrue(text.contains(#""parentSpanId":"0000000000000023""#), text)
    XCTAssertTrue(text.contains(#""kind":3"#), text)
    XCTAssertTrue(text.contains(#""code":2"#), text)
  }

  func testHexIdsRoundTrip() throws {
    let bytes = try XCTUnwrap(OTLPCodec.hexBytes("5B8EFFF798038103D269B633813FC60C"))
    XCTAssertEqual(OTLPCodec.hexString(Data(bytes)), "5b8efff798038103d269b633813fc60c")
    XCTAssertNil(OTLPCodec.hexBytes("abc"))
    XCTAssertNil(OTLPCodec.hexBytes("zz"))
    XCTAssertEqual(OTLPCodec.hexBytes(""), [])
  }

  func testSafeGzipProducesValidRFC1952Member() throws {
    let body = Data((0..<10_000).map { UInt8($0 % 251) })
    let compressed = OTLPCodec.gzip(body)
    XCTAssertEqual(Array(compressed.prefix(3)), [0x1F, 0x8B, 0x08])
    XCTAssertGreaterThan(compressed.count, 18)
    // Verify pure-safe deflate payload inflates back identically via Foundation.
    let deflatePayload = compressed.dropFirst(10).dropLast(8)
    let inflated = try (Data(deflatePayload) as NSData).decompressed(using: .zlib) as Data
    XCTAssertEqual(inflated, body)
    // Verify ISIZE trailer matches body.count mod 2^32 little-endian.
    let trailer = Array(compressed.suffix(4))
    let isize =
      UInt32(trailer[0]) | (UInt32(trailer[1]) << 8)
      | (UInt32(trailer[2]) << 16) | (UInt32(trailer[3]) << 24)
    XCTAssertEqual(isize, UInt32(body.count))
  }

  func testSignalsPostUnderTheBaseEndpoint() throws {
    let base = try XCTUnwrap(URL(string: "https://collector.example:4318/otlp/"))
    XCTAssertEqual(
      TelemetryExportBuilder.url(base, signal: .metrics).absoluteString,
      "https://collector.example:4318/otlp/v1/metrics")
    XCTAssertEqual(
      TelemetryExportBuilder.url(
        try XCTUnwrap(URL(string: "http://127.0.0.1:4318")), signal: .traces
      )
      .absoluteString,
      "http://127.0.0.1:4318/v1/traces")
  }

  func testPartialSuccessResponsesAreRead() throws {
    let body = Data(#"{"partialSuccess":{"rejectedLogRecords":"3","errorMessage":"no"}}"#.utf8)
    XCTAssertEqual(TelemetryExportBuilder.rejected(in: body, signal: .logs), 3)
    XCTAssertEqual(TelemetryExportBuilder.rejected(in: Data(), signal: .logs), 0)
  }

  // MARK: Retry

  func testOTLPsRetryableStatusesRetryAndOthersDrop() {
    let policy = TelemetryExportPolicy.self
    XCTAssertEqual(policy.outcome(status: 200, transportError: nil, retryAfter: nil), .success)
    XCTAssertEqual(policy.outcome(status: 204, transportError: nil, retryAfter: nil), .success)
    for status in [429, 502, 503, 504] {
      XCTAssertEqual(
        policy.outcome(status: status, transportError: nil, retryAfter: "7"),
        .retry(afterMs: 7000, reason: "HTTP \(status)"))
    }
    for status in [400, 401, 403, 404, 413, 500] {
      XCTAssertEqual(
        policy.outcome(status: status, transportError: nil, retryAfter: nil),
        .drop(reason: "HTTP \(status)"))
    }
    if case .retry = policy.outcome(
      status: nil, transportError: URLError(.cannotConnectToHost), retryAfter: nil)
    {
    } else {
      XCTFail("a refused connection retries")
    }
    XCTAssertEqual(
      policy.outcome(status: nil, transportError: URLError(.cancelled), retryAfter: nil),
      .drop(reason: "cancelled"))
    XCTAssertNil(policy.retryAfterMs("Wed, 21 Oct 2015 07:28:00 GMT"))
    XCTAssertNil(policy.retryAfterMs("-1"))
  }

  func testBackoffDoublesUpToFiveMinutesAndHonoursRetryAfter() {
    let backoff = TelemetryExportPolicy.backoffMs
    XCTAssertEqual((1...6).map { backoff($0, nil) }, [1000, 2000, 4000, 8000, 16000, 32000])
    XCTAssertEqual(backoff(30, nil), 300_000)
    XCTAssertEqual(backoff(1, 9000), 9000, "a longer Retry-After wins")
    XCTAssertEqual(backoff(4, 1000), 8000, "a shorter one does not")
    XCTAssertEqual(backoff(1, 10_000_000), 300_000)
    XCTAssertEqual(TelemetryExportPolicy.maxAttempts, 6)
  }
}

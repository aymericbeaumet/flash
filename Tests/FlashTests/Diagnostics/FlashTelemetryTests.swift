import FlashCore
import Foundation
import XCTest
import os

@testable import flash

/// In-memory `TelemetryMetricsSink` stub for pure unit tests of `FlashTelemetry`
/// fast-path gating and `FlashStatusBarController` observation wiring.
final class MockTelemetrySink: TelemetryMetricsSink, @unchecked Sendable {
  private struct State: Sendable {
    var observedKeys: Set<String> = []
    var observedMetrics: Set<String> = []
    var values: [String: String] = [:]
    var recorded: [(MetricRecord, String)] = []
    var presenceHandler: (@Sendable () -> Void)?
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  var hasObservedMetrics: Bool {
    state.withLock { !$0.observedMetrics.isEmpty }
  }

  func isObserved(_ metric: String) -> Bool {
    state.withLock { $0.observedMetrics.contains(metric) }
  }

  func setObservedPresenceHandler(_ handler: (@Sendable () -> Void)?) {
    state.withLock { $0.presenceHandler = handler }
  }

  func observe(keys: Set<String>) {
    let metrics = Set(keys.compactMap { TelemetryQuery(key: $0)?.metric })
    let handler = state.withLock { s -> (@Sendable () -> Void)? in
      let was = !s.observedMetrics.isEmpty
      s.observedKeys = keys
      s.observedMetrics = metrics
      return was != !metrics.isEmpty ? s.presenceHandler : nil
    }
    handler?()
  }

  func setValue(_ value: String, for key: String) {
    state.withLock { $0.values[key] = value }
  }

  func values(for keys: Set<String>) -> [String: String] {
    state.withLock { s in
      var out: [String: String] = [:]
      for key in keys {
        if let v = s.values[key] { out[key] = v }
      }
      return out
    }
  }

  func record(_ record: MetricRecord, scope: String) {
    state.withLock { s in
      s.recorded.append((record, scope))
      let count = s.recorded.filter { $0.0.name == record.name }.count
      s.values["flash.otel.count:\(record.name)"] = String(count)
    }
  }

  func recordIfObserved(_ record: MetricRecord, scope: String) {
    let should = state.withLock { $0.observedMetrics.contains(record.name) }
    guard should else { return }
    self.record(record, scope: scope)
  }

  func recordedEntries() -> [(MetricRecord, String)] {
    state.withLock { $0.recorded }
  }
}

final class FlashTelemetryTests: XCTestCase {
  override func tearDown() {
    FlashTelemetry.install(nil)
    FlashTelemetry.installStore(nil)
    super.tearDown()
  }

  /// With neither an exporter nor an observed metric in the store,
  /// `FlashTelemetry.record` returns on the atomic fast path without
  /// evaluating its attributes autoclosure.
  func testRecordSkipsAttributesClosureWhenDisabled() {
    FlashTelemetry.install(nil)
    FlashTelemetry.installStore(nil)
    XCTAssertFalse(FlashTelemetry.hasConsumer)

    var evaluated = false
    func attrs() -> [String: String] {
      evaluated = true
      return ["plugin": "demo"]
    }
    FlashTelemetry.record(.pluginErrors, 1, attrs())
    XCTAssertFalse(evaluated, "disabled telemetry must not evaluate attributes")

    // An installed store observing no metrics still keeps hasConsumer false.
    let store = MockTelemetrySink()
    FlashTelemetry.installStore(store)
    XCTAssertFalse(FlashTelemetry.hasConsumer)
    FlashTelemetry.record(.pluginErrors, 1, attrs())
    XCTAssertFalse(evaluated)
  }

  /// `hasConsumer` stays in sync across exporter install/uninstall, store
  /// install/uninstall, pre-observed stores, and unrelated local stores.
  func testHasConsumerTracksExporterAndObservedStore() {
    let store = MockTelemetrySink()
    FlashTelemetry.installStore(store)
    XCTAssertFalse(FlashTelemetry.hasConsumer)

    store.observe(keys: ["flash.otel.count:flash.hints.latency"])
    XCTAssertTrue(FlashTelemetry.hasConsumer)

    store.observe(keys: [])
    XCTAssertFalse(FlashTelemetry.hasConsumer)

    // Pre-observed store installed later enables hasConsumer immediately.
    let preObserved = MockTelemetrySink()
    preObserved.observe(keys: ["flash.otel.count:flash.flow.latency"])
    FlashTelemetry.installStore(preObserved)
    XCTAssertTrue(FlashTelemetry.hasConsumer)

    // Detached store changing observations must not affect FlashTelemetry.
    store.observe(keys: ["flash.otel.count:flash.hints.latency"])
    preObserved.observe(keys: [])
    XCTAssertFalse(FlashTelemetry.hasConsumer)

    // Exporter independently enables hasConsumer.
    let recorder = TelemetryRecorder(signals: [.metrics])
    FlashTelemetry.install(recorder)
    XCTAssertTrue(FlashTelemetry.hasConsumer)
    FlashTelemetry.install(nil)
    XCTAssertFalse(FlashTelemetry.hasConsumer)

    // Uninstalled store observing metrics does not re-enable hasConsumer.
    let unrelated = MockTelemetrySink()
    unrelated.observe(keys: ["flash.otel.count:flash.hints.latency"])
    XCTAssertFalse(FlashTelemetry.hasConsumer)
  }

  /// Observed Flash metrics reach the installed sink even when no OTLP exporter
  /// is configured — including `LatencyProbe.finish` and
  /// `HintLatencyProbe.recordTelemetry` — while unobserved instruments skip
  /// evaluating their attributes.
  func testObservedStoreReceivesProbesWithoutExporter() throws {
    let store = MockTelemetrySink()
    FlashTelemetry.install(nil)
    FlashTelemetry.installStore(store)
    store.observe(keys: [
      "flash.otel.count:flash.flow.latency",
      "flash.otel.count:flash.hints.latency",
    ])
    XCTAssertNil(FlashTelemetry.current)
    XCTAssertTrue(FlashTelemetry.hasConsumer)

    var unobservedEvaluated = false
    func unusedAttrs() -> [String: String] {
      unobservedEvaluated = true
      return ["plugin": "demo"]
    }
    FlashTelemetry.record(.pluginErrors, 1, unusedAttrs())
    XCTAssertFalse(
      unobservedEvaluated, "unobserved instrument should not evaluate attributes without exporter")

    LatencyProbe.arm(.configReload, at: 10).finish(endedAt: 10.025, attributes: ["reason": "test"])
    XCTAssertEqual(
      store.values(for: ["flash.otel.count:flash.flow.latency"])[
        "flash.otel.count:flash.flow.latency"],
      "1")

    var hintProbe: HintLatencyProbe?
    Trace.begin(.key, triggeredAt: 20) {
      hintProbe = HintLatencyProbe.arm(Trace.currentTrigger)
    }
    try XCTUnwrap(hintProbe).recordTelemetry(
      endedAt: 20.015, surface: "targets", outcome: "hit", appClass: "native", targets: 12)
    XCTAssertEqual(
      store.values(for: ["flash.otel.count:flash.hints.latency"])[
        "flash.otel.count:flash.hints.latency"],
      "1")
  }
}

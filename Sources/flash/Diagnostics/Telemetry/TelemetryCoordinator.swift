import AppKit
import FlashCore
import Foundation
import os

/// Narrow host-side contract between the status bar, `FlashTelemetry`, and the
/// telemetry store (backed at runtime by the Seatbelt-sandboxed `telemetry`
/// plugin via `TelemetryPluginBridge`).
protocol TelemetryMetricsSink: AnyObject, Sendable {
  var hasObservedMetrics: Bool { get }
  func isObserved(_ metric: String) -> Bool
  func setObservedPresenceHandler(_ handler: (@Sendable () -> Void)?)
  func observe(keys: Set<String>)
  func values(for keys: Set<String>) -> [String: String]
  func record(_ record: MetricRecord, scope: String)
  func recordIfObserved(_ record: MetricRecord, scope: String)
}

/// Coalesces telemetry status changes, which arrive on the plugin's and
/// exporter's queues, into at most one inspector push per main turn.
final class TelemetryStatePush: @unchecked Sendable {
  private let pending = OSAllocatedUnfairLock(initialState: false)

  /// Run `push` on main unless a push is already on its way.
  func schedule(_ push: @escaping @Sendable () -> Void) {
    let first = pending.withLock { flag -> Bool in
      if flag { return false }
      flag = true
      return true
    }
    guard first else { return }
    DispatchQueue.main.async { [pending] in
      pending.withLock { $0 = false }
      push()
    }
  }
}

/// Host bridge to the Seatbelt-sandboxed `telemetry` plugin (`telemetry.v1`).
///
/// Holds the plugin's latest pushed `"telemetry:state"` and `"telemetry:values"`
/// raw-state caches behind an unfair lock so `StatusBarController` paints and
/// `/api/state` snapshots stay strictly synchronous and zero-IPC, while
/// `GET /api/telemetry`, `observe`, `record`, and live config updates run
/// asynchronously over `telemetry.v1`.
final class TelemetryPluginBridge: TelemetryMetricsSink, @unchecked Sendable {
  typealias ServiceInvoker =
    @Sendable (
      _ method: String,
      _ payload: Data,
      _ timeoutMs: Int,
      _ completion: @escaping (ProtocolV1.ReplyOutcome) -> Void
    ) -> Void

  struct Limits: Equatable, Sendable {
    var maxSeries = 1000
    var maxPoints = 60
    var maxLogs = 1000
    var maxSpans = 1000
  }

  struct ReceiverState: Equatable, Sendable {
    var listeningPort: Int?
    var error: String?
    var refused: [String: Int] = [:]
    var lastRefusal: String?
    var requests: [String: Int] = ["metrics": 0, "logs": 0, "traces": 0]
    var accepted: [String: Int] = ["metrics": 0, "logs": 0, "traces": 0]
    var rejected: [String: Int] = ["metrics": 0, "logs": 0, "traces": 0]
    var evictedSeries = 0
    var lastReceivedMs: Int64?
    var series = 0
    var logs = 0
    var spans = 0
    var revision: UInt64 = 0
  }

  private struct State: Sendable {
    var observedKeys: Set<String> = []
    var observedMetrics: Set<String> = []
    var cachedValues: [String: String] = [:]
    var receiverState = ReceiverState()
    var receiverEnabled = false
    var limits = Limits()
    var hasRecordedOrObserved = false
    var invoker: ServiceInvoker?
    var observedPresenceHandler: (@Sendable () -> Void)?
    var observedChangedHandler: (@Sendable () -> Void)?
    var stateChangedHandler: (@Sendable () -> Void)?
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  func attach(
    invoker: ServiceInvoker?,
    stateChanged: (@Sendable () -> Void)?,
    observedChanged: (@Sendable () -> Void)?
  ) {
    let pendingKeys = state.withLock { s -> Set<String> in
      s.invoker = invoker
      s.stateChangedHandler = stateChanged
      s.observedChangedHandler = observedChanged
      return s.observedKeys
    }
    if !pendingKeys.isEmpty {
      pushObservedKeys(pendingKeys)
    }
  }

  func setConfiguredReceiver(enabled: Bool, limits: Limits) {
    state.withLock { s in
      let turnedOff = s.receiverEnabled && !enabled
      s.receiverEnabled = enabled
      s.limits = limits
      if turnedOff {
        s.receiverState = ReceiverState()
        s.cachedValues.removeAll()
        s.hasRecordedOrObserved = !s.observedKeys.isEmpty
      }
    }
  }

  var hasObservedMetrics: Bool {
    state.withLock { !$0.observedMetrics.isEmpty }
  }

  func isObserved(_ metric: String) -> Bool {
    state.withLock { $0.observedMetrics.contains(metric) }
  }

  func setObservedPresenceHandler(_ handler: (@Sendable () -> Void)?) {
    state.withLock { $0.observedPresenceHandler = handler }
  }

  func observe(keys: Set<String>) {
    let parsedMetrics = Set(keys.compactMap { TelemetryQuery(key: $0)?.metric })
    let outcome = state.withLock {
      s -> (changed: Bool, presenceChanged: Bool, presenceHandler: (@Sendable () -> Void)?) in
      let changed = s.observedKeys != keys
      let wasObserved = !s.observedMetrics.isEmpty
      s.observedKeys = keys
      s.observedMetrics = parsedMetrics
      if !keys.isEmpty {
        s.hasRecordedOrObserved = true
      } else {
        s.cachedValues.removeAll()
      }
      let presenceChanged = wasObserved != !parsedMetrics.isEmpty
      return (changed, presenceChanged, s.observedPresenceHandler)
    }
    if outcome.presenceChanged {
      outcome.presenceHandler?()
    }
    if outcome.changed {
      pushObservedKeys(keys)
    }
  }

  func values(for keys: Set<String>) -> [String: String] {
    guard !keys.isEmpty else { return [:] }
    return state.withLock { s in
      var out: [String: String] = [:]
      out.reserveCapacity(keys.count)
      for key in keys {
        if let value = s.cachedValues[key] {
          out[key] = value
        }
      }
      return out
    }
  }

  func record(_ record: MetricRecord, scope: String) {
    sendRecord(record, scope: scope, onlyIfObserved: false)
  }

  func recordIfObserved(_ record: MetricRecord, scope: String) {
    let shouldSend = state.withLock { $0.observedMetrics.contains(record.name) }
    guard shouldSend else { return }
    sendRecord(record, scope: scope, onlyIfObserved: true)
  }

  func handleRawState(key: String, value: ProtocolV1Value) {
    switch key {
    case "telemetry:values":
      guard case .object(let map) = value else { return }
      var decoded: [String: String] = [:]
      decoded.reserveCapacity(map.count)
      for (k, v) in map {
        if case .string(let s) = v {
          decoded[k] = s
        }
      }
      let snapshotValues = decoded
      let handler = state.withLock { s -> (@Sendable () -> Void)? in
        guard s.cachedValues != snapshotValues else { return nil }
        s.cachedValues = snapshotValues
        return s.observedChangedHandler
      }
      handler?()

    case "telemetry:state":
      guard case .object(let map) = value else { return }
      let next = Self.decodeReceiverState(map)
      let handler = state.withLock { s -> (@Sendable () -> Void)? in
        guard s.receiverState != next else { return nil }
        s.receiverState = next
        return s.stateChangedHandler
      }
      handler?()

    default:
      break
    }
  }

  func receiverStateSnapshot() -> ReceiverState {
    state.withLock { $0.receiverState }
  }

  func serveSnapshotHTTP(
    completion: @escaping (_ status: String, _ contentType: String, _ body: Data) -> Void
  ) {
    let snapshot = state.withLock {
      s -> (invoker: ServiceInvoker?, active: Bool, limits: Limits, revision: UInt64) in
      let active =
        s.receiverEnabled || s.hasRecordedOrObserved || s.receiverState.series > 0
        || s.receiverState.logs > 0 || s.receiverState.spans > 0
      return (s.invoker, active, s.limits, s.receiverState.revision)
    }
    let fallback = Self.emptySnapshotData(revision: snapshot.revision, limits: snapshot.limits)
    guard snapshot.active, let invoker = snapshot.invoker else {
      completion("200 OK", "application/json; charset=utf-8", fallback)
      return
    }
    invoker("snapshot", Data("{}".utf8), 5_000) { outcome in
      if case .ok(let raw) = outcome,
        let reply = try? ProtocolV1.ServiceCallReply.decodeBinary(raw),
        !reply.payload.isEmpty
      {
        completion("200 OK", "application/json; charset=utf-8", reply.payload)
        return
      }
      completion("200 OK", "application/json; charset=utf-8", fallback)
    }
  }

  private func pushObservedKeys(_ keys: Set<String>) {
    let invoker = state.withLock { $0.invoker }
    guard let invoker else { return }
    guard let payload = try? JSONSerialization.data(withJSONObject: ["keys": keys.sorted()]) else {
      return
    }
    invoker("observe", payload, 5_000) { [weak self] outcome in
      guard let self, case .ok(let raw) = outcome,
        let reply = try? ProtocolV1.ServiceCallReply.decodeBinary(raw),
        let object = try? JSONSerialization.jsonObject(with: reply.payload) as? [String: Any],
        let values = object["values"] as? [String: String]
      else { return }
      let handler = self.state.withLock { s -> (@Sendable () -> Void)? in
        guard s.cachedValues != values else { return nil }
        s.cachedValues = values
        return s.observedChangedHandler
      }
      handler?()
    }
  }

  private func sendRecord(_ record: MetricRecord, scope: String, onlyIfObserved: Bool) {
    let invoker = state.withLock { s -> ServiceInvoker? in
      s.hasRecordedOrObserved = true
      return s.invoker
    }
    guard let invoker else { return }
    let body: [String: Any] = [
      "name": record.name,
      "kind": record.kind.rawValue,
      "value": record.value,
      "unit": record.instrument.unit,
      "summary": record.instrument.summary,
      "bounds": record.instrument.bounds,
      "attributes": record.attributes,
      "scope": scope,
      "only_if_observed": onlyIfObserved,
    ]
    guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return }
    invoker("record", payload, 5_000) { _ in }
  }

  private static func emptySnapshotData(revision: UInt64, limits: Limits) -> Data {
    let object: [String: Any] = [
      "revision": revision,
      "metrics": [] as [Any],
      "logs": [] as [Any],
      "spans": [] as [Any],
      "limits": [
        "max_series": limits.maxSeries,
        "max_points": limits.maxPoints,
        "max_logs": limits.maxLogs,
        "max_spans": limits.maxSpans,
      ],
    ]
    return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
      ?? Data("{}".utf8)
  }

  private static func intValue(_ raw: ProtocolV1Value?) -> Int? {
    switch raw {
    case .int(let v): return Int(clamping: v)
    case .uint(let v): return Int(clamping: v)
    default: return nil
    }
  }

  private static func int64Value(_ raw: ProtocolV1Value?) -> Int64? {
    switch raw {
    case .int(let v): return v
    case .uint(let v): return Int64(clamping: v)
    default: return nil
    }
  }

  private static func intMap(_ raw: ProtocolV1Value?) -> [String: Int] {
    guard case .object(let map) = raw else { return [:] }
    var out: [String: Int] = [:]
    for (k, v) in map {
      if let n = intValue(v) { out[k] = n }
    }
    return out
  }

  private static func decodeReceiverState(_ map: [String: ProtocolV1Value]) -> ReceiverState {
    var result = ReceiverState()
    result.listeningPort = intValue(map["listening_port"])
    if case .string(let err) = map["error"], !err.isEmpty { result.error = err }
    result.refused = intMap(map["refused"])
    if case .string(let refusal) = map["last_refusal"], !refusal.isEmpty {
      result.lastRefusal = refusal
    }
    let req = intMap(map["requests"])
    let acc = intMap(map["accepted"])
    let rej = intMap(map["rejected"])
    for signal in TelemetrySignal.allCases {
      result.requests[signal.rawValue] = req[signal.rawValue] ?? 0
      result.accepted[signal.rawValue] = acc[signal.rawValue] ?? 0
      result.rejected[signal.rawValue] = rej[signal.rawValue] ?? 0
    }
    result.evictedSeries = intValue(map["evicted_series"]) ?? 0
    result.lastReceivedMs = int64Value(map["last_received_ms"])
    result.series = intValue(map["series"]) ?? 0
    result.logs = intValue(map["logs"]) ?? 0
    result.spans = intValue(map["spans"]) ?? 0
    if let rev = int64Value(map["revision"]), rev >= 0 {
      result.revision = UInt64(rev)
    }
    return result
  }
}

/// `[telemetry.receiver]` and `[telemetry.exporter]`: coordinates the
/// Seatbelt-sandboxed `telemetry` plugin (loopback OTLP/HTTP JSON receiver and
/// in-memory telemetry store feeding `#{flash.otel…}`, monitors, and
/// `GET /api/telemetry`) and the core OTLP exporter sending Flash's own
/// telemetry. Main queue only, like the configuration that drives it.
final class TelemetryCoordinator: @unchecked Sendable {
  /// Host bridge conforming to `TelemetryMetricsSink`.
  let sink = TelemetryPluginBridge()
  private var exporter: TelemetryExporter?
  private var logSink: UUID?
  private let statePush = TelemetryStatePush()
  private var stateChanged: () -> Void = {}

  /// Once, beside the status controller and plugin manager: wire `telemetry.v1`
  /// service calls, raw-state caches, and `FlashTelemetry` mirroring.
  func wire(
    pluginManager: PluginManager? = nil,
    stateChanged: @escaping () -> Void,
    observedChanged: @escaping @Sendable () -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(.main))
    self.stateChanged = stateChanged
    let notifyState: @Sendable () -> Void = { [weak self, statePush] in
      statePush.schedule { [weak self] in self?.stateChanged() }
    }
    sink.attach(
      invoker: { [weak pluginManager] method, payload, timeoutMs, completion in
        guard let pluginManager else {
          completion(.error("plugin manager unavailable"))
          return
        }
        pluginManager.invokeServiceFromHost(
          service: "telemetry.v1",
          method: method,
          payload: payload,
          timeoutMs: UInt32(max(0, timeoutMs)),
          completion: completion)
      },
      stateChanged: notifyState,
      observedChanged: observedChanged)
    FlashTelemetry.installStore(sink)
  }

  func handleRawState(key: String, value: ProtocolV1Value) {
    sink.handleRawState(key: key, value: value)
  }

  func record(_ record: MetricRecord, scope: String) {
    sink.record(record, scope: scope)
  }

  func serveSnapshotHTTP(
    completion: @escaping (_ status: String, _ contentType: String, _ body: Data) -> Void
  ) {
    sink.serveSnapshotHTTP(completion: completion)
  }

  func configure(_ telemetry: Config.Telemetry) {
    dispatchPrecondition(condition: .onQueue(.main))
    let configured = telemetry.receiver
    sink.setConfiguredReceiver(
      enabled: configured.enabled,
      limits: TelemetryPluginBridge.Limits(
        maxSeries: configured.maxSeries,
        maxPoints: configured.maxPoints,
        maxLogs: configured.maxLogs,
        maxSpans: configured.maxSpans))
    let settings = telemetry.exportEndpoint.map { endpoint in
      TelemetryExporter.Settings(
        endpoint: endpoint, encoding: telemetry.exporter.encoding,
        gzip: telemetry.exporter.gzip, headers: telemetry.exporter.headers,
        serviceName: telemetry.exporter.serviceName,
        signals: telemetry.exporter.signals,
        intervalSeconds: TimeInterval(telemetry.exporter.intervalSeconds),
        version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
          ?? "development")
    }
    if settings != exporter?.settings {
      stopExporter()
      if let settings, !settings.signals.isEmpty {
        startExporter(settings)
      }
    }
    stateChanged()
  }

  private var statusChanged: () -> Void {
    { [weak self, statePush] in statePush.schedule { [weak self] in self?.stateChanged() } }
  }

  private func startExporter(_ settings: TelemetryExporter.Settings) {
    let recorder = TelemetryRecorder(signals: settings.signals)
    let exporter = TelemetryExporter(settings: settings, recorder: recorder)
    exporter.onStatusChange = statusChanged
    FlashTelemetry.install(recorder)
    if settings.signals.contains(.logs) {
      logSink = FlashLog.addSink(minLevel: nil) { [weak recorder] record in
        recorder?.log(record)
      }
    }
    exporter.start()
    self.exporter = exporter
    FlashLog.info(
      "[telemetry] exporting signals=\(settings.signals.sorted().map(\.rawValue).joined(separator: ","))"
        + " protocol=\(settings.encoding.rawValue)")
  }

  private func stopExporter() {
    if let logSink { FlashLog.removeSink(logSink) }
    logSink = nil
    FlashTelemetry.install(nil)
    exporter?.stop()
    exporter = nil
  }

  func stop() {
    dispatchPrecondition(condition: .onQueue(.main))
    stopExporter()
    FlashTelemetry.uninstallStore(sink)
  }

  /// The receiver's and exporter's state for `/api/state`, beside what
  /// `configured` asks for. Header values are never included, only their
  /// names.
  func stateJSON(for configured: Config.Telemetry) -> [String: Any] {
    let receiverState = sink.receiverStateSnapshot()
    func bySignal(_ values: [TelemetrySignal: Int]) -> [String: Int] {
      Dictionary(
        uniqueKeysWithValues: TelemetrySignal.allCases.map { ($0.rawValue, values[$0] ?? 0) })
    }
    var receiver: [String: Any] = [
      "enabled": configured.receiver.enabled,
      "port": configured.receiver.port,
      "listening": receiverState.listeningPort != nil,
      "error": receiverState.error as Any? ?? NSNull(),
      "refused": receiverState.refused,
      "last_refusal": receiverState.lastRefusal as Any? ?? NSNull(),
      "requests": receiverState.requests,
      "accepted": receiverState.accepted,
      "rejected": receiverState.rejected,
      "evicted_series": receiverState.evictedSeries,
      "last_received_ms": receiverState.lastReceivedMs as Any? ?? NSNull(),
      "series": receiverState.series,
      "logs": receiverState.logs,
      "spans": receiverState.spans,
      "revision": receiverState.revision,
      "limits": [
        "max_series": configured.receiver.maxSeries, "max_points": configured.receiver.maxPoints,
        "max_logs": configured.receiver.maxLogs, "max_spans": configured.receiver.maxSpans,
      ],
      // Whether one is set, never its value.
      "requires_token": !configured.receiver.token.isEmpty,
    ]
    if let port = receiverState.listeningPort {
      receiver["endpoint"] = "http://127.0.0.1:\(port)"
    }
    let exporterStatus = self.exporter?.currentStatus
    let loop =
      URLParsing.url(configured.exporter.endpoint).map {
        Config.Telemetry.targetsReceiver($0, receiver: configured.receiver)
      } ?? false
    let exporter: [String: Any] = [
      "enabled": self.exporter != nil,
      "endpoint": configured.exporter.endpoint,
      "blocked": loop ? "targets Flash's own receiver" : NSNull(),
      "protocol": configured.exporter.encoding.rawValue,
      "compression": configured.exporter.gzip ? "gzip" : "none",
      "signals": configured.exporter.signals.sorted().map(\.rawValue),
      "interval_s": configured.exporter.intervalSeconds,
      "headers": configured.exporter.headers.keys.sorted(),
      "service_name": configured.exporter.serviceName,
      "sent": bySignal(exporterStatus?.sent ?? [:]),
      "dropped": bySignal(exporterStatus?.dropped ?? [:]),
      "failures": exporterStatus?.failures ?? 0,
      "retrying": (exporterStatus?.retrying ?? []).sorted().map(\.rawValue),
      "last_error": exporterStatus?.lastError as Any? ?? NSNull(),
      "last_success_ms": exporterStatus?.lastSuccessMs as Any? ?? NSNull(),
    ]
    return ["receiver": receiver, "exporter": exporter]
  }
}

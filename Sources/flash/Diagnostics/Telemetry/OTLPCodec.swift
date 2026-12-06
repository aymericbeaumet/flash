import Foundation

/// The three OTLP signals.
enum TelemetrySignal: String, CaseIterable, Hashable, Comparable {
  case metrics
  case logs
  case traces

  /// The OTLP/HTTP path a signal is posted to.
  var path: String { "/v1/\(rawValue)" }

  static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// OTLP/HTTP JSON encoding.
enum OTLPEncoding: String, CaseIterable, Equatable {
  case json = "http/json"

  var contentType: String { "application/json" }
}

// MARK: - Outbound OTLP/JSON Model (used by TelemetryExporter)

enum OTLPAnyValue: Equatable {
  case stringValue(String)
  case boolValue(Bool)
  case intValue(Int64)
  case doubleValue(Double)
  case bytesValue(Data)
  case arrayValue([OTLPAnyValue])
  case kvlistValue([OTLPKeyValue])
  case empty
}

struct OTLPKeyValue: Equatable {
  var key: String
  var value: OTLPAnyValue
}

struct OTLPResource: Equatable {
  var attributes: [OTLPKeyValue] = []
}

struct OTLPInstrumentationScope: Equatable {
  var name = ""
  var version = ""
  var attributes: [OTLPKeyValue] = []
}

enum OTLPAggregationTemporality: Int, Equatable {
  case unspecified = 0
  case delta = 1
  case cumulative = 2
}

struct OTLPNumberDataPoint: Equatable {
  enum Value: Equatable {
    case asDouble(Double)
    case asInt(Int64)
  }

  var attributes: [OTLPKeyValue] = []
  var startTimeUnixNano: UInt64 = 0
  var timeUnixNano: UInt64 = 0
  var value: Value?
  var flags: UInt32 = 0
}

struct OTLPGauge: Equatable {
  var dataPoints: [OTLPNumberDataPoint] = []
}

struct OTLPSum: Equatable {
  var dataPoints: [OTLPNumberDataPoint] = []
  var aggregationTemporality: OTLPAggregationTemporality = .unspecified
  var isMonotonic = false
}

struct OTLPHistogramDataPoint: Equatable {
  var attributes: [OTLPKeyValue] = []
  var startTimeUnixNano: UInt64 = 0
  var timeUnixNano: UInt64 = 0
  var count: UInt64 = 0
  var sum: Double?
  var bucketCounts: [UInt64] = []
  var explicitBounds: [Double] = []
  var min: Double?
  var max: Double?
  var flags: UInt32 = 0
}

struct OTLPHistogram: Equatable {
  var dataPoints: [OTLPHistogramDataPoint] = []
  var aggregationTemporality: OTLPAggregationTemporality = .unspecified
}

struct OTLPMetric: Equatable {
  enum DataKind: Equatable {
    case gauge(OTLPGauge)
    case sum(OTLPSum)
    case histogram(OTLPHistogram)
  }

  var name = ""
  var description = ""
  var unit = ""
  var data: DataKind?
}

struct OTLPScopeMetrics: Equatable {
  var scope = OTLPInstrumentationScope()
  var metrics: [OTLPMetric] = []
}

struct OTLPResourceMetrics: Equatable {
  var resource = OTLPResource()
  var scopeMetrics: [OTLPScopeMetrics] = []
}

struct OTLPMetricsRequest: Equatable {
  var resourceMetrics: [OTLPResourceMetrics] = []
}

struct OTLPLogRecord: Equatable {
  var timeUnixNano: UInt64 = 0
  var observedTimeUnixNano: UInt64 = 0
  var severityNumber = 0
  var severityText = ""
  var body: OTLPAnyValue?
  var attributes: [OTLPKeyValue] = []
  var traceID = Data()
  var spanID = Data()
  var eventName = ""
}

struct OTLPScopeLogs: Equatable {
  var scope = OTLPInstrumentationScope()
  var logRecords: [OTLPLogRecord] = []
}

struct OTLPResourceLogs: Equatable {
  var resource = OTLPResource()
  var scopeLogs: [OTLPScopeLogs] = []
}

struct OTLPLogsRequest: Equatable {
  var resourceLogs: [OTLPResourceLogs] = []
}

enum OTLPSpanKind: Int, Equatable {
  case unspecified = 0
  case `internal` = 1
  case server = 2
  case client = 3
  case producer = 4
  case consumer = 5
}

enum OTLPStatusCode: Int, Equatable {
  case unset = 0
  case ok = 1
  case error = 2
}

struct OTLPStatus: Equatable {
  var message = ""
  var code: OTLPStatusCode = .unset
}

struct OTLPSpan: Equatable {
  var traceID = Data()
  var spanID = Data()
  var parentSpanID = Data()
  var name = ""
  var kind: OTLPSpanKind = .unspecified
  var startTimeUnixNano: UInt64 = 0
  var endTimeUnixNano: UInt64 = 0
  var attributes: [OTLPKeyValue] = []
  var eventCount = 0
  var status = OTLPStatus()
}

struct OTLPScopeSpans: Equatable {
  var scope = OTLPInstrumentationScope()
  var spans: [OTLPSpan] = []
}

struct OTLPResourceSpans: Equatable {
  var resource = OTLPResource()
  var scopeSpans: [OTLPScopeSpans] = []
}

struct OTLPTraceRequest: Equatable {
  var resourceSpans: [OTLPResourceSpans] = []
}

/// An outbound export request of any OTLP signal.
enum OTLPExport: Equatable {
  case metrics(OTLPMetricsRequest)
  case logs(OTLPLogsRequest)
  case traces(OTLPTraceRequest)

  var signal: TelemetrySignal {
    switch self {
    case .metrics: return .metrics
    case .logs: return .logs
    case .traces: return .traces
    }
  }
}

/// Outbound OTLP/HTTP JSON encoder and pure safe RFC 1952 gzip framer
/// (zero C `zlib`, zero `Unsafe*`). Inbound OTLP/JSON decoding and gunzip
/// live inside the Seatbelt-sandboxed `telemetry` plugin.
enum OTLPCodec {
  static func encode(_ export: OTLPExport) throws -> Data {
    let object: [String: Any]
    switch export {
    case .metrics(let request):
      object = encodeMetricsRequest(request)
    case .logs(let request):
      object = encodeLogsRequest(request)
    case .traces(let request):
      object = encodeTraceRequest(request)
    }
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  }

  static func encode(_ request: OTLPMetricsRequest) throws -> Data {
    try encode(.metrics(request))
  }

  static func encode(_ request: OTLPLogsRequest) throws -> Data {
    try encode(.logs(request))
  }

  static func encode(_ request: OTLPTraceRequest) throws -> Data {
    try encode(.traces(request))
  }

  static func hexBytes(_ hex: String) -> [UInt8]? {
    let scalars = Array(hex.utf8)
    guard scalars.count % 2 == 0 else { return nil }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(scalars.count / 2)
    func nibble(_ c: UInt8) -> UInt8? {
      switch c {
      case 48...57: return c - 48
      case 97...102: return c - 87
      case 65...70: return c - 55
      default: return nil
      }
    }
    var index = 0
    while index < scalars.count {
      guard let high = nibble(scalars[index]), let low = nibble(scalars[index + 1]) else {
        return nil
      }
      bytes.append(high << 4 | low)
      index += 2
    }
    return bytes
  }

  static func hexString(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }

  // MARK: Pure safe RFC 1952 gzip

  /// IEEE 802.3 CRC-32 lookup table (polynomial 0xEDB88320).
  private static let crc32Table: [UInt32] = (0..<256).map { i -> UInt32 in
    var crc = UInt32(i)
    for _ in 0..<8 {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
    }
    return crc
  }

  private static func crc32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
      crc = crc32Table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    return crc ^ 0xFFFF_FFFF
  }

  private static func appendLE32(_ value: UInt32, to data: inout Data) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
  }

  /// Frame `data` as an RFC 1952 gzip member using Foundation's raw-DEFLATE
  /// `.zlib` compressor (zero `import zlib`, zero `Unsafe*`).
  static func gzip(_ data: Data) -> Data {
    var out = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF])
    if data.isEmpty {
      // Valid empty RFC 1951 final fixed-Huffman block.
      out.append(contentsOf: [0x03, 0x00])
    } else if let deflated = try? (data as NSData).compressed(using: .zlib) as Data {
      out.append(deflated)
    } else {
      // Unreachable on macOS; fall back to stored RFC 1951 blocks.
      var offset = 0
      while offset < data.count {
        let len = min(65_535, data.count - offset)
        let isFinal: UInt8 = offset + len == data.count ? 1 : 0
        out.append(isFinal)
        let l = UInt16(len)
        let nl = ~l
        out.append(contentsOf: [
          UInt8(l & 0xFF), UInt8(l >> 8), UInt8(nl & 0xFF), UInt8(nl >> 8),
        ])
        out.append(data[offset..<(offset + len)])
        offset += len
      }
    }
    appendLE32(crc32(data), to: &out)
    appendLE32(UInt32(truncatingIfNeeded: data.count), to: &out)
    return out
  }

  // MARK: - JSON Encode

  private static func jsonDouble(_ value: Double) -> Any {
    if value.isNaN { return "NaN" }
    if value.isInfinite { return value > 0 ? "Infinity" : "-Infinity" }
    return value
  }

  private static func encodeAnyValue(_ value: OTLPAnyValue) -> [String: Any] {
    switch value {
    case .stringValue(let s): return ["stringValue": s]
    case .boolValue(let b): return ["boolValue": b]
    case .intValue(let i): return ["intValue": String(i)]
    case .doubleValue(let d): return ["doubleValue": jsonDouble(d)]
    case .bytesValue(let b): return ["bytesValue": b.base64EncodedString()]
    case .arrayValue(let items):
      return ["arrayValue": ["values": items.map(encodeAnyValue)]]
    case .kvlistValue(let pairs):
      return ["kvlistValue": ["values": pairs.map(encodeKeyValue)]]
    case .empty:
      return [:]
    }
  }

  private static func encodeKeyValue(_ pair: OTLPKeyValue) -> [String: Any] {
    ["key": pair.key, "value": encodeAnyValue(pair.value)]
  }

  private static func encodeResource(_ resource: OTLPResource) -> [String: Any] {
    guard !resource.attributes.isEmpty else { return [:] }
    return ["attributes": resource.attributes.map(encodeKeyValue)]
  }

  private static func encodeScope(_ scope: OTLPInstrumentationScope) -> [String: Any] {
    var out: [String: Any] = [:]
    if !scope.name.isEmpty { out["name"] = scope.name }
    if !scope.version.isEmpty { out["version"] = scope.version }
    if !scope.attributes.isEmpty { out["attributes"] = scope.attributes.map(encodeKeyValue) }
    return out
  }

  private static func encodeNumberDataPoint(_ point: OTLPNumberDataPoint) -> [String: Any] {
    var out: [String: Any] = [:]
    if !point.attributes.isEmpty { out["attributes"] = point.attributes.map(encodeKeyValue) }
    if point.startTimeUnixNano != 0 { out["startTimeUnixNano"] = String(point.startTimeUnixNano) }
    if point.timeUnixNano != 0 { out["timeUnixNano"] = String(point.timeUnixNano) }
    switch point.value {
    case .asDouble(let d): out["asDouble"] = jsonDouble(d)
    case .asInt(let i): out["asInt"] = String(i)
    case nil: break
    }
    if point.flags != 0 { out["flags"] = Int(point.flags) }
    return out
  }

  private static func encodeHistogramDataPoint(_ point: OTLPHistogramDataPoint) -> [String: Any] {
    var out: [String: Any] = [:]
    if !point.attributes.isEmpty { out["attributes"] = point.attributes.map(encodeKeyValue) }
    if point.startTimeUnixNano != 0 { out["startTimeUnixNano"] = String(point.startTimeUnixNano) }
    if point.timeUnixNano != 0 { out["timeUnixNano"] = String(point.timeUnixNano) }
    if point.count != 0 { out["count"] = String(point.count) }
    if let sum = point.sum { out["sum"] = jsonDouble(sum) }
    if !point.bucketCounts.isEmpty { out["bucketCounts"] = point.bucketCounts.map(String.init) }
    if !point.explicitBounds.isEmpty {
      out["explicitBounds"] = point.explicitBounds.map(jsonDouble)
    }
    if let min = point.min { out["min"] = jsonDouble(min) }
    if let max = point.max { out["max"] = jsonDouble(max) }
    if point.flags != 0 { out["flags"] = Int(point.flags) }
    return out
  }

  private static func encodeMetric(_ metric: OTLPMetric) -> [String: Any] {
    var out: [String: Any] = [:]
    if !metric.name.isEmpty { out["name"] = metric.name }
    if !metric.description.isEmpty { out["description"] = metric.description }
    if !metric.unit.isEmpty { out["unit"] = metric.unit }
    switch metric.data {
    case .gauge(let gauge):
      out["gauge"] = ["dataPoints": gauge.dataPoints.map(encodeNumberDataPoint)]
    case .sum(let sum):
      var s: [String: Any] = ["dataPoints": sum.dataPoints.map(encodeNumberDataPoint)]
      if sum.aggregationTemporality != .unspecified {
        s["aggregationTemporality"] = sum.aggregationTemporality.rawValue
      }
      if sum.isMonotonic { s["isMonotonic"] = true }
      out["sum"] = s
    case .histogram(let histogram):
      var h: [String: Any] = ["dataPoints": histogram.dataPoints.map(encodeHistogramDataPoint)]
      if histogram.aggregationTemporality != .unspecified {
        h["aggregationTemporality"] = histogram.aggregationTemporality.rawValue
      }
      out["histogram"] = h
    case nil:
      break
    }
    return out
  }

  private static func encodeMetricsRequest(_ request: OTLPMetricsRequest) -> [String: Any] {
    guard !request.resourceMetrics.isEmpty else { return [:] }
    return [
      "resourceMetrics": request.resourceMetrics.map { rm -> [String: Any] in
        var out: [String: Any] = [:]
        let resource = encodeResource(rm.resource)
        if !resource.isEmpty { out["resource"] = resource }
        if !rm.scopeMetrics.isEmpty {
          out["scopeMetrics"] = rm.scopeMetrics.map { sm -> [String: Any] in
            var s: [String: Any] = [:]
            let scope = encodeScope(sm.scope)
            if !scope.isEmpty { s["scope"] = scope }
            if !sm.metrics.isEmpty { s["metrics"] = sm.metrics.map(encodeMetric) }
            return s
          }
        }
        return out
      }
    ]
  }

  private static func encodeLogRecord(_ record: OTLPLogRecord) -> [String: Any] {
    var out: [String: Any] = [:]
    if record.timeUnixNano != 0 { out["timeUnixNano"] = String(record.timeUnixNano) }
    if record.observedTimeUnixNano != 0 {
      out["observedTimeUnixNano"] = String(record.observedTimeUnixNano)
    }
    if record.severityNumber != 0 { out["severityNumber"] = record.severityNumber }
    if !record.severityText.isEmpty { out["severityText"] = record.severityText }
    if let body = record.body { out["body"] = encodeAnyValue(body) }
    if !record.attributes.isEmpty { out["attributes"] = record.attributes.map(encodeKeyValue) }
    if !record.traceID.isEmpty { out["traceId"] = hexString(record.traceID) }
    if !record.spanID.isEmpty { out["spanId"] = hexString(record.spanID) }
    if !record.eventName.isEmpty { out["eventName"] = record.eventName }
    return out
  }

  private static func encodeLogsRequest(_ request: OTLPLogsRequest) -> [String: Any] {
    guard !request.resourceLogs.isEmpty else { return [:] }
    return [
      "resourceLogs": request.resourceLogs.map { rl -> [String: Any] in
        var out: [String: Any] = [:]
        let resource = encodeResource(rl.resource)
        if !resource.isEmpty { out["resource"] = resource }
        if !rl.scopeLogs.isEmpty {
          out["scopeLogs"] = rl.scopeLogs.map { sl -> [String: Any] in
            var s: [String: Any] = [:]
            let scope = encodeScope(sl.scope)
            if !scope.isEmpty { s["scope"] = scope }
            if !sl.logRecords.isEmpty { s["logRecords"] = sl.logRecords.map(encodeLogRecord) }
            return s
          }
        }
        return out
      }
    ]
  }

  private static func encodeSpan(_ span: OTLPSpan) -> [String: Any] {
    var out: [String: Any] = [:]
    if !span.traceID.isEmpty { out["traceId"] = hexString(span.traceID) }
    if !span.spanID.isEmpty { out["spanId"] = hexString(span.spanID) }
    if !span.parentSpanID.isEmpty { out["parentSpanId"] = hexString(span.parentSpanID) }
    if !span.name.isEmpty { out["name"] = span.name }
    if span.kind != .unspecified { out["kind"] = span.kind.rawValue }
    if span.startTimeUnixNano != 0 { out["startTimeUnixNano"] = String(span.startTimeUnixNano) }
    if span.endTimeUnixNano != 0 { out["endTimeUnixNano"] = String(span.endTimeUnixNano) }
    if !span.attributes.isEmpty { out["attributes"] = span.attributes.map(encodeKeyValue) }
    if span.status.code != .unset || !span.status.message.isEmpty {
      var status: [String: Any] = [:]
      if span.status.code != .unset { status["code"] = span.status.code.rawValue }
      if !span.status.message.isEmpty { status["message"] = span.status.message }
      out["status"] = status
    }
    return out
  }

  private static func encodeTraceRequest(_ request: OTLPTraceRequest) -> [String: Any] {
    guard !request.resourceSpans.isEmpty else { return [:] }
    return [
      "resourceSpans": request.resourceSpans.map { rs -> [String: Any] in
        var out: [String: Any] = [:]
        let resource = encodeResource(rs.resource)
        if !resource.isEmpty { out["resource"] = resource }
        if !rs.scopeSpans.isEmpty {
          out["scopeSpans"] = rs.scopeSpans.map { ss -> [String: Any] in
            var s: [String: Any] = [:]
            let scope = encodeScope(ss.scope)
            if !scope.isEmpty { s["scope"] = scope }
            if !ss.spans.isEmpty { s["spans"] = ss.spans.map(encodeSpan) }
            return s
          }
        }
        return out
      }
    ]
  }
}

/// Helper converting string attribute maps to sorted OTLP key-values.
enum OTLPValues {
  static func keyValues(_ attributes: [String: String]) -> [OTLPKeyValue] {
    attributes.keys.sorted().map { key in
      OTLPKeyValue(key: key, value: .stringValue(attributes[key] ?? ""))
    }
  }
}

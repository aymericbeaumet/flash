import CoreGraphics
import FlashCore
import Foundation

/// Protocol v1 direct zero-AST binary wire codec and semantic validation.
///
/// Every typed RPC parameter, RPC reply, and state payload encodes/decodes
/// directly via `ProtocolV1BinaryCodable` without any intermediate AST
/// or JSON serialization.
enum PluginWireCodec {
  enum DecodeError: Error, Equatable, CustomStringConvertible {
    case invalidFrame(String)
    case frameTooLarge(Int)
    case unknownMethod(String)

    var description: String {
      switch self {
      case .invalidFrame(let reason): return reason
      case .frameTooLarge(let bytes): return "frame exceeded \(bytes) bytes"
      case .unknownMethod(let method): return PluginProtocol.unknownMethodError(method)
      }
    }
  }

  private static let validWireEvents: Set<String> = Set(ProtocolV1.HostEvents.names)

  // MARK: - Top-level frame encoding / decoding

  /// Encode a Protocol v1 frame into its 16-byte header + binary payload,
  /// enforcing `maxFrameBytes`.
  static func encodeFrame(_ frame: ProtocolV1.Frame) throws -> PluginSocketFrame {
    let parts: (header: ProtocolV1.FrameHeader, payload: Data)
    do {
      parts = try frame.encodeParts()
    } catch {
      throw DecodeError.invalidFrame(String(describing: error))
    }
    guard parts.payload.count <= PluginProtocol.maxFrameBytes else {
      throw DecodeError.frameTooLarge(parts.payload.count)
    }
    return PluginSocketFrame(header: parts.header, payload: parts.payload)
  }

  /// Decode and strictly validate a Protocol v1 socket frame.
  static func decodeFrame(
    _ socketFrame: PluginSocketFrame,
    strictConformance: Bool = false
  ) throws -> ProtocolV1.Frame {
    guard socketFrame.payload.count <= PluginProtocol.maxFrameBytes else {
      throw DecodeError.frameTooLarge(socketFrame.payload.count)
    }
    let frame: ProtocolV1.Frame
    do {
      frame = try ProtocolV1.Frame.decode(
        header: socketFrame.header, payload: socketFrame.payload)
    } catch {
      throw DecodeError.invalidFrame("failed to decode frame: \(error)")
    }
    try validateFrame(frame, strictConformance: strictConformance)
    return frame
  }

  /// Semantic invariants on a decoded `ProtocolV1.Frame`.
  static func validateFrame(
    _ frame: ProtocolV1.Frame,
    strictConformance: Bool = false
  ) throws {
    switch frame {
    case .call(let id, _, let deadlineMs, let trace, _):
      guard id >= 1 else { throw DecodeError.invalidFrame("call id must be >= 1") }
      if let deadlineMs, deadlineMs < 1 {
        throw DecodeError.invalidFrame("deadline_ms must be >= 1")
      }
      if let trace, !Trace.isValid(trace) {
        throw DecodeError.invalidFrame("invalid trace id")
      }

    case .cancel(let id):
      guard id >= 1 else { throw DecodeError.invalidFrame("cancel id must be >= 1") }

    case .replyOk(let id, let method, let payload):
      guard id >= 1 else { throw DecodeError.invalidFrame("reply id must be >= 1") }
      if strictConformance {
        try validateReplyPayloadForConformance(method: method, payload: payload)
      }

    case .replyUnhandled(let id, _):
      guard id >= 1 else { throw DecodeError.invalidFrame("reply id must be >= 1") }

    case .replyError(let id, _, let message):
      guard id >= 1 else { throw DecodeError.invalidFrame("reply id must be >= 1") }
      guard !message.trimmed.isEmpty else {
        throw DecodeError.invalidFrame("reply error message must not be blank")
      }

    case .stateSet(let payload):
      switch payload {
      case .catalog(let source, let items):
        guard !source.isEmpty else {
          throw DecodeError.invalidFrame("catalog source must not be empty")
        }
        if strictConformance {
          for item in items {
            guard !item.id.isEmpty, item.id.utf8.count <= PluginProtocol.maxIDBytes else {
              throw DecodeError.invalidFrame("catalog item id invalid")
            }
          }
        }
      case .status, .timers:
        break
      case .raw(let key, _):
        guard !key.isEmpty else {
          throw DecodeError.invalidFrame("state.set raw key must not be empty")
        }
      }

    case .statePatch(let patch):
      guard !patch.source.isEmpty else {
        throw DecodeError.invalidFrame("state.patch requires non-empty source")
      }
      guard patch.upsert.count + patch.remove.count <= PluginProtocol.maxPatchOps else {
        throw DecodeError.invalidFrame("state.patch exceeds patch_max_ops")
      }
      for item in patch.upsert {
        guard !item.id.isEmpty, item.id.utf8.count <= PluginProtocol.maxIDBytes else {
          throw DecodeError.invalidFrame("state.patch upsert item missing valid id")
        }
      }
      for id in patch.remove {
        guard !id.isEmpty, id.utf8.count <= PluginProtocol.maxIDBytes else {
          throw DecodeError.invalidFrame("state.patch remove id invalid")
        }
      }

    case .sub(let rules):
      guard rules.count <= PluginProtocol.maxSubRules else {
        throw DecodeError.invalidFrame("sub exceeds sub_max_rules")
      }
      for rule in rules {
        guard !rule.event.isEmpty else {
          throw DecodeError.invalidFrame("sub rule event must not be empty")
        }
        if let pid = rule.pid, pid <= 0 {
          throw DecodeError.invalidFrame("sub rule pid must be positive")
        }
      }

    case .event(let name, _):
      let validPoll =
        name.hasPrefix(ProtocolV1.HostEvents.pollPrefix)
        && name.count > ProtocolV1.HostEvents.pollPrefix.count
      guard validWireEvents.contains(name) || validPoll else {
        throw DecodeError.invalidFrame("unknown host event \(name)")
      }

    case .log(_, _, _, let trace):
      if let trace, !Trace.isValid(trace) {
        throw DecodeError.invalidFrame("invalid trace id")
      }
    }
  }

  private static func validateReplyPayloadForConformance(
    method: ProtocolV1.MethodTag,
    payload: Data
  ) throws {
    switch method {
    case .perform:
      let reply: ProtocolV1.PerformReply
      do {
        reply = try ProtocolV1.PerformReply.decodeBinary(payload)
      } catch {
        throw DecodeError.invalidFrame("invalid perform reply: \(error)")
      }
      if let alert = reply.alert, Self.alert(from: alert) == nil {
        throw DecodeError.invalidFrame("invalid perform alert")
      }
    case .hostAX:
      if let snapshot = try? ProtocolV1.AxColumnarSnapshot.decodeBinary(payload) {
        guard isValidAxColumnarSnapshot(snapshot) else {
          throw DecodeError.invalidFrame("ax columnar arrays have mismatched lengths")
        }
      }
    default:
      break
    }
  }

  // MARK: - Dynamic config & host event value bridges

  static func encodeConfig(_ settings: [String: PluginConfigValue]) -> [String: ProtocolV1Value] {
    settings.mapValues(encodeConfigValue)
  }

  static func encodeConfigValue(_ value: PluginConfigValue) -> ProtocolV1Value {
    switch value {
    case .string(let s): return .string(s)
    case .int(let i): return .int(Int64(i))
    case .double(let d): return .double(d)
    case .bool(let b): return .bool(b)
    case .stringArray(let items): return .array(items.map(ProtocolV1Value.string))
    }
  }

  static func encodeAnyObject(_ dict: [String: Any]) -> ProtocolV1Value {
    var out: [String: ProtocolV1Value] = [:]
    out.reserveCapacity(dict.count)
    for (k, v) in dict {
      if let encoded = encodeAnyValue(v) {
        out[k] = encoded
      }
    }
    return .object(out)
  }

  static func encodeAnyValue(_ raw: Any) -> ProtocolV1Value? {
    switch raw {
    case is NSNull:
      return .null
    case let value as ProtocolV1Value:
      return value
    case let value as String:
      return .string(value)
    case let value as Data:
      return .bytes(value)
    case let value as Bool:
      return .bool(value)
    case let value as Int:
      return .int(Int64(value))
    case let value as Int32:
      return .int(Int64(value))
    case let value as Int64:
      return .int(value)
    case let value as UInt:
      return .uint(UInt64(value))
    case let value as UInt32:
      return .uint(UInt64(value))
    case let value as UInt64:
      return .uint(value)
    case let value as Double:
      return value.isFinite ? .double(value) : nil
    case let value as Float:
      return value.isFinite ? .double(Double(value)) : nil
    case let value as CGFloat:
      return value.isFinite ? .double(Double(value)) : nil
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        return .bool(number.boolValue)
      }
      if CFNumberIsFloatType(number) {
        let d = number.doubleValue
        return d.isFinite ? .double(d) : nil
      }
      return .int(number.int64Value)
    case let array as [Any]:
      var out: [ProtocolV1Value] = []
      out.reserveCapacity(array.count)
      for element in array {
        guard let encoded = encodeAnyValue(element) else { return nil }
        out.append(encoded)
      }
      return .array(out)
    case let dict as [String: Any]:
      return encodeAnyObject(dict)
    default:
      return nil
    }
  }

  // MARK: - Columnar AX validation

  static func isValidAxColumnarSnapshot(_ snapshot: ProtocolV1.AxColumnarSnapshot) -> Bool {
    let count = snapshot.handles.count
    guard snapshot.roles.count == count,
      snapshot.titles.count == count,
      snapshot.frames.count == count,
      snapshot.parents.count == count,
      snapshot.enabled.count == count
    else { return false }
    for parent in snapshot.parents where parent < -1 || Int(parent) >= count {
      return false
    }
    if let extra = snapshot.extra {
      for column in extra.values where column.count != count {
        return false
      }
    }
    return true
  }

  // MARK: - Mount & Perform decoding

  enum MountResult: Equatable {
    case accepted(pluginID: String)
    case versionMismatch(pluginVersion: Int)
    case rejected(String)
  }

  static func mountResult(from outcome: ProtocolV1.ReplyOutcome) -> MountResult {
    switch outcome {
    case .error(let message):
      return .rejected(message)
    case .unhandled:
      return .rejected("plugin.mount returned unhandled")
    case .ok(let data):
      guard let reply = try? ProtocolV1.PluginMountReply.decodeBinary(data) else {
        return .rejected("malformed plugin.mount reply")
      }
      guard reply.ok else {
        return .rejected("plugin.mount returned ok=false")
      }
      let version = Int(reply.protocolVersion)
      guard version == PluginProtocol.version else {
        return .versionMismatch(pluginVersion: version)
      }
      return .accepted(pluginID: reply.pluginID)
    }
  }

  static func performOutcome(from outcome: ProtocolV1.ReplyOutcome) -> PluginPerformOutcome {
    switch outcome {
    case .unhandled:
      return .unhandled
    case .error(let message):
      return .failed(message)
    case .ok(let data):
      guard let reply = try? ProtocolV1.PerformReply.decodeBinary(data) else {
        return .failed("malformed perform reply")
      }
      let pid: pid_t?
      if let rawPID = reply.targetPID {
        guard rawPID > 0 else { return .failed("malformed perform reply") }
        pid = rawPID
      } else {
        pid = nil
      }
      let navigationURL: URL?
      if let rawURL = reply.navigationURL {
        guard let url = URLParsing.url(rawURL), url.scheme != nil else {
          return .failed("malformed perform reply")
        }
        navigationURL = url
      } else {
        navigationURL = nil
      }
      let message = reply.message.flatMap { $0.isEmpty ? nil : $0 }
      let alert: PluginAlert?
      if let rawAlert = reply.alert {
        guard let decoded = self.alert(from: rawAlert) else {
          return .failed("malformed perform reply")
        }
        alert = decoded
      } else {
        alert = nil
      }
      return .performed(pid: pid, navigationURL: navigationURL, message: message, alert: alert)
    }
  }

  static func alert(from raw: ProtocolV1.Alert) -> PluginAlert? {
    guard !raw.title.trimmed.isEmpty,
      raw.title.utf8.count <= PluginProtocol.maxAlertTitleBytes
    else { return nil }
    func validateLine(_ text: String?) -> Bool {
      guard let text else { return true }
      return !text.trimmed.isEmpty
        && text.utf8.count <= PluginProtocol.maxAlertValueBytes
        && !text.contains(where: \.isNewline)
    }
    guard validateLine(raw.value), validateLine(raw.widestValue),
      raw.widestValue == nil || raw.value != nil
    else { return nil }
    return PluginAlert(title: raw.title, value: raw.value, widestValue: raw.widestValue)
  }

  // MARK: - Hints, HintsValidate & TextGrid decoding

  static let maxHintTargets = 4_096
  static let maxTextGridLines = 2_048
  static let maxStatusTextBytes = 16 * 1024
  static let maxStatusCarouselLines = 64

  static func hintTargets(
    from outcome: ProtocolV1.ReplyOutcome,
    sourceID: String,
    contextPID: pid_t
  ) -> [PluginWireTarget]? {
    guard case .ok(let data) = outcome,
      let reply = try? ProtocolV1.HintsCollectReply.decodeBinary(data),
      reply.targets.count <= maxHintTargets
    else { return nil }
    if let replyPID = reply.contextPID, replyPID != contextPID {
      return nil
    }
    var targets: [PluginWireTarget] = []
    targets.reserveCapacity(reply.targets.count)
    for item in reply.targets {
      guard let decoded = target(from: item, sourceID: sourceID) else { return nil }
      targets.append(decoded)
    }
    return targets
  }

  enum HintValidationResult: Equatable {
    case valid(frame: CGRect?)
    case invalid
    case unhandled
    case failed
  }

  static func hintValidation(from outcome: ProtocolV1.ReplyOutcome) -> HintValidationResult {
    switch outcome {
    case .unhandled:
      return .unhandled
    case .error:
      return .failed
    case .ok(let data):
      guard let reply = try? ProtocolV1.HintsValidateReply.decodeBinary(data) else {
        return .failed
      }
      guard reply.valid else { return .invalid }
      if let f = reply.frame {
        guard f.width > 0, f.height > 0,
          f.x.isFinite, f.y.isFinite, (f.x + f.width).isFinite, (f.y + f.height).isFinite
        else { return .failed }
        return .valid(frame: CGRect(x: f.x, y: f.y, width: f.width, height: f.height))
      }
      return .valid(frame: nil)
    }
  }

  static func target(from raw: ProtocolV1.HintTarget, sourceID: String) -> PluginWireTarget? {
    let f = raw.frame
    guard !raw.id.isEmpty,
      f.width > 0, f.height > 0,
      f.x.isFinite, f.y.isFinite, (f.x + f.width).isFinite, (f.y + f.height).isFinite
    else { return nil }
    if let contextID = raw.contextID, contextID.isEmpty { return nil }
    if let pid = raw.pid, pid <= 0 { return nil }
    let priority: FlashPriority = raw.priority.map(flashPriority) ?? .normal
    return PluginWireTarget(
      id: raw.id,
      frame: CGRect(x: f.x, y: f.y, width: f.width, height: f.height),
      role: raw.role,
      label: raw.label,
      url: raw.url,
      contextID: raw.contextID,
      pid: raw.pid,
      sourceID: sourceID,
      priority: priority)
  }

  static func textGrid(from outcome: ProtocolV1.ReplyOutcome) -> PluginTextGrid? {
    guard case .ok(let data) = outcome,
      let reply = try? ProtocolV1.HintsTextGridReply.decodeBinary(data)
    else { return nil }
    let columns = Int(reply.columns)
    let rows = Int(reply.rows)
    guard columns <= PluginProtocol.maxTextGridDimension,
      rows <= PluginProtocol.maxTextGridDimension,
      reply.lines.count <= maxTextGridLines
    else { return nil }
    var cell: PluginTextGrid.Cell?
    if let rawCell = reply.cell {
      guard rawCell.width.isFinite, rawCell.width > 0,
        rawCell.height.isFinite, rawCell.height > 0,
        rawCell.padX.isFinite, rawCell.padX >= 0,
        rawCell.padY.isFinite, rawCell.padY >= 0
      else { return nil }
      cell = PluginTextGrid.Cell(
        width: rawCell.width, height: rawCell.height, padX: rawCell.padX, padY: rawCell.padY)
    }
    var lines: [PluginTextGrid.Line] = []
    lines.reserveCapacity(reply.lines.count)
    for line in reply.lines {
      switch line {
      case .text(let row, let column, let text):
        let r = Int(row)
        let c = Int(column)
        guard r < rows, c < columns else { return nil }
        lines.append(.text(row: r, column: c, text: text))
      case .format(let row, let column, let width, let format):
        let r = Int(row)
        let c = Int(column)
        let w = Int(width)
        guard r < rows, c < columns, w >= 1, w <= columns - c else { return nil }
        lines.append(.format(row: r, column: c, width: w, format: format))
      }
    }
    return PluginTextGrid(columns: columns, rows: rows, lines: lines, cell: cell)
  }

  // MARK: - Catalog state.set, state.patch, and items.query decoding

  struct DecodedPublish {
    var source: String?
    var rows: [Candidate]
    var rowBytes: [Int]

    var encodedBytes: Int { Self.catalogBytes(spanSum: rowBytes.reduce(0, +), rows: rows.count) }

    static func catalogBytes(spanSum: Int, rows: Int) -> Int {
      rows == 0 ? 2 : spanSum + rows + 1
    }
  }

  struct DecodedPatch {
    var source: String
    var upsert: [Candidate]
    var upsertBytes: [Int]
    var remove: [String]
  }

  /// Validate and convert typed `StateSetPayload.catalog` items directly.
  static func catalogState(
    source: String,
    items: [ProtocolV1.Item],
    sourceID: String,
    allowedSources: Set<String>,
    descriptor: CandidateSourceDescriptor? = nil
  ) -> DecodedPublish? {
    guard allowedSources.contains(source),
      items.count <= PluginProtocol.maxCatalogRows
    else { return nil }
    var rows: [Candidate] = []
    var rowBytes: [Int] = []
    rows.reserveCapacity(items.count)
    rowBytes.reserveCapacity(items.count)
    var spanSum = 0
    for (index, item) in items.enumerated() {
      guard
        let candidate = decodedCatalogItem(
          item, defaultSource: source, sourceID: sourceID, allowedSources: [source],
          descriptor: descriptor, rowIndex: index)
      else { return nil }
      let bytes = estimatedItemBytes(item)
      spanSum += bytes
      guard
        DecodedPublish.catalogBytes(spanSum: spanSum, rows: rows.count + 1)
          <= PluginProtocol.maxCatalogBytes
      else { return nil }
      rows.append(candidate)
      rowBytes.append(bytes)
    }
    return DecodedPublish(source: source, rows: rows, rowBytes: rowBytes)
  }

  /// Validate and convert typed `StatePatchPayload` items directly.
  static func catalogPatch(
    source: String,
    upsert: [ProtocolV1.Item],
    remove: [String],
    sourceID: String,
    allowedSources: Set<String>,
    descriptor: CandidateSourceDescriptor? = nil
  ) -> DecodedPatch? {
    guard allowedSources.contains(source),
      upsert.count + remove.count <= PluginProtocol.maxPatchOps
    else { return nil }
    var candidates: [Candidate] = []
    var bytes: [Int] = []
    candidates.reserveCapacity(upsert.count)
    bytes.reserveCapacity(upsert.count)
    for (index, item) in upsert.enumerated() {
      guard
        let candidate = decodedCatalogItem(
          item, defaultSource: source, sourceID: sourceID, allowedSources: [source],
          descriptor: descriptor, rowIndex: index)
      else { return nil }
      candidates.append(candidate)
      bytes.append(estimatedItemBytes(item))
    }
    for id in remove {
      guard !id.isEmpty, id.utf8.count <= PluginProtocol.maxIDBytes else { return nil }
    }
    return DecodedPatch(source: source, upsert: candidates, upsertBytes: bytes, remove: remove)
  }

  /// Decode an `items.query` reply for a named live source.
  static func searchRows(
    from outcome: ProtocolV1.ReplyOutcome,
    source: String,
    sourceID: String,
    descriptor: CandidateSourceDescriptor? = nil
  ) -> [Candidate]? {
    guard case .ok(let data) = outcome,
      let reply = try? ProtocolV1.ItemsQueryReply.decodeBinary(data),
      reply.items.count <= PluginProtocol.maxCatalogRows
    else { return nil }
    var rows: [Candidate] = []
    rows.reserveCapacity(reply.items.count)
    var spanSum = 0
    for (index, item) in reply.items.enumerated() {
      guard
        let candidate = decodedCatalogItem(
          item, defaultSource: source, sourceID: sourceID, allowedSources: [source],
          descriptor: descriptor, rowIndex: index)
      else { return nil }
      spanSum += estimatedItemBytes(item)
      guard
        DecodedPublish.catalogBytes(spanSum: spanSum, rows: rows.count + 1)
          <= PluginProtocol.maxCatalogBytes
      else { return nil }
      rows.append(candidate)
    }
    return rows
  }

  /// Decode an `items.query` reply for a per-keystroke evaluator (`source == nil`).
  static func queryAnswers(
    from outcome: ProtocolV1.ReplyOutcome,
    sourceID: String,
    source: String
  ) -> [Candidate]? {
    guard case .ok(let data) = outcome,
      let reply = try? ProtocolV1.ItemsQueryReply.decodeBinary(data),
      reply.items.count <= PluginProtocol.maxAnswers
    else { return nil }
    var answers: [Candidate] = []
    answers.reserveCapacity(reply.items.count)
    var spanSum = 0
    for item in reply.items {
      guard let candidate = decodedEvaluatorItem(item, sourceID: sourceID, source: source) else {
        return nil
      }
      spanSum += estimatedItemBytes(item)
      guard
        DecodedPublish.catalogBytes(spanSum: spanSum, rows: answers.count + 1)
          <= PluginProtocol.maxAnswersBytes
      else { return nil }
      answers.append(candidate)
    }
    return answers
  }

  static func decodedCatalogItem(
    _ item: ProtocolV1.Item,
    defaultSource: String?,
    sourceID: String,
    allowedSources: Set<String>,
    descriptor: CandidateSourceDescriptor? = nil,
    rowIndex: Int = .max
  ) -> Candidate? {
    guard !item.id.isEmpty, item.id.utf8.count <= PluginProtocol.maxIDBytes,
      let source = item.source ?? defaultSource, allowedSources.contains(source),
      !item.title.isEmpty, item.title.utf8.count <= PluginProtocol.maxTitleBytes
    else { return nil }
    let url: URL?
    if let rawURL = item.url {
      guard rawURL.utf8.count <= PluginProtocol.maxURLBytes,
        let parsed = URLParsing.url(rawURL), parsed.scheme != nil
      else { return nil }
      url = parsed
    } else {
      url = nil
    }
    var metadata: [String: String] = [:]
    if let rawMeta = item.metadata {
      guard rawMeta.count <= PluginProtocol.maxMetadataEntries else { return nil }
      for (key, val) in rawMeta {
        guard key.utf8.count <= PluginProtocol.maxMetadataKeyBytes,
          val.utf8.count <= PluginProtocol.maxMetadataValueBytes
        else { return nil }
        metadata[key] = val
      }
    }
    let effect: CandidateEffect?
    if let rawEffect = item.effect {
      guard
        let decoded = candidateEffect(
          from: rawEffect, maxTextBytes: PluginProtocol.maxEffectTextBytes, allowOpen: true)
      else { return nil }
      effect = decoded
    } else {
      effect = nil
    }
    let confirm: String?
    if let rawConfirm = item.confirm {
      guard PluginProtocol.confirmPrompt(rawConfirm) != nil else { return nil }
      confirm = rawConfirm
    } else {
      confirm = nil
    }
    let icon: CandidateIcon?
    if let rawIcon = item.icon {
      guard let decoded = candidateIcon(from: rawIcon) else { return nil }
      icon = decoded
    } else {
      icon = descriptor?.defaultIcon
    }
    var variants: [CommandLineSubmitVariant: CandidateVariant] = [:]
    if let rawVariants = item.variants {
      for (key, spec) in rawVariants {
        guard let submitVariant = CommandLineSubmitVariant(rawValue: key) else { return nil }
        let varConfirm: String?
        if let rawConfirm = spec.confirm {
          guard PluginProtocol.confirmPrompt(rawConfirm) != nil else { return nil }
          varConfirm = rawConfirm
        } else {
          varConfirm = nil
        }
        let varEffect: CandidateEffect?
        if let rawEffect = spec.effect {
          guard
            let decoded = candidateEffect(
              from: rawEffect, maxTextBytes: PluginProtocol.maxEffectTextBytes, allowOpen: true)
          else { return nil }
          varEffect = decoded
        } else {
          varEffect = nil
        }
        if let payload = spec.payload, payload.utf8.count > PluginProtocol.maxMetadataValueBytes {
          return nil
        }
        variants[submitVariant] = CandidateVariant(
          confirm: varConfirm, effect: varEffect, payload: spec.payload)
      }
    }
    if let frecencyKey = item.frecencyKey {
      guard !frecencyKey.isEmpty, frecencyKey.utf8.count <= PluginProtocol.maxIDBytes else {
        return nil
      }
      metadata[CandidateMetadataKey.explicitFrecencyKey] = frecencyKey
    }
    if let subtitle = item.subtitle {
      guard subtitle.utf8.count <= PluginProtocol.maxMetadataValueBytes else { return nil }
      if !subtitle.isEmpty { metadata[CandidateMetadataKey.subtitle] = subtitle }
    }
    if let priority = item.priority {
      metadata[CandidateMetadataKey.priority] = priority.rawValue
    } else if let metaPriority = metadata[CandidateMetadataKey.priority],
      FlashPriority(rawValue: metaPriority) == nil
    {
      return nil
    }
    metadata[CandidateMetadataKey.itemID] = item.id
    metadata[CandidateMetadataKey.source] = source
    metadata[CandidateMetadataKey.sourceID] = sourceID
    if metadata[CandidateMetadataKey.kind] == nil {
      metadata[CandidateMetadataKey.kind] = "plugin"
    }
    let sourceOrder: Int
    if let explicitOrder = item.order {
      sourceOrder = Int(explicitOrder)
    } else if descriptor?.preserveOrder == true {
      sourceOrder = rowIndex
    } else {
      sourceOrder = .max
    }
    return Candidate(
      title: item.title,
      url: url,
      metadata: metadata,
      effect: effect,
      confirm: confirm,
      sourceOrder: sourceOrder,
      icon: icon,
      variants: variants)
  }

  static func candidateIcon(from wire: ProtocolV1.ItemIcon) -> CandidateIcon? {
    switch wire {
    case .bundle(let bundleID, let fallbackScheme):
      guard !bundleID.isEmpty, bundleID.utf8.count <= PluginProtocol.maxIDBytes else { return nil }
      return .bundle(bundleID, fallbackScheme: fallbackScheme)
    case .bundles(let bundleIDs, let fallbackScheme):
      guard !bundleIDs.isEmpty,
        bundleIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= PluginProtocol.maxIDBytes })
      else { return nil }
      return .bundles(bundleIDs, fallbackScheme: fallbackScheme)
    case .pid(let pid, let guiOnly):
      guard pid > 0 else { return nil }
      return .pid(pid, guiOnly: guiOnly ?? false)
    case .file(let path):
      guard path.hasPrefix("/"), path.utf8.count <= PluginProtocol.maxURLBytes else { return nil }
      return .file(path)
    case .scheme(let scheme):
      guard !scheme.isEmpty, scheme.utf8.count <= 64 else { return nil }
      return .scheme(scheme)
    case .terminal:
      return .terminal
    case .hidden:
      return .hidden
    }
  }

  static func wireIcon(from icon: CandidateIcon?) -> ProtocolV1.ItemIcon? {
    guard let icon else { return nil }
    switch icon {
    case .bundle(let bundleID, let fallbackScheme):
      return .bundle(bundleID: bundleID, fallbackScheme: fallbackScheme)
    case .bundles(let bundleIDs, let fallbackScheme):
      return .bundles(bundleIds: bundleIDs, fallbackScheme: fallbackScheme)
    case .pid(let pid, let guiOnly):
      return .pid(pid: pid, guiOnly: guiOnly ? true : nil)
    case .file(let path):
      return .file(path: path)
    case .scheme(let scheme):
      return .scheme(scheme: scheme)
    case .terminal:
      return .terminal
    case .hidden:
      return .hidden
    }
  }

  static func wireSubmitVariant(_ variant: CommandLineSubmitVariant?) -> ProtocolV1.SubmitVariant? {
    switch variant {
    case .shift?: return .shift
    case .option?: return .option
    case nil: return nil
    }
  }

  static func submitVariant(from wire: ProtocolV1.SubmitVariant?) -> CommandLineSubmitVariant? {
    switch wire {
    case .shift?: return .shift
    case .option?: return .option
    case nil: return nil
    }
  }

  private static func decodedEvaluatorItem(
    _ item: ProtocolV1.Item, sourceID: String, source: String
  ) -> Candidate? {
    guard !item.id.isEmpty, item.id.utf8.count <= PluginProtocol.maxIDBytes,
      item.url == nil,
      !item.title.isEmpty, item.title.utf8.count <= PluginProtocol.maxAnswerFieldBytes,
      let rawEffect = item.effect,
      let effect = candidateEffect(
        from: rawEffect, maxTextBytes: PluginProtocol.maxAnswerFieldBytes, allowOpen: false)
    else { return nil }
    var metadata: [String: String] = [
      CandidateMetadataKey.itemID: item.id,
      CandidateMetadataKey.source: source,
      CandidateMetadataKey.sourceID: sourceID,
      CandidateMetadataKey.kind: "query_answer",
      CandidateMetadataKey.priority: FlashPriority.urgent.rawValue,
      CandidateMetadataKey.finishesCommand: "1",
    ]
    if let subtitle = item.subtitle {
      guard subtitle.utf8.count <= PluginProtocol.maxAnswerFieldBytes else { return nil }
      if !subtitle.isEmpty { metadata[CandidateMetadataKey.subtitle] = subtitle }
    }
    return Candidate(title: item.title, metadata: metadata, effect: effect)
  }

  static func candidateEffect(
    from raw: ProtocolV1.Effect, maxTextBytes: Int, allowOpen: Bool
  ) -> CandidateEffect? {
    switch raw {
    case .copyText(let text):
      guard !text.isEmpty, text.utf8.count <= maxTextBytes else { return nil }
      return .copyText(text)
    case .insertText(let text):
      guard !text.isEmpty, text.utf8.count <= maxTextBytes else { return nil }
      return .insertText(text)
    case .open(let url):
      guard allowOpen, url.utf8.count <= maxTextBytes,
        let parsed = URLParsing.url(url),
        let scheme = parsed.scheme,
        PluginHostRequest.isAllowedOpenScheme(scheme, ifHandled: false)
      else { return nil }
      return .openURL(url)
    }
  }

  /// Fast deterministic wire-byte accounting for an item.
  private static func jsonEscapedUTF8Bytes(_ text: String) -> Int {
    var total = 0
    for byte in text.utf8 {
      switch byte {
      case 0x22, 0x5C, 0x08, 0x09, 0x0A, 0x0C, 0x0D:
        total += 2
      case 0x00..<0x20:
        total += 6
      default:
        total += 1
      }
    }
    return total
  }

  static func estimatedItemBytes(_ item: ProtocolV1.Item) -> Int {
    var total = 24 + jsonEscapedUTF8Bytes(item.id) + jsonEscapedUTF8Bytes(item.title)
    if let source = item.source { total += 10 + jsonEscapedUTF8Bytes(source) }
    if let subtitle = item.subtitle { total += 12 + jsonEscapedUTF8Bytes(subtitle) }
    if let url = item.url { total += 8 + jsonEscapedUTF8Bytes(url) }
    if let confirm = item.confirm { total += 12 + jsonEscapedUTF8Bytes(confirm) }
    if let priority = item.priority { total += 12 + priority.rawValue.utf8.count }
    if let effect = item.effect {
      switch effect {
      case .copyText(let t), .insertText(let t): total += 24 + jsonEscapedUTF8Bytes(t)
      case .open(let u): total += 20 + jsonEscapedUTF8Bytes(u)
      }
    }
    if let metadata = item.metadata {
      total += 12
      for (k, v) in metadata {
        total += 6 + jsonEscapedUTF8Bytes(k) + jsonEscapedUTF8Bytes(v)
      }
    }
    if item.order != nil { total += 16 }
    if let frecencyKey = item.frecencyKey { total += 18 + jsonEscapedUTF8Bytes(frecencyKey) }
    if item.icon != nil { total += 48 }
    if let variants = item.variants {
      total += 12
      for (k, v) in variants {
        total += 10 + k.utf8.count
        if let confirm = v.confirm { total += 12 + jsonEscapedUTF8Bytes(confirm) }
        if let payload = v.payload { total += 12 + jsonEscapedUTF8Bytes(payload) }
        if let effect = v.effect {
          switch effect {
          case .copyText(let t), .insertText(let t): total += 24 + jsonEscapedUTF8Bytes(t)
          case .open(let u): total += 20 + jsonEscapedUTF8Bytes(u)
          }
        }
      }
    }
    return total
  }

  // MARK: - Timers & Status state.set validation

  static let pollNameAllowed = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-")

  struct DecodedTimer: Equatable, Sendable {
    enum Kind: String, Sendable {
      case every
      case after
    }
    var kind: Kind
    var ms: Int
    var priority: PollScheduler.Priority
  }

  static func timerRegistrations(
    from registrations: [String: ProtocolV1.TimerSpec]
  ) -> [String: DecodedTimer]? {
    guard registrations.count <= PluginProtocol.pollMaxRegistrations else { return nil }
    var decoded: [String: DecodedTimer] = [:]
    decoded.reserveCapacity(registrations.count)
    for (name, spec) in registrations {
      guard !name.isEmpty, name.utf8.count <= PluginProtocol.pollMaxNameBytes,
        name.unicodeScalars.allSatisfy({ pollNameAllowed.contains($0) })
      else { return nil }
      let kind: DecodedTimer.Kind
      let seconds: Double
      let priority: PollScheduler.Priority
      switch spec {
      case .every(let s, let p):
        kind = .every
        seconds = s
        priority = PluginProtocol.schedulerPriority(for: p)
      case .after(let s, let p):
        kind = .after
        seconds = s
        priority = PluginProtocol.schedulerPriority(for: p)
      }
      guard seconds.isFinite, seconds >= 0, seconds <= Double(PluginProtocol.pollMaxSeconds) else {
        return nil
      }
      if kind == .every, seconds < Double(PluginProtocol.pollMinEveryMs) / 1000.0 {
        return nil
      }
      decoded[name] = DecodedTimer(
        kind: kind, ms: Int((seconds * 1000).rounded()), priority: priority)
    }
    return decoded
  }

  enum DecodedStatusSegment: Equatable {
    case clear
    case value(PluginStatusSegment)
    case malformed
  }

  static func statusSegments(
    from segments: [String: ProtocolV1.StatusValue], declared: Set<String>
  ) -> [(name: String, segment: DecodedStatusSegment)] {
    var decoded: [(name: String, segment: DecodedStatusSegment)] = []
    for (name, rawValue) in segments {
      let key = name.trimmed
      if declared.contains(key) {
        decoded.append((key, statusSegment(from: rawValue)))
      }
    }
    return decoded
  }

  static func statusSegment(from value: ProtocolV1.StatusValue) -> DecodedStatusSegment {
    switch value {
    case .text(let text):
      let trimmed = text.trimmed
      guard trimmed.utf8.count <= maxStatusTextBytes else { return .malformed }
      return trimmed.isEmpty ? .clear : .value(.text(trimmed))
    case .carousel(let prefix, let rawLines, let cycleSeconds):
      guard cycleSeconds >= 1, rawLines.count <= maxStatusCarouselLines else { return .malformed }
      let lines = rawLines.map(\.trimmed).filter { !$0.isEmpty }
      guard !lines.isEmpty else { return .clear }
      let prefixText = prefix ?? ""
      let totalBytes = prefixText.utf8.count + lines.reduce(0) { $0 + $1.utf8.count }
      guard totalBytes <= maxStatusTextBytes * 4 else { return .malformed }
      return .value(
        .carousel(prefix: prefixText, lines: lines, cycleSeconds: Double(cycleSeconds)))
    }
  }

  // MARK: - Outbound host->plugin conversions

  static func wireItem(from candidate: Candidate) -> ProtocolV1.Item {
    var metadata = candidate.metadata
    let itemID =
      metadata.removeValue(forKey: CandidateMetadataKey.itemID)
      ?? candidate.url?.absoluteString
      ?? candidate.title
    let source = metadata[CandidateMetadataKey.source]
    let subtitle = metadata[CandidateMetadataKey.subtitle]
    let priority = metadata[CandidateMetadataKey.priority]
      .flatMap { ProtocolV1.ItemPriority(rawValue: $0) }
    let explicitFrecency = metadata.removeValue(forKey: CandidateMetadataKey.explicitFrecencyKey)
    metadata.removeValue(forKey: CandidateMetadataKey.sourceID)
    let wireEffect = Self.wireEffect(from: candidate.effect)
    let wireVariants: [String: ProtocolV1.ItemVariant]?
    if candidate.variants.isEmpty {
      wireVariants = nil
    } else {
      var mapped: [String: ProtocolV1.ItemVariant] = [:]
      for (key, spec) in candidate.variants {
        mapped[key.rawValue] = ProtocolV1.ItemVariant(
          confirm: spec.confirm,
          effect: Self.wireEffect(from: spec.effect),
          payload: spec.payload)
      }
      wireVariants = mapped
    }
    let wireOrder: UInt32? =
      candidate.sourceOrder >= 0 && candidate.sourceOrder <= Int(UInt32.max)
      ? UInt32(candidate.sourceOrder) : nil
    return ProtocolV1.Item(
      id: itemID,
      source: source,
      title: candidate.title,
      subtitle: subtitle,
      url: candidate.url?.absoluteString,
      metadata: metadata.isEmpty ? nil : metadata,
      effect: wireEffect,
      confirm: candidate.confirm,
      priority: priority,
      order: wireOrder,
      icon: wireIcon(from: candidate.icon),
      frecencyKey: explicitFrecency,
      variants: wireVariants)
  }

  private static func wireEffect(from effect: CandidateEffect?) -> ProtocolV1.Effect? {
    switch effect {
    case .copyText(let text)?: return .copyText(text: text)
    case .insertText(let text)?: return .insertText(text: text)
    case .openURL(let url)?: return .open(url: url)
    case .openApplication?, nil: return nil
    }
  }

  static func wireRect(_ rect: CGRect) -> ProtocolV1.Rect {
    ProtocolV1.Rect(
      x: Double(rect.origin.x),
      y: Double(rect.origin.y),
      width: Double(rect.size.width),
      height: Double(rect.size.height))
  }

  static func hintsCollectParams(from context: AppContext) -> ProtocolV1.HintsCollectParams {
    ProtocolV1.HintsCollectParams(
      bundleID: context.bundleIdentifier,
      pid: context.processID,
      frontWindowFrame: wireRect(context.frontWindowFrame),
      displayScale: context.displayScale.map(Double.init))
  }

  static func hintsTextGridParams(from context: AppContext) -> ProtocolV1.HintsTextGridParams {
    ProtocolV1.HintsTextGridParams(
      bundleID: context.bundleIdentifier,
      pid: context.processID,
      frontWindowFrame: wireRect(context.frontWindowFrame),
      displayScale: context.displayScale.map(Double.init))
  }

  static func hintsValidateParams(
    from context: AppContext, targetID: String
  ) -> ProtocolV1.HintsValidateParams {
    ProtocolV1.HintsValidateParams(
      bundleID: context.bundleIdentifier,
      pid: context.processID,
      frontWindowFrame: wireRect(context.frontWindowFrame),
      targetID: targetID,
      displayScale: context.displayScale.map(Double.init))
  }

  static func performContext(from context: AppContext) -> ProtocolV1.PerformContext {
    ProtocolV1.PerformContext(
      bundleID: context.bundleIdentifier,
      pid: context.processID,
      frontWindowFrame: context.frontWindowFrame.isEmpty
        ? nil : wireRect(context.frontWindowFrame))
  }

  // MARK: - Helpers

  static func flashPriority(_ priority: ProtocolV1.ItemPriority) -> FlashPriority {
    switch priority {
    case .low: return .low
    case .normal: return .normal
    case .important: return .important
    case .urgent: return .urgent
    }
  }
}

// Generated from protocol/v1.json by generate-protocol.py — do not edit by hand.
// Spec SHA-256: 24dd4339a7b19775b03df9602c25839cfa2ba489292689bdf16705ec1d560a62

import Foundation

/// Error thrown when decoding a Protocol v1 binary payload or 16-byte header.
enum ProtocolV1BinaryError: Error, Equatable, Sendable {
  case truncated
  case invalidBool(UInt8)
  case invalidOptionTag(UInt8)
  case invalidEnumTag(UInt8)
  case invalidValueTag(UInt8)
  case invalidUTF8
  case duplicateMapKey(String)
  case nestingTooDeep
  case lengthOverflow
  case trailingBytes(Int)
  case invalidHeader(String)
}

/// Direct zero-AST binary encoding/decoding protocol for Protocol v1 wire types.
protocol ProtocolV1BinaryCodable: Sendable {
  func writeBinary(to writer: inout ProtocolV1.BinaryWriter)
  init(binaryReader reader: inout ProtocolV1.BinaryReader) throws
}

extension ProtocolV1BinaryCodable {
  func encodeBinary() -> Data {
    var writer = ProtocolV1.BinaryWriter()
    writeBinary(to: &writer)
    return writer.finish()
  }

  static func decodeBinary(_ data: Data) throws -> Self {
    var reader = ProtocolV1.BinaryReader(data)
    let value = try Self(binaryReader: &reader)
    guard reader.remaining == 0 else {
      throw ProtocolV1BinaryError.trailingBytes(reader.remaining)
    }
    return value
  }

  static func decodeBinary(_ bytes: [UInt8]) throws -> Self {
    var reader = ProtocolV1.BinaryReader(bytes)
    let value = try Self(binaryReader: &reader)
    guard reader.remaining == 0 else {
      throw ProtocolV1BinaryError.trailingBytes(reader.remaining)
    }
    return value
  }
}

/// Dynamic value for untyped Protocol v1 slots (`any`: config maps, host event
/// payloads, and AX extra attributes). Encodes directly with a 1-byte type tag
/// and zero `Unsafe*` pointer operations.
enum ProtocolV1Value: Sendable, Equatable, Hashable, ProtocolV1BinaryCodable {
  case null
  case bool(Bool)
  case int(Int64)
  case uint(UInt64)
  case double(Double)
  case string(String)
  case bytes(Data)
  case array([ProtocolV1Value])
  case object([String: ProtocolV1Value])

  func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
    switch self {
    case .null:
      writer.writeU8(0)
    case .bool(let value):
      writer.writeU8(1)
      writer.writeBool(value)
    case .int(let value):
      writer.writeU8(2)
      writer.writeI64(value)
    case .uint(let value):
      writer.writeU8(3)
      writer.writeU64(value)
    case .double(let value):
      writer.writeU8(4)
      writer.writeF64(value)
    case .string(let value):
      writer.writeU8(5)
      writer.writeString(value)
    case .bytes(let value):
      writer.writeU8(6)
      writer.writeBytes(value)
    case .array(let list):
      writer.writeU8(7)
      writer.writeU32(UInt32(list.count))
      for item in list {
        item.writeBinary(to: &writer)
      }
    case .object(let map):
      writer.writeU8(8)
      writer.writeU32(UInt32(map.count))
      for key in map.keys.sorted() {
        writer.writeString(key)
        map[key]!.writeBinary(to: &writer)
      }
    }
  }

  init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
    let tag = try reader.readU8()
    switch tag {
    case 0:
      self = .null
    case 1:
      self = .bool(try reader.readBool())
    case 2:
      self = .int(try reader.readI64())
    case 3:
      self = .uint(try reader.readU64())
    case 4:
      self = .double(try reader.readF64())
    case 5:
      self = .string(try reader.readString())
    case 6:
      self = .bytes(try reader.readBytes())
    case 7:
      try reader.enterContainer()
      defer { reader.leaveContainer() }
      let count = try reader.readCount(minElementBytes: 1)
      var list: [ProtocolV1Value] = []
      list.reserveCapacity(count)
      for _ in 0..<count {
        list.append(try ProtocolV1Value(binaryReader: &reader))
      }
      self = .array(list)
    case 8:
      try reader.enterContainer()
      defer { reader.leaveContainer() }
      let count = try reader.readCount(minElementBytes: 5)
      var map: [String: ProtocolV1Value] = [:]
      map.reserveCapacity(count)
      for _ in 0..<count {
        let key = try reader.readString()
        let val = try ProtocolV1Value(binaryReader: &reader)
        guard map.updateValue(val, forKey: key) == nil else {
          throw ProtocolV1BinaryError.duplicateMapKey(key)
        }
      }
      self = .object(map)
    default:
      throw ProtocolV1BinaryError.invalidValueTag(tag)
    }
  }
}

/// Flash Plugin Protocol v1 constants, binary codecs, and generated wire types.
enum ProtocolV1 {
  static let version: Int = 1
  static let specSHA256: String = "24dd4339a7b19775b03df9602c25839cfa2ba489292689bdf16705ec1d560a62"

  enum Transport {
    static let envSockVar: String = "FLASH_PLUGIN_SOCK"
    static let headerBytes: Int = 16
    static let minPayloadBytes: Int = 0
    static let frameBytes: Int = 10_485_760
    static let maxNestingDepth: Int = 64
  }

  enum DeadlinesMs {
    static let startup: Int = 5000
    static let query: Int = 50
    static let hints: Int = 500
    static let textGrid: Int = 500
    static let search: Int = 1000
    static let perform: Int = 10_000
    static let ping: Int = 10_000
    static let idleBeforePing: Int = 60_000
    static let shutdownGrace: Int = 1000
    static let snapshot: Int = 200
    static let doctor: Int = 2000
  }

  enum Quotas {
    static let frameBytes: Int = 10_485_760
    static let snapshotBytes: Int = 262_144
    static let catalogRows: Int = 10_000
    static let catalogBytes: Int = 4_194_304
    static let idBytes: Int = 256
    static let titleBytes: Int = 4096
    static let urlBytes: Int = 16_384
    static let metadataEntries: Int = 64
    static let metadataKeyBytes: Int = 256
    static let metadataValueBytes: Int = 65_536
    static let effectTextBytes: Int = 65_536
    static let answers: Int = 16
    static let answersBytes: Int = 262_144
    static let answerFieldBytes: Int = 16_384
    static let fetchResponseBytes: Int = 1_048_576
    static let fetchTimeoutMs: Int = 8000
    static let fetchResponseBytesMax: Int = 4_194_304
    static let fetchTimeoutMsMax: Int = 30_000
    static let textGridDimension: Int = 10_000
    static let inlinePreviewBytes: Int = 16_384
    static let alertTitleBytes: Int = 256
    static let alertValueBytes: Int = 64
    static let confirmBytes: Int = 256
    static let patchMaxOps: Int = 2048
    static let subMaxRules: Int = 64
    static let postKeysMaxChords: Int = 32
  }

  enum TransportLimits {
    static let pluginRequests: Int = 16
    static let pluginRequestBytes: Int = 33_554_432
    static let pluginHostCalls: Int = 64
    static let pluginOutboundFrames: Int = 64
    static let pluginOutboundBytes: Int = 16_777_216
    static let pluginEventFrames: Int = 256
    static let pluginEventBytes: Int = 16_777_216
    static let pluginReplacementSlots: Int = 256
    static let hostPendingRequests: Int = 64
    static let hostHostRpcs: Int = 64
    static let hostOutboundFrames: Int = 256
    static let hostOutboundBytes: Int = 20_971_520
    static let hostInboundFrames: Int = 256
    static let hostInboundBytes: Int = 20_971_520
  }

  enum Timers {
    static let priorities: [String] = [
      "high",
      "normal",
      "low",
    ]
    static let minEveryMs: Int = 50
    static let maxSeconds: Int = 86_400
    static let maxRegistrations: Int = 64
    static let maxNameBytes: Int = 64
  }

  enum AxSnapshot {
    static let roots: [String] = [
      "windows",
      "menu_bar",
    ]
    static let defaultMaxNodes: Int = 3000
    static let timeoutMs: Int = 5000
    static let columns: [String] = [
      "handles",
      "roles",
      "titles",
      "frames",
      "parents",
      "enabled",
    ]
  }

  enum AppleEvents {
    static let scriptBytes: Int = 65_536
    static let resultBytes: Int = 1_048_576
    static let defaultTimeoutMs: Int = 10_000
    static let maxTimeoutMs: Int = 30_000
    static let concurrency: Int = 4
    static let operations: [String] = [
      "browser_tabs",
      "browser_select",
      "browser_tab_index",
      "browser_tab_move",
      "shortcuts_list",
      "shortcut_run",
      "chat_submit",
    ]
  }

  enum Errors {
    static let unknownMethod: String = "unknown method: <method>"
    static let unknownPlugin: String = "unknown plugin: <plugin>"
    static let protocolMismatch: String = "protocol version mismatch: host v<H>, plugin v1"
    static let mountRepeated: String = "plugin.mount may only be called once"
    static let hostClosed: String = "host closed transport"
    static let hostCallTimeout: String = "host call timed out"
    static let frameOverflow: String = "frame exceeded maximum byte limit"
    static let capabilityDenied: String = "missing <capability> capability"
    static let requestCapacity: String = "plugin request capacity exceeded"
    static let hostCallCapacity: String = "host call capacity exceeded"
    static let deadlineExceeded: String = "deadline exceeded"
    static let cancelled: String = "request cancelled"
    static let confirmationRequired: String = "requires a perform the user confirmed"
    static let userRequestRequired: String = "requires the user to be using the plugin"
  }

  /// 1-byte wire frame kind stored in byte 6 of the 16-byte header.
  enum FrameKind: UInt8, Sendable, Equatable, Hashable, CaseIterable {
    case call = 1
    case replyOk = 2
    case replyUnhandled = 3
    case replyError = 4
    case cancel = 5
    case stateSet = 6
    case statePatch = 7
    case sub = 8
    case event = 9
    case log = 10
  }

  /// 1-byte RPC method tag stored in byte 7 of the 16-byte header.
  enum MethodTag: UInt8, Sendable, Equatable, Hashable, CaseIterable {
    case pluginMount = 1
    case ping = 2
    case itemsQuery = 3
    case hintsCollect = 4
    case hintsTextGrid = 5
    case hintsValidate = 6
    case perform = 7
    case pluginSnapshot = 8
    case doctorCheck = 9
    case serviceCall = 10
    case hostOpen = 64
    case hostFetch = 65
    case hostApp = 66
    case hostAX = 67
    case hostAE = 68
    case hostWifi = 69
    case hostPower = 70
    case hostProcessTable = 71
    case hostHardware = 72
    case hostServiceCall = 73
    case hostEmit = 74
    case hostStatusRead = 75
    case hostInput = 76
    case hostSystem = 77
    case hostAudio = 78
    case hostAppItems = 79
    case hostCalendar = 80
    case hostProcessSignal = 81
    case hostClipboard = 82
    case hostWindows = 83
    case hostNavigate = 84
    case hostNotify = 85
    case hostAlert = 86
    case hostCommand = 87
    case hostStatusEval = 88

    var wireName: String {
      switch self {
      case .pluginMount: return "plugin.mount"
      case .ping: return "ping"
      case .itemsQuery: return "items.query"
      case .hintsCollect: return "hints.collect"
      case .hintsTextGrid: return "hints.text_grid"
      case .hintsValidate: return "hints.validate"
      case .perform: return "perform"
      case .pluginSnapshot: return "plugin.snapshot"
      case .doctorCheck: return "doctor.check"
      case .serviceCall: return "service.call"
      case .hostOpen: return "host.open"
      case .hostFetch: return "host.fetch"
      case .hostApp: return "host.app"
      case .hostAX: return "host.ax"
      case .hostAE: return "host.ae"
      case .hostWifi: return "host.wifi"
      case .hostPower: return "host.power"
      case .hostProcessTable: return "host.process_table"
      case .hostHardware: return "host.hardware"
      case .hostServiceCall: return "host.service_call"
      case .hostEmit: return "host.emit"
      case .hostStatusRead: return "host.status_read"
      case .hostInput: return "host.input"
      case .hostSystem: return "host.system"
      case .hostAudio: return "host.audio"
      case .hostAppItems: return "host.app_items"
      case .hostCalendar: return "host.calendar"
      case .hostProcessSignal: return "host.process_signal"
      case .hostClipboard: return "host.clipboard"
      case .hostWindows: return "host.windows"
      case .hostNavigate: return "host.navigate"
      case .hostNotify: return "host.notify"
      case .hostAlert: return "host.alert"
      case .hostCommand: return "host.command"
      case .hostStatusEval: return "host.status_eval"
      }
    }

    init?(wireName: String) {
      switch wireName {
      case "plugin.mount": self = .pluginMount
      case "ping": self = .ping
      case "items.query": self = .itemsQuery
      case "hints.collect": self = .hintsCollect
      case "hints.text_grid": self = .hintsTextGrid
      case "hints.validate": self = .hintsValidate
      case "perform": self = .perform
      case "plugin.snapshot": self = .pluginSnapshot
      case "doctor.check": self = .doctorCheck
      case "service.call": self = .serviceCall
      case "host.open": self = .hostOpen
      case "host.fetch": self = .hostFetch
      case "host.app": self = .hostApp
      case "host.ax": self = .hostAX
      case "host.ae": self = .hostAE
      case "host.wifi": self = .hostWifi
      case "host.power": self = .hostPower
      case "host.process_table": self = .hostProcessTable
      case "host.hardware": self = .hostHardware
      case "host.service_call": self = .hostServiceCall
      case "host.emit": self = .hostEmit
      case "host.status_read": self = .hostStatusRead
      case "host.input": self = .hostInput
      case "host.system": self = .hostSystem
      case "host.audio": self = .hostAudio
      case "host.app_items": self = .hostAppItems
      case "host.calendar": self = .hostCalendar
      case "host.process_signal": self = .hostProcessSignal
      case "host.clipboard": self = .hostClipboard
      case "host.windows": self = .hostWindows
      case "host.navigate": self = .hostNavigate
      case "host.notify": self = .hostNotify
      case "host.alert": self = .hostAlert
      case "host.command": self = .hostCommand
      case "host.status_eval": self = .hostStatusEval
      default: return nil
      }
    }

    var isHostToPlugin: Bool { rawValue >= 1 && rawValue <= 63 }
    var isPluginToHost: Bool { rawValue >= 64 && rawValue <= 127 }
  }

  enum Methods {
    enum HostToPlugin {
      static let pluginMount: String = "plugin.mount"
      static let ping: String = "ping"
      static let itemsQuery: String = "items.query"
      static let hintsCollect: String = "hints.collect"
      static let hintsTextGrid: String = "hints.text_grid"
      static let hintsValidate: String = "hints.validate"
      static let perform: String = "perform"
      static let pluginSnapshot: String = "plugin.snapshot"
      static let doctorCheck: String = "doctor.check"
      static let serviceCall: String = "service.call"
    }
    enum PluginToHost {
      static let hostOpen: String = "host.open"
      static let hostFetch: String = "host.fetch"
      static let hostApp: String = "host.app"
      static let hostAX: String = "host.ax"
      static let hostAE: String = "host.ae"
      static let hostWifi: String = "host.wifi"
      static let hostPower: String = "host.power"
      static let hostProcessTable: String = "host.process_table"
      static let hostHardware: String = "host.hardware"
      static let hostServiceCall: String = "host.service_call"
      static let hostEmit: String = "host.emit"
      static let hostStatusRead: String = "host.status_read"
      static let hostInput: String = "host.input"
      static let hostSystem: String = "host.system"
      static let hostAudio: String = "host.audio"
      static let hostAppItems: String = "host.app_items"
      static let hostCalendar: String = "host.calendar"
      static let hostProcessSignal: String = "host.process_signal"
      static let hostClipboard: String = "host.clipboard"
      static let hostWindows: String = "host.windows"
      static let hostNavigate: String = "host.navigate"
      static let hostNotify: String = "host.notify"
      static let hostAlert: String = "host.alert"
      static let hostCommand: String = "host.command"
      static let hostStatusEval: String = "host.status_eval"
    }
  }

  static let capabilities: [String] = [
    "accessibility",
    "app_control",
    "app_items",
    "apple_events",
    "audio_devices",
    "calendar",
    "clipboard_read",
    "clipboard_write",
    "fetch_loopback",
    "hardware_metrics",
    "host_command",
    "input_paste",
    "network",
    "network_fetch",
    "network_listen",
    "notify",
    "open",
    "power_assertions",
    "process_signal",
    "process_table",
    "status_alert",
    "status_eval",
    "system_actions",
    "wifi_info",
    "windows",
  ]

  enum HostEvents {
    static let pollPrefix: String = "core:poll:"
    static let names: [String] = [
      "core:apps.changed",
      "core:apps.launched",
      "core:apps.terminated",
      "core:focus.changed",
      "core:window.focus.changed",
      "core:windows.catalog",
      "core:windows.focused",
      "core:windows.removed",
      "core:windows.drag_settled",
      "core:windows.rules_changed",
      "core:screens.changed",
      "core:ax.changed",
      "core:config.changed",
      "core:power.changed",
      "core:network.changed",
      "core:volumes.changed",
      "core:log_level.changed",
      "core:calendar.changed",
      "core:clipboard.changed",
      "core:status.observed",
      "core:session.opened",
      "core:system.slept",
      "core:system.woke",
      "core:displays.slept",
      "core:displays.woke",
      "core:screen.locked",
      "core:screen.unlocked",
      "core:displays.changed",
      "core:space.changed",
      "core:user.idle",
      "core:user.active",
      "core:usb.attached",
      "core:usb.detached",
      "core:clock.minute",
      "core:mode.changed",
      "core:hints.shown",
      "core:hints.committed",
      "core:hints.cancelled",
      "core:monitor.triggered",
    ]
    static let replacement: [String] = [
      "core:apps.changed",
      "core:focus.changed",
      "core:window.focus.changed",
      "core:windows.catalog",
      "core:windows.focused",
      "core:windows.rules_changed",
      "core:screens.changed",
      "core:ax.changed",
      "core:config.changed",
      "core:power.changed",
      "core:network.changed",
      "core:volumes.changed",
      "core:log_level.changed",
      "core:calendar.changed",
      "core:status.observed",
      "core:space.changed",
      "core:mode.changed",
    ]
    static let axNotifications: [String] = [
      "AXFocusedUIElementChanged",
      "AXFocusedWindowChanged",
      "AXMainWindowChanged",
      "AXLayoutChanged",
      "AXSelectedChildrenChanged",
      "AXSelectedRowsChanged",
      "AXValueChanged",
      "AXWindowResized",
      "AXWindowMoved",
      "AXWindowCreated",
      "AXWindowMiniaturized",
      "AXWindowDeminiaturized",
      "AXApplicationHidden",
      "AXApplicationShown",
      "AXTitleChanged",
      "AXCreated",
      "AXUIElementDestroyed",
      "AXRowExpanded",
      "AXRowCollapsed",
      "AXMenuOpened",
      "AXMenuClosed",
    ]
  }

  /// Safe zero-Unsafe* little-endian binary writer.
  struct BinaryWriter: Sendable {
    private(set) var bytes: [UInt8]

    init(capacity: Int = 64) {
      self.bytes = []
      self.bytes.reserveCapacity(capacity)
    }

    mutating func writeU8(_ value: UInt8) {
      bytes.append(value)
    }

    mutating func writeBool(_ value: Bool) {
      bytes.append(value ? 1 : 0)
    }

    mutating func writeU16(_ value: UInt16) {
      bytes.append(UInt8(truncatingIfNeeded: value))
      bytes.append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func writeU32(_ value: UInt32) {
      bytes.append(UInt8(truncatingIfNeeded: value))
      bytes.append(UInt8(truncatingIfNeeded: value >> 8))
      bytes.append(UInt8(truncatingIfNeeded: value >> 16))
      bytes.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    mutating func writeU64(_ value: UInt64) {
      bytes.append(UInt8(truncatingIfNeeded: value))
      bytes.append(UInt8(truncatingIfNeeded: value >> 8))
      bytes.append(UInt8(truncatingIfNeeded: value >> 16))
      bytes.append(UInt8(truncatingIfNeeded: value >> 24))
      bytes.append(UInt8(truncatingIfNeeded: value >> 32))
      bytes.append(UInt8(truncatingIfNeeded: value >> 40))
      bytes.append(UInt8(truncatingIfNeeded: value >> 48))
      bytes.append(UInt8(truncatingIfNeeded: value >> 56))
    }

    mutating func writeI32(_ value: Int32) {
      writeU32(UInt32(bitPattern: value))
    }

    mutating func writeI64(_ value: Int64) {
      writeU64(UInt64(bitPattern: value))
    }

    mutating func writeF64(_ value: Double) {
      writeU64(value.bitPattern)
    }

    mutating func writeString(_ value: String) {
      let utf8 = value.utf8
      writeU32(UInt32(utf8.count))
      bytes.append(contentsOf: utf8)
    }

    mutating func writeBytes(_ value: Data) {
      writeU32(UInt32(value.count))
      bytes.append(contentsOf: value)
    }

    func finish() -> Data {
      Data(bytes)
    }
  }

  /// Safe zero-Unsafe* little-endian binary reader with strict bounds, UTF-8,
  /// duplicate-key, and nesting-depth enforcement.
  struct BinaryReader: Sendable {
    private let bytes: [UInt8]
    private(set) var offset: Int = 0
    private var depth: Int = 0

    init(_ data: Data) {
      self.bytes = Array(data)
    }

    init(_ bytes: [UInt8]) {
      self.bytes = bytes
    }

    var remaining: Int { bytes.count - offset }

    mutating func enterContainer() throws {
      guard depth < Transport.maxNestingDepth else {
        throw ProtocolV1BinaryError.nestingTooDeep
      }
      depth += 1
    }

    mutating func leaveContainer() {
      depth = max(0, depth - 1)
    }

    mutating func readU8() throws -> UInt8 {
      guard offset < bytes.count else { throw ProtocolV1BinaryError.truncated }
      let value = bytes[offset]
      offset += 1
      return value
    }

    mutating func readBool() throws -> Bool {
      let byte = try readU8()
      switch byte {
      case 0: return false
      case 1: return true
      default: throw ProtocolV1BinaryError.invalidBool(byte)
      }
    }

    mutating func readOptionPresent() throws -> Bool {
      let byte = try readU8()
      switch byte {
      case 0: return false
      case 1: return true
      default: throw ProtocolV1BinaryError.invalidOptionTag(byte)
      }
    }

    mutating func readU16() throws -> UInt16 {
      guard remaining >= 2 else { throw ProtocolV1BinaryError.truncated }
      let value = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
      offset += 2
      return value
    }

    mutating func readU32() throws -> UInt32 {
      guard remaining >= 4 else { throw ProtocolV1BinaryError.truncated }
      let value =
        UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
      offset += 4
      return value
    }

    mutating func readU64() throws -> UInt64 {
      guard remaining >= 8 else { throw ProtocolV1BinaryError.truncated }
      let lo =
        UInt64(bytes[offset])
        | (UInt64(bytes[offset + 1]) << 8)
        | (UInt64(bytes[offset + 2]) << 16)
        | (UInt64(bytes[offset + 3]) << 24)
      let hi =
        UInt64(bytes[offset + 4])
        | (UInt64(bytes[offset + 5]) << 8)
        | (UInt64(bytes[offset + 6]) << 16)
        | (UInt64(bytes[offset + 7]) << 24)
      offset += 8
      return lo | (hi << 32)
    }

    mutating func readI32() throws -> Int32 {
      Int32(bitPattern: try readU32())
    }

    mutating func readI64() throws -> Int64 {
      Int64(bitPattern: try readU64())
    }

    mutating func readF64() throws -> Double {
      Double(bitPattern: try readU64())
    }

    mutating func readCount(minElementBytes: Int = 1) throws -> Int {
      let raw = try readU32()
      guard let count = Int(exactly: raw) else {
        throw ProtocolV1BinaryError.lengthOverflow
      }
      if minElementBytes > 0 {
        guard count <= remaining / minElementBytes else {
          throw ProtocolV1BinaryError.truncated
        }
      }
      return count
    }

    mutating func readString() throws -> String {
      let length = try readCount(minElementBytes: 1)
      let end = offset + length
      let slice = bytes[offset..<end]
      offset = end
      guard let string = String(bytes: slice, encoding: .utf8) else {
        throw ProtocolV1BinaryError.invalidUTF8
      }
      return string
    }

    mutating func readBytes() throws -> Data {
      let length = try readCount(minElementBytes: 1)
      let end = offset + length
      let data = Data(bytes[offset..<end])
      offset = end
      return data
    }
  }

  /// Universal RPC reply trichotomy carrying zero-AST binary reply bytes.
  enum ReplyOutcome: Sendable, Equatable {
    case ok(Data)
    case unhandled
    case error(String)
  }

  /// Fixed 16-byte Protocol v1 wire header:
  /// `[u32 LE payload_len][u16 LE flags][u8 frame_kind][u8 method_tag][u64 LE call_id]`.
  struct FrameHeader: Sendable, Equatable {
    static let byteCount = Transport.headerBytes

    var payloadLength: UInt32
    var flags: UInt16
    var kind: FrameKind
    var methodTag: UInt8
    var callID: UInt64

    func encodeBytes() -> [UInt8] {
      var writer = BinaryWriter(capacity: Self.byteCount)
      writer.writeU32(payloadLength)
      writer.writeU16(flags)
      writer.writeU8(kind.rawValue)
      writer.writeU8(methodTag)
      writer.writeU64(callID)
      return writer.bytes
    }

    static func decodeBytes(
      _ bytes: [UInt8],
      offset: Int = 0,
      maxFrameBytes: Int = Transport.frameBytes
    ) throws -> FrameHeader {
      guard bytes.count - offset >= Self.byteCount else {
        throw ProtocolV1BinaryError.truncated
      }
      let payloadLength =
        UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
      let flags = UInt16(bytes[offset + 4]) | (UInt16(bytes[offset + 5]) << 8)
      let rawKind = bytes[offset + 6]
      let methodTag = bytes[offset + 7]
      let idLo =
        UInt64(bytes[offset + 8])
        | (UInt64(bytes[offset + 9]) << 8)
        | (UInt64(bytes[offset + 10]) << 16)
        | (UInt64(bytes[offset + 11]) << 24)
      let idHi =
        UInt64(bytes[offset + 12])
        | (UInt64(bytes[offset + 13]) << 8)
        | (UInt64(bytes[offset + 14]) << 16)
        | (UInt64(bytes[offset + 15]) << 24)
      let callID = idLo | (idHi << 32)

      guard payloadLength <= UInt32(maxFrameBytes) else {
        throw ProtocolV1BinaryError.invalidHeader("oversized frame")
      }
      guard flags == 0 else {
        throw ProtocolV1BinaryError.invalidHeader("unknown flags \(flags)")
      }
      guard let kind = FrameKind(rawValue: rawKind) else {
        throw ProtocolV1BinaryError.invalidHeader("unknown frame kind \(rawKind)")
      }

      switch kind {
      case .call, .replyOk, .replyError:
        guard callID >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("call_id must be >= 1")
        }
        guard MethodTag(rawValue: methodTag) != nil else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \(methodTag)")
        }
      case .replyUnhandled:
        guard callID >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("call_id must be >= 1")
        }
        guard MethodTag(rawValue: methodTag) != nil else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \(methodTag)")
        }
        guard payloadLength == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("reply_unhandled must have empty payload")
        }
      case .cancel:
        guard callID >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("cancel call_id must be >= 1")
        }
        guard methodTag == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("cancel method_tag must be 0")
        }
        guard payloadLength == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("cancel must have empty payload")
        }
      case .stateSet, .statePatch, .sub, .event, .log:
        guard callID == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("non-RPC frame call_id must be 0")
        }
        guard methodTag == 0 else {
          throw ProtocolV1BinaryError.invalidHeader("non-RPC frame method_tag must be 0")
        }
      }

      return FrameHeader(
        payloadLength: payloadLength,
        flags: flags,
        kind: kind,
        methodTag: methodTag,
        callID: callID)
    }
  }

  /// Top-level Protocol v1 wire frame covering RPC, typed state, events, and diagnostics.
  enum Frame: Sendable, Equatable {
    case call(id: UInt64, method: MethodTag, deadlineMs: UInt64?, trace: String?, params: Data)
    case replyOk(id: UInt64, method: MethodTag, payload: Data)
    case replyUnhandled(id: UInt64, method: MethodTag)
    case replyError(id: UInt64, method: MethodTag, message: String)
    case cancel(id: UInt64)
    case stateSet(StateSetPayload)
    case statePatch(StatePatchPayload)
    case sub(rules: [EventRule])
    case event(name: String, payload: ProtocolV1Value)
    case log(level: LogLevel, msg: String, fields: [String: String], trace: String?)

    func encodeParts() throws -> (header: FrameHeader, payload: Data) {
      let kind: FrameKind
      let methodTag: UInt8
      let callID: UInt64
      let payload: Data

      switch self {
      case .call(let id, let method, let deadlineMs, let trace, let params):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("call id must be >= 1")
        }
        kind = .call
        methodTag = method.rawValue
        callID = id
        payload = CallPayload(deadlineMs: deadlineMs, trace: trace, params: params).encodeBinary()
      case .replyOk(let id, let method, let body):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("reply id must be >= 1")
        }
        kind = .replyOk
        methodTag = method.rawValue
        callID = id
        payload = body
      case .replyUnhandled(let id, let method):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("reply id must be >= 1")
        }
        kind = .replyUnhandled
        methodTag = method.rawValue
        callID = id
        payload = Data()
      case .replyError(let id, let method, let message):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("reply id must be >= 1")
        }
        kind = .replyError
        methodTag = method.rawValue
        callID = id
        payload = ReplyErrorPayload(message: message).encodeBinary()
      case .cancel(let id):
        guard id >= 1 else {
          throw ProtocolV1BinaryError.invalidHeader("cancel id must be >= 1")
        }
        kind = .cancel
        methodTag = 0
        callID = id
        payload = Data()
      case .stateSet(let state):
        kind = .stateSet
        methodTag = 0
        callID = 0
        payload = state.encodeBinary()
      case .statePatch(let patch):
        kind = .statePatch
        methodTag = 0
        callID = 0
        payload = patch.encodeBinary()
      case .sub(let rules):
        kind = .sub
        methodTag = 0
        callID = 0
        payload = SubPayload(rules: rules).encodeBinary()
      case .event(let name, let body):
        kind = .event
        methodTag = 0
        callID = 0
        payload = EventPayload(name: name, payload: body).encodeBinary()
      case .log(let level, let msg, let fields, let trace):
        kind = .log
        methodTag = 0
        callID = 0
        payload = LogPayload(level: level, msg: msg, fields: fields, trace: trace).encodeBinary()
      }

      guard payload.count <= Transport.frameBytes else {
        throw ProtocolV1BinaryError.invalidHeader("oversized frame")
      }
      let header = FrameHeader(
        payloadLength: UInt32(payload.count),
        flags: 0,
        kind: kind,
        methodTag: methodTag,
        callID: callID)
      return (header, payload)
    }

    static func decode(header: FrameHeader, payload: Data) throws -> Frame {
      guard payload.count == Int(header.payloadLength) else {
        throw ProtocolV1BinaryError.truncated
      }
      switch header.kind {
      case .call:
        guard let method = MethodTag(rawValue: header.methodTag) else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \(header.methodTag)")
        }
        let body = try CallPayload.decodeBinary(payload)
        return .call(
          id: header.callID,
          method: method,
          deadlineMs: body.deadlineMs,
          trace: body.trace,
          params: body.params)
      case .replyOk:
        guard let method = MethodTag(rawValue: header.methodTag) else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \(header.methodTag)")
        }
        return .replyOk(id: header.callID, method: method, payload: payload)
      case .replyUnhandled:
        guard let method = MethodTag(rawValue: header.methodTag) else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \(header.methodTag)")
        }
        return .replyUnhandled(id: header.callID, method: method)
      case .replyError:
        guard let method = MethodTag(rawValue: header.methodTag) else {
          throw ProtocolV1BinaryError.invalidHeader("unknown method tag \(header.methodTag)")
        }
        let body = try ReplyErrorPayload.decodeBinary(payload)
        return .replyError(id: header.callID, method: method, message: body.message)
      case .cancel:
        return .cancel(id: header.callID)
      case .stateSet:
        return .stateSet(try StateSetPayload.decodeBinary(payload))
      case .statePatch:
        return .statePatch(try StatePatchPayload.decodeBinary(payload))
      case .sub:
        let body = try SubPayload.decodeBinary(payload)
        return .sub(rules: body.rules)
      case .event:
        let body = try EventPayload.decodeBinary(payload)
        return .event(name: body.name, payload: body.payload)
      case .log:
        let body = try LogPayload.decodeBinary(payload)
        return .log(level: body.level, msg: body.msg, fields: body.fields, trace: body.trace)
      }
    }
  }

  /// Structured log severity level ordered from quietest to most verbose.
  enum LogLevel: String, Sendable, Equatable, Hashable, CaseIterable, ProtocolV1BinaryCodable {
    case off = "off"
    case error = "error"
    case warn = "warn"
    case info = "info"
    case debug = "debug"
    case trace = "trace"

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .off: writer.writeU8(0)
      case .error: writer.writeU8(1)
      case .warn: writer.writeU8(2)
      case .info: writer.writeU8(3)
      case .debug: writer.writeU8(4)
      case .trace: writer.writeU8(5)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0: self = .off
      case 1: self = .error
      case 2: self = .warn
      case 3: self = .info
      case 4: self = .debug
      case 5: self = .trace
      default: throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Coalescing slack tier for plugin timer registrations on the shared host clock.
  enum TimerPriority: String, Sendable, Equatable, Hashable, CaseIterable, ProtocolV1BinaryCodable {
    case high = "high"
    case normal = "normal"
    case low = "low"

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .high: writer.writeU8(0)
      case .normal: writer.writeU8(1)
      case .low: writer.writeU8(2)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0: self = .high
      case 1: self = .normal
      case 2: self = .low
      default: throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Root tree walked by host.ax snapshot.
  enum AxSnapshotRoot: String, Sendable, Equatable, Hashable, CaseIterable, ProtocolV1BinaryCodable
  {
    case windows = "windows"
    case menuBar = "menu_bar"

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .windows: writer.writeU8(0)
      case .menuBar: writer.writeU8(1)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0: self = .windows
      case 1: self = .menuBar
      default: throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Modifier keys accepted by host.app post_keys.
  enum KeyModifier: String, Sendable, Equatable, Hashable, CaseIterable, ProtocolV1BinaryCodable {
    case command = "command"
    case control = "control"
    case option = "option"
    case shift = "shift"

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .command: writer.writeU8(0)
      case .control: writer.writeU8(1)
      case .option: writer.writeU8(2)
      case .shift: writer.writeU8(3)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0: self = .command
      case 1: self = .control
      case 2: self = .option
      case 3: self = .shift
      default: throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Semantic salience tier for items and hint targets.
  enum ItemPriority: String, Sendable, Equatable, Hashable, CaseIterable, ProtocolV1BinaryCodable {
    case low = "low"
    case normal = "normal"
    case important = "important"
    case urgent = "urgent"

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .low: writer.writeU8(0)
      case .normal: writer.writeU8(1)
      case .important: writer.writeU8(2)
      case .urgent: writer.writeU8(3)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0: self = .low
      case 1: self = .normal
      case 2: self = .important
      case 3: self = .urgent
      default: throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Modified Return chord used to submit a Flashlight row or bang.
  enum SubmitVariant: String, Sendable, Equatable, Hashable, CaseIterable, ProtocolV1BinaryCodable {
    case shift = "shift"
    case option = "option"

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .shift: writer.writeU8(0)
      case .option: writer.writeU8(1)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0: self = .shift
      case 1: self = .option
      default: throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Health severity reported by doctor.check.
  enum DoctorStatus: String, Sendable, Equatable, Hashable, CaseIterable, ProtocolV1BinaryCodable {
    case ok = "ok"
    case warn = "warn"
    case error = "error"

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .ok: writer.writeU8(0)
      case .warn: writer.writeU8(1)
      case .error: writer.writeU8(2)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0: self = .ok
      case 1: self = .warn
      case 2: self = .error
      default: throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Declarative icon specification for a Flashlight row or bang.
  enum ItemIcon: Sendable, Equatable, ProtocolV1BinaryCodable {
    case bundle(bundleID: String, fallbackScheme: String?)
    case bundles(bundleIds: [String], fallbackScheme: String?)
    case pid(pid: Int32, guiOnly: Bool?)
    case file(path: String)
    case scheme(scheme: String)
    case terminal
    case hidden

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .bundle(let bundleID, let fallbackScheme):
        writer.writeU8(0)
        writer.writeString(bundleID)
        if let optValV0F1 = fallbackScheme {
          writer.writeU8(1)
          writer.writeString(optValV0F1)
        } else {
          writer.writeU8(0)
        }
      case .bundles(let bundleIds, let fallbackScheme):
        writer.writeU8(1)
        writer.writeU32(UInt32(bundleIds.count))
        for elemV1F0 in bundleIds {
          writer.writeString(elemV1F0)
        }
        if let optValV1F1 = fallbackScheme {
          writer.writeU8(1)
          writer.writeString(optValV1F1)
        } else {
          writer.writeU8(0)
        }
      case .pid(let pid, let guiOnly):
        writer.writeU8(2)
        writer.writeI32(pid)
        if let optValV2F1 = guiOnly {
          writer.writeU8(1)
          writer.writeBool(optValV2F1)
        } else {
          writer.writeU8(0)
        }
      case .file(let path):
        writer.writeU8(3)
        writer.writeString(path)
      case .scheme(let scheme):
        writer.writeU8(4)
        writer.writeString(scheme)
      case .terminal:
        writer.writeU8(5)
      case .hidden:
        writer.writeU8(6)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readString()
        let valV0F1: String?
        if try reader.readOptionPresent() {
          let optValV0F1 = try reader.readString()
          valV0F1 = optValV0F1
        } else {
          valV0F1 = nil
        }
        self = .bundle(bundleID: valV0F0, fallbackScheme: valV0F1)
      case 1:
        let arrCountV1F0 = try reader.readCount(minElementBytes: 1)
        var arrBufV1F0: [String] = []
        arrBufV1F0.reserveCapacity(arrCountV1F0)
        for _ in 0..<arrCountV1F0 {
          let arrItemV1F0 = try reader.readString()
          arrBufV1F0.append(arrItemV1F0)
        }
        let valV1F0 = arrBufV1F0
        let valV1F1: String?
        if try reader.readOptionPresent() {
          let optValV1F1 = try reader.readString()
          valV1F1 = optValV1F1
        } else {
          valV1F1 = nil
        }
        self = .bundles(bundleIds: valV1F0, fallbackScheme: valV1F1)
      case 2:
        let valV2F0 = try reader.readI32()
        let valV2F1: Bool?
        if try reader.readOptionPresent() {
          let optValV2F1 = try reader.readBool()
          valV2F1 = optValV2F1
        } else {
          valV2F1 = nil
        }
        self = .pid(pid: valV2F0, guiOnly: valV2F1)
      case 3:
        let valV3F0 = try reader.readString()
        self = .file(path: valV3F0)
      case 4:
        let valV4F0 = try reader.readString()
        self = .scheme(scheme: valV4F0)
      case 5:
        self = .terminal
      case 6:
        self = .hidden
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Per-submit-variant (Shift-Return / Option-Return) override declared on an Item.
  struct ItemVariant: Sendable, Equatable, ProtocolV1BinaryCodable {
    var confirm: String? = nil
    var effect: ProtocolV1.Effect? = nil
    var payload: String? = nil

    init(
      confirm: String? = nil,
      effect: ProtocolV1.Effect? = nil,
      payload: String? = nil
    ) {
      self.confirm = confirm
      self.effect = effect
      self.payload = payload
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.confirm {
        writer.writeU8(1)
        writer.writeString(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.effect {
        writer.writeU8(1)
        optVal1.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.payload {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: String?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readString()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.confirm = decoded0
      let decoded1: ProtocolV1.Effect?
      if try reader.readOptionPresent() {
        let optVal1 = try ProtocolV1.Effect(binaryReader: &reader)
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.effect = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.payload = decoded2
    }
  }

  /// Axis-aligned rectangle in global NSScreen coordinates (AppKit points).
  struct Rect: Sendable, Equatable, ProtocolV1BinaryCodable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
      self.x = x
      self.y = y
      self.width = width
      self.height = height
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeF64(self.x)
      writer.writeF64(self.y)
      writer.writeF64(self.width)
      writer.writeF64(self.height)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readF64()
      self.x = decoded0
      let decoded1 = try reader.readF64()
      self.y = decoded1
      let decoded2 = try reader.readF64()
      self.width = decoded2
      let decoded3 = try reader.readF64()
      self.height = decoded3
    }
  }

  /// Closed host-executed effect attached to an Item.
  enum Effect: Sendable, Equatable, ProtocolV1BinaryCodable {
    case copyText(text: String)
    case insertText(text: String)
    case `open`(url: String)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .copyText(let text):
        writer.writeU8(0)
        writer.writeString(text)
      case .insertText(let text):
        writer.writeU8(1)
        writer.writeString(text)
      case .`open`(let url):
        writer.writeU8(2)
        writer.writeString(url)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readString()
        self = .copyText(text: valV0F0)
      case 1:
        let valV1F0 = try reader.readString()
        self = .insertText(text: valV1F0)
      case 2:
        let valV2F0 = try reader.readString()
        self = .`open`(url: valV2F0)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Unified item for pushed catalogs (state_set / state_patch), live source searches, and
  /// per-keystroke evaluator answers.
  struct Item: Sendable, Equatable, ProtocolV1BinaryCodable {
    /// Stable identifier within source for delta patching and deduplication.
    var id: String
    /// Manifest sources[].name; required for catalog and live-source items, omitted for evaluator
    /// answers.
    var source: String? = nil
    var title: String
    var subtitle: String? = nil
    var url: String? = nil
    var metadata: [String: String]? = nil
    var effect: ProtocolV1.Effect? = nil
    var confirm: String? = nil
    var priority: ProtocolV1.ItemPriority? = nil
    /// Source-defined ordering tie-break (lowest first) for empty queries and equal scores.
    var order: UInt32? = nil
    /// Explicit declarative row icon.
    var icon: ProtocolV1.ItemIcon? = nil
    /// Explicit stable key for frecency ranking across sessions.
    var frecencyKey: String? = nil
    /// Per-submit-variant overrides keyed by SubmitVariant wire name (shift, option).
    var variants: [String: ProtocolV1.ItemVariant]? = nil

    init(
      id: String,
      source: String? = nil,
      title: String,
      subtitle: String? = nil,
      url: String? = nil,
      metadata: [String: String]? = nil,
      effect: ProtocolV1.Effect? = nil,
      confirm: String? = nil,
      priority: ProtocolV1.ItemPriority? = nil,
      order: UInt32? = nil,
      icon: ProtocolV1.ItemIcon? = nil,
      frecencyKey: String? = nil,
      variants: [String: ProtocolV1.ItemVariant]? = nil
    ) {
      self.id = id
      self.source = source
      self.title = title
      self.subtitle = subtitle
      self.url = url
      self.metadata = metadata
      self.effect = effect
      self.confirm = confirm
      self.priority = priority
      self.order = order
      self.icon = icon
      self.frecencyKey = frecencyKey
      self.variants = variants
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.id)
      if let optVal1 = self.source {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      writer.writeString(self.title)
      if let optVal3 = self.subtitle {
        writer.writeU8(1)
        writer.writeString(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.url {
        writer.writeU8(1)
        writer.writeString(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.metadata {
        writer.writeU8(1)
        writer.writeU32(UInt32(optVal5.count))
        for mapKey5O in optVal5.keys.sorted() {
          writer.writeString(mapKey5O)
          writer.writeString(optVal5[mapKey5O]!)
        }
      } else {
        writer.writeU8(0)
      }
      if let optVal6 = self.effect {
        writer.writeU8(1)
        optVal6.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
      if let optVal7 = self.confirm {
        writer.writeU8(1)
        writer.writeString(optVal7)
      } else {
        writer.writeU8(0)
      }
      if let optVal8 = self.priority {
        writer.writeU8(1)
        optVal8.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
      if let optVal9 = self.order {
        writer.writeU8(1)
        writer.writeU32(optVal9)
      } else {
        writer.writeU8(0)
      }
      if let optVal10 = self.icon {
        writer.writeU8(1)
        optVal10.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
      if let optVal11 = self.frecencyKey {
        writer.writeU8(1)
        writer.writeString(optVal11)
      } else {
        writer.writeU8(0)
      }
      if let optVal12 = self.variants {
        writer.writeU8(1)
        writer.writeU32(UInt32(optVal12.count))
        for mapKey12O in optVal12.keys.sorted() {
          writer.writeString(mapKey12O)
          optVal12[mapKey12O]!.writeBinary(to: &writer)
        }
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.id = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.source = decoded1
      let decoded2 = try reader.readString()
      self.title = decoded2
      let decoded3: String?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readString()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.subtitle = decoded3
      let decoded4: String?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readString()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.url = decoded4
      let decoded5: [String: String]?
      if try reader.readOptionPresent() {
        let mapCount5O = try reader.readCount(minElementBytes: 4)
        var mapBuf5O: [String: String] = [:]
        mapBuf5O.reserveCapacity(mapCount5O)
        for _ in 0..<mapCount5O {
          let mapKey5O = try reader.readString()
          let mapVal5O = try reader.readString()
          guard mapBuf5O.updateValue(mapVal5O, forKey: mapKey5O) == nil else {
            throw ProtocolV1BinaryError.duplicateMapKey(mapKey5O)
          }
        }
        let optVal5 = mapBuf5O
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.metadata = decoded5
      let decoded6: ProtocolV1.Effect?
      if try reader.readOptionPresent() {
        let optVal6 = try ProtocolV1.Effect(binaryReader: &reader)
        decoded6 = optVal6
      } else {
        decoded6 = nil
      }
      self.effect = decoded6
      let decoded7: String?
      if try reader.readOptionPresent() {
        let optVal7 = try reader.readString()
        decoded7 = optVal7
      } else {
        decoded7 = nil
      }
      self.confirm = decoded7
      let decoded8: ProtocolV1.ItemPriority?
      if try reader.readOptionPresent() {
        let optVal8 = try ProtocolV1.ItemPriority(binaryReader: &reader)
        decoded8 = optVal8
      } else {
        decoded8 = nil
      }
      self.priority = decoded8
      let decoded9: UInt32?
      if try reader.readOptionPresent() {
        let optVal9 = try reader.readU32()
        decoded9 = optVal9
      } else {
        decoded9 = nil
      }
      self.order = decoded9
      let decoded10: ProtocolV1.ItemIcon?
      if try reader.readOptionPresent() {
        let optVal10 = try ProtocolV1.ItemIcon(binaryReader: &reader)
        decoded10 = optVal10
      } else {
        decoded10 = nil
      }
      self.icon = decoded10
      let decoded11: String?
      if try reader.readOptionPresent() {
        let optVal11 = try reader.readString()
        decoded11 = optVal11
      } else {
        decoded11 = nil
      }
      self.frecencyKey = decoded11
      let decoded12: [String: ProtocolV1.ItemVariant]?
      if try reader.readOptionPresent() {
        let mapCount12O = try reader.readCount(minElementBytes: 4)
        var mapBuf12O: [String: ProtocolV1.ItemVariant] = [:]
        mapBuf12O.reserveCapacity(mapCount12O)
        for _ in 0..<mapCount12O {
          let mapKey12O = try reader.readString()
          let mapVal12O = try ProtocolV1.ItemVariant(binaryReader: &reader)
          guard mapBuf12O.updateValue(mapVal12O, forKey: mapKey12O) == nil else {
            throw ProtocolV1BinaryError.duplicateMapKey(mapKey12O)
          }
        }
        let optVal12 = mapBuf12O
        decoded12 = optVal12
      } else {
        decoded12 = nil
      }
      self.variants = decoded12
    }
  }

  /// Interactive hint target reported by hints.collect.
  struct HintTarget: Sendable, Equatable, ProtocolV1BinaryCodable {
    var id: String
    var frame: ProtocolV1.Rect
    var role: String? = nil
    var label: String? = nil
    var url: String? = nil
    var pid: Int32? = nil
    var priority: ProtocolV1.ItemPriority? = nil
    var contextID: String? = nil

    init(
      id: String,
      frame: ProtocolV1.Rect,
      role: String? = nil,
      label: String? = nil,
      url: String? = nil,
      pid: Int32? = nil,
      priority: ProtocolV1.ItemPriority? = nil,
      contextID: String? = nil
    ) {
      self.id = id
      self.frame = frame
      self.role = role
      self.label = label
      self.url = url
      self.pid = pid
      self.priority = priority
      self.contextID = contextID
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.id)
      self.frame.writeBinary(to: &writer)
      if let optVal2 = self.role {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.label {
        writer.writeU8(1)
        writer.writeString(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.url {
        writer.writeU8(1)
        writer.writeString(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.pid {
        writer.writeU8(1)
        writer.writeI32(optVal5)
      } else {
        writer.writeU8(0)
      }
      if let optVal6 = self.priority {
        writer.writeU8(1)
        optVal6.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
      if let optVal7 = self.contextID {
        writer.writeU8(1)
        writer.writeString(optVal7)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.id = decoded0
      let decoded1 = try ProtocolV1.Rect(binaryReader: &reader)
      self.frame = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.role = decoded2
      let decoded3: String?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readString()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.label = decoded3
      let decoded4: String?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readString()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.url = decoded4
      let decoded5: Int32?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readI32()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.pid = decoded5
      let decoded6: ProtocolV1.ItemPriority?
      if try reader.readOptionPresent() {
        let optVal6 = try ProtocolV1.ItemPriority(binaryReader: &reader)
        decoded6 = optVal6
      } else {
        decoded6 = nil
      }
      self.priority = decoded6
      let decoded7: String?
      if try reader.readOptionPresent() {
        let optVal7 = try reader.readString()
        decoded7 = optVal7
      } else {
        decoded7 = nil
      }
      self.contextID = decoded7
    }
  }

  /// Cell dimensions and origin padding in AppKit points for hints.text_grid.
  struct TextGridCell: Sendable, Equatable, ProtocolV1BinaryCodable {
    var width: Double
    var height: Double
    var padX: Double
    var padY: Double

    init(width: Double, height: Double, padX: Double, padY: Double) {
      self.width = width
      self.height = height
      self.padX = padX
      self.padY = padY
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeF64(self.width)
      writer.writeF64(self.height)
      writer.writeF64(self.padX)
      writer.writeF64(self.padY)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readF64()
      self.width = decoded0
      let decoded1 = try reader.readF64()
      self.height = decoded1
      let decoded2 = try reader.readF64()
      self.padX = decoded2
      let decoded3 = try reader.readF64()
      self.padY = decoded3
    }
  }

  /// One line in a hints.text_grid reply: plain captured cell text or an expanded status format.
  enum TextGridLine: Sendable, Equatable, ProtocolV1BinaryCodable {
    case text(row: UInt32, column: UInt32, text: String)
    case format(row: UInt32, column: UInt32, width: UInt32, format: String)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .text(let row, let column, let text):
        writer.writeU8(0)
        writer.writeU32(row)
        writer.writeU32(column)
        writer.writeString(text)
      case .format(let row, let column, let width, let format):
        writer.writeU8(1)
        writer.writeU32(row)
        writer.writeU32(column)
        writer.writeU32(width)
        writer.writeString(format)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readU32()
        let valV0F1 = try reader.readU32()
        let valV0F2 = try reader.readString()
        self = .text(row: valV0F0, column: valV0F1, text: valV0F2)
      case 1:
        let valV1F0 = try reader.readU32()
        let valV1F1 = try reader.readU32()
        let valV1F2 = try reader.readU32()
        let valV1F3 = try reader.readString()
        self = .format(row: valV1F0, column: valV1F1, width: valV1F2, format: valV1F3)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Rotating status segment lines driven by the host clock.
  struct CarouselValue: Sendable, Equatable, ProtocolV1BinaryCodable {
    var prefix: String? = nil
    var lines: [String]
    var cycleSeconds: UInt32

    init(prefix: String? = nil, lines: [String], cycleSeconds: UInt32) {
      self.prefix = prefix
      self.lines = lines
      self.cycleSeconds = cycleSeconds
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.prefix {
        writer.writeU8(1)
        writer.writeString(optVal0)
      } else {
        writer.writeU8(0)
      }
      writer.writeU32(UInt32(self.lines.count))
      for elem1 in self.lines {
        writer.writeString(elem1)
      }
      writer.writeU32(self.cycleSeconds)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: String?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readString()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.prefix = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [String] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try reader.readString()
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.lines = decoded1
      let decoded2 = try reader.readU32()
      self.cycleSeconds = decoded2
    }
  }

  /// One published status segment value: plain markup text (empty clears) or a host-rotated
  /// carousel.
  enum StatusValue: Sendable, Equatable, ProtocolV1BinaryCodable {
    case text(value: String)
    case carousel(prefix: String?, lines: [String], cycleSeconds: UInt32)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .text(let value):
        writer.writeU8(0)
        writer.writeString(value)
      case .carousel(let prefix, let lines, let cycleSeconds):
        writer.writeU8(1)
        if let optValV1F0 = prefix {
          writer.writeU8(1)
          writer.writeString(optValV1F0)
        } else {
          writer.writeU8(0)
        }
        writer.writeU32(UInt32(lines.count))
        for elemV1F1 in lines {
          writer.writeString(elemV1F1)
        }
        writer.writeU32(cycleSeconds)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readString()
        self = .text(value: valV0F0)
      case 1:
        let valV1F0: String?
        if try reader.readOptionPresent() {
          let optValV1F0 = try reader.readString()
          valV1F0 = optValV1F0
        } else {
          valV1F0 = nil
        }
        let arrCountV1F1 = try reader.readCount(minElementBytes: 1)
        var arrBufV1F1: [String] = []
        arrBufV1F1.reserveCapacity(arrCountV1F1)
        for _ in 0..<arrCountV1F1 {
          let arrItemV1F1 = try reader.readString()
          arrBufV1F1.append(arrItemV1F1)
        }
        let valV1F1 = arrBufV1F1
        let valV1F2 = try reader.readU32()
        self = .carousel(prefix: valV1F0, lines: valV1F1, cycleSeconds: valV1F2)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// One host-clock timer registration inside StateSetPayload::Timers.
  enum TimerSpec: Sendable, Equatable, ProtocolV1BinaryCodable {
    case every(seconds: Double, priority: ProtocolV1.TimerPriority)
    case after(seconds: Double, priority: ProtocolV1.TimerPriority)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .every(let seconds, let priority):
        writer.writeU8(0)
        writer.writeF64(seconds)
        priority.writeBinary(to: &writer)
      case .after(let seconds, let priority):
        writer.writeU8(1)
        writer.writeF64(seconds)
        priority.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readF64()
        let valV0F1 = try ProtocolV1.TimerPriority(binaryReader: &reader)
        self = .every(seconds: valV0F0, priority: valV0F1)
      case 1:
        let valV1F0 = try reader.readF64()
        let valV1F1 = try ProtocolV1.TimerPriority(binaryReader: &reader)
        self = .after(seconds: valV1F0, priority: valV1F1)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Centred host status alert returned in a perform reply.
  struct Alert: Sendable, Equatable, ProtocolV1BinaryCodable {
    var title: String
    var value: String? = nil
    var widestValue: String? = nil

    init(title: String, value: String? = nil, widestValue: String? = nil) {
      self.title = title
      self.value = value
      self.widestValue = widestValue
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.title)
      if let optVal1 = self.value {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.widestValue {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.title = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.value = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.widestValue = decoded2
    }
  }

  /// One dynamic host-side event subscription filter sent via sub.
  struct EventRule: Sendable, Equatable, ProtocolV1BinaryCodable {
    /// Exact core:* or <plugin>:* event name or trailing wildcard glob (e.g. core:apps.*).
    var event: String
    /// Optional process id filter; host drops events for other pids before serialization.
    var pid: Int32? = nil
    /// Optional exact bundle identifier filter.
    var bundleID: String? = nil
    /// Optional AX notification allowlist when event is core:ax.changed.
    var notifications: [String]? = nil

    init(
      event: String,
      pid: Int32? = nil,
      bundleID: String? = nil,
      notifications: [String]? = nil
    ) {
      self.event = event
      self.pid = pid
      self.bundleID = bundleID
      self.notifications = notifications
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.event)
      if let optVal1 = self.pid {
        writer.writeU8(1)
        writer.writeI32(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.notifications {
        writer.writeU8(1)
        writer.writeU32(UInt32(optVal3.count))
        for elem3O in optVal3 {
          writer.writeString(elem3O)
        }
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.event = decoded0
      let decoded1: Int32?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readI32()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.pid = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.bundleID = decoded2
      let decoded3: [String]?
      if try reader.readOptionPresent() {
        let arrCount3O = try reader.readCount(minElementBytes: 1)
        var arrBuf3O: [String] = []
        arrBuf3O.reserveCapacity(arrCount3O)
        for _ in 0..<arrCount3O {
          let arrItem3O = try reader.readString()
          arrBuf3O.append(arrItem3O)
        }
        let optVal3 = arrBuf3O
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.notifications = decoded3
    }
  }

  /// One key chord synthesized by host.app post_keys.
  struct KeyChord: Sendable, Equatable, ProtocolV1BinaryCodable {
    var keyCode: UInt16
    var modifiers: [ProtocolV1.KeyModifier]

    init(keyCode: UInt16, modifiers: [ProtocolV1.KeyModifier]) {
      self.keyCode = keyCode
      self.modifiers = modifiers
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU16(self.keyCode)
      writer.writeU32(UInt32(self.modifiers.count))
      for elem1 in self.modifiers {
        elem1.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU16()
      self.keyCode = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [ProtocolV1.KeyModifier] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try ProtocolV1.KeyModifier(binaryReader: &reader)
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.modifiers = decoded1
    }
  }

  /// Focused application geometry supplied on core-command performs.
  struct PerformContext: Sendable, Equatable, ProtocolV1BinaryCodable {
    var bundleID: String
    var pid: Int32
    var frontWindowFrame: ProtocolV1.Rect? = nil

    init(bundleID: String, pid: Int32, frontWindowFrame: ProtocolV1.Rect? = nil) {
      self.bundleID = bundleID
      self.pid = pid
      self.frontWindowFrame = frontWindowFrame
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.bundleID)
      writer.writeI32(self.pid)
      if let optVal2 = self.frontWindowFrame {
        writer.writeU8(1)
        optVal2.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.bundleID = decoded0
      let decoded1 = try reader.readI32()
      self.pid = decoded1
      let decoded2: ProtocolV1.Rect?
      if try reader.readOptionPresent() {
        let optVal2 = try ProtocolV1.Rect(binaryReader: &reader)
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.frontWindowFrame = decoded2
    }
  }

  /// Binary payload carried by FrameKind::Call.
  struct CallPayload: Sendable, Equatable, ProtocolV1BinaryCodable {
    var deadlineMs: UInt64? = nil
    var trace: String? = nil
    var params: Data

    init(deadlineMs: UInt64? = nil, trace: String? = nil, params: Data) {
      self.deadlineMs = deadlineMs
      self.trace = trace
      self.params = params
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.deadlineMs {
        writer.writeU8(1)
        writer.writeU64(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.trace {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      writer.writeBytes(self.params)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: UInt64?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readU64()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.deadlineMs = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.trace = decoded1
      let decoded2 = try reader.readBytes()
      self.params = decoded2
    }
  }

  /// Binary payload carried by FrameKind::ReplyError.
  struct ReplyErrorPayload: Sendable, Equatable, ProtocolV1BinaryCodable {
    var message: String

    init(message: String) {
      self.message = message
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.message)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.message = decoded0
    }
  }

  /// Direct zero-AST typed payload for FrameKind::StateSet.
  enum StateSetPayload: Sendable, Equatable, ProtocolV1BinaryCodable {
    case catalog(source: String, items: [ProtocolV1.Item])
    case status(segments: [String: ProtocolV1.StatusValue])
    case timers(registrations: [String: ProtocolV1.TimerSpec])
    case raw(key: String, value: ProtocolV1Value)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .catalog(let source, let items):
        writer.writeU8(0)
        writer.writeString(source)
        writer.writeU32(UInt32(items.count))
        for elemV0F1 in items {
          elemV0F1.writeBinary(to: &writer)
        }
      case .status(let segments):
        writer.writeU8(1)
        writer.writeU32(UInt32(segments.count))
        for mapKeyV1F0 in segments.keys.sorted() {
          writer.writeString(mapKeyV1F0)
          segments[mapKeyV1F0]!.writeBinary(to: &writer)
        }
      case .timers(let registrations):
        writer.writeU8(2)
        writer.writeU32(UInt32(registrations.count))
        for mapKeyV2F0 in registrations.keys.sorted() {
          writer.writeString(mapKeyV2F0)
          registrations[mapKeyV2F0]!.writeBinary(to: &writer)
        }
      case .raw(let key, let value):
        writer.writeU8(3)
        writer.writeString(key)
        value.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readString()
        let arrCountV0F1 = try reader.readCount(minElementBytes: 1)
        var arrBufV0F1: [ProtocolV1.Item] = []
        arrBufV0F1.reserveCapacity(arrCountV0F1)
        for _ in 0..<arrCountV0F1 {
          let arrItemV0F1 = try ProtocolV1.Item(binaryReader: &reader)
          arrBufV0F1.append(arrItemV0F1)
        }
        let valV0F1 = arrBufV0F1
        self = .catalog(source: valV0F0, items: valV0F1)
      case 1:
        let mapCountV1F0 = try reader.readCount(minElementBytes: 4)
        var mapBufV1F0: [String: ProtocolV1.StatusValue] = [:]
        mapBufV1F0.reserveCapacity(mapCountV1F0)
        for _ in 0..<mapCountV1F0 {
          let mapKeyV1F0 = try reader.readString()
          let mapValV1F0 = try ProtocolV1.StatusValue(binaryReader: &reader)
          guard mapBufV1F0.updateValue(mapValV1F0, forKey: mapKeyV1F0) == nil else {
            throw ProtocolV1BinaryError.duplicateMapKey(mapKeyV1F0)
          }
        }
        let valV1F0 = mapBufV1F0
        self = .status(segments: valV1F0)
      case 2:
        let mapCountV2F0 = try reader.readCount(minElementBytes: 4)
        var mapBufV2F0: [String: ProtocolV1.TimerSpec] = [:]
        mapBufV2F0.reserveCapacity(mapCountV2F0)
        for _ in 0..<mapCountV2F0 {
          let mapKeyV2F0 = try reader.readString()
          let mapValV2F0 = try ProtocolV1.TimerSpec(binaryReader: &reader)
          guard mapBufV2F0.updateValue(mapValV2F0, forKey: mapKeyV2F0) == nil else {
            throw ProtocolV1BinaryError.duplicateMapKey(mapKeyV2F0)
          }
        }
        let valV2F0 = mapBufV2F0
        self = .timers(registrations: valV2F0)
      case 3:
        let valV3F0 = try reader.readString()
        let valV3F1 = try ProtocolV1Value(binaryReader: &reader)
        self = .raw(key: valV3F0, value: valV3F1)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Direct zero-AST typed payload for FrameKind::StatePatch.
  struct StatePatchPayload: Sendable, Equatable, ProtocolV1BinaryCodable {
    var source: String
    var upsert: [ProtocolV1.Item]
    var remove: [String]

    init(source: String, upsert: [ProtocolV1.Item], remove: [String]) {
      self.source = source
      self.upsert = upsert
      self.remove = remove
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.source)
      writer.writeU32(UInt32(self.upsert.count))
      for elem1 in self.upsert {
        elem1.writeBinary(to: &writer)
      }
      writer.writeU32(UInt32(self.remove.count))
      for elem2 in self.remove {
        writer.writeString(elem2)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.source = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [ProtocolV1.Item] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try ProtocolV1.Item(binaryReader: &reader)
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.upsert = decoded1
      let arrCount2 = try reader.readCount(minElementBytes: 1)
      var arrBuf2: [String] = []
      arrBuf2.reserveCapacity(arrCount2)
      for _ in 0..<arrCount2 {
        let arrItem2 = try reader.readString()
        arrBuf2.append(arrItem2)
      }
      let decoded2 = arrBuf2
      self.remove = decoded2
    }
  }

  /// Binary payload for FrameKind::Sub.
  struct SubPayload: Sendable, Equatable, ProtocolV1BinaryCodable {
    var rules: [ProtocolV1.EventRule]

    init(rules: [ProtocolV1.EventRule]) {
      self.rules = rules
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.rules.count))
      for elem0 in self.rules {
        elem0.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.EventRule] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.EventRule(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.rules = decoded0
    }
  }

  /// Binary payload for FrameKind::Event.
  struct EventPayload: Sendable, Equatable, ProtocolV1BinaryCodable {
    var name: String
    var payload: ProtocolV1Value

    init(name: String, payload: ProtocolV1Value) {
      self.name = name
      self.payload = payload
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.name)
      self.payload.writeBinary(to: &writer)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.name = decoded0
      let decoded1 = try ProtocolV1Value(binaryReader: &reader)
      self.payload = decoded1
    }
  }

  /// Binary payload for FrameKind::Log.
  struct LogPayload: Sendable, Equatable, ProtocolV1BinaryCodable {
    var level: ProtocolV1.LogLevel
    var msg: String
    var fields: [String: String]
    var trace: String? = nil

    init(
      level: ProtocolV1.LogLevel,
      msg: String,
      fields: [String: String],
      trace: String? = nil
    ) {
      self.level = level
      self.msg = msg
      self.fields = fields
      self.trace = trace
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      self.level.writeBinary(to: &writer)
      writer.writeString(self.msg)
      writer.writeU32(UInt32(self.fields.count))
      for mapKey2 in self.fields.keys.sorted() {
        writer.writeString(mapKey2)
        writer.writeString(self.fields[mapKey2]!)
      }
      if let optVal3 = self.trace {
        writer.writeU8(1)
        writer.writeString(optVal3)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try ProtocolV1.LogLevel(binaryReader: &reader)
      self.level = decoded0
      let decoded1 = try reader.readString()
      self.msg = decoded1
      let mapCount2 = try reader.readCount(minElementBytes: 4)
      var mapBuf2: [String: String] = [:]
      mapBuf2.reserveCapacity(mapCount2)
      for _ in 0..<mapCount2 {
        let mapKey2 = try reader.readString()
        let mapVal2 = try reader.readString()
        guard mapBuf2.updateValue(mapVal2, forKey: mapKey2) == nil else {
          throw ProtocolV1BinaryError.duplicateMapKey(mapKey2)
        }
      }
      let decoded2 = mapBuf2
      self.fields = decoded2
      let decoded3: String?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readString()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.trace = decoded3
    }
  }

  /// Generic acknowledgement payload.
  struct OkReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var ok: Bool

    init(ok: Bool) {
      self.ok = ok
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBool(self.ok)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBool()
      self.ok = decoded0
    }
  }

  /// Parameters for host->plugin plugin.mount.
  struct PluginMountParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var protocolVersion: UInt32
    var logLevel: ProtocolV1.LogLevel
    var config: [String: ProtocolV1Value]? = nil
    var snapshot: Data? = nil
    var hostContext: [String: ProtocolV1Value]? = nil

    init(
      protocolVersion: UInt32,
      logLevel: ProtocolV1.LogLevel,
      config: [String: ProtocolV1Value]? = nil,
      snapshot: Data? = nil,
      hostContext: [String: ProtocolV1Value]? = nil
    ) {
      self.protocolVersion = protocolVersion
      self.logLevel = logLevel
      self.config = config
      self.snapshot = snapshot
      self.hostContext = hostContext
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(self.protocolVersion)
      self.logLevel.writeBinary(to: &writer)
      if let optVal2 = self.config {
        writer.writeU8(1)
        writer.writeU32(UInt32(optVal2.count))
        for mapKey2O in optVal2.keys.sorted() {
          writer.writeString(mapKey2O)
          optVal2[mapKey2O]!.writeBinary(to: &writer)
        }
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.snapshot {
        writer.writeU8(1)
        writer.writeBytes(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.hostContext {
        writer.writeU8(1)
        writer.writeU32(UInt32(optVal4.count))
        for mapKey4O in optVal4.keys.sorted() {
          writer.writeString(mapKey4O)
          optVal4[mapKey4O]!.writeBinary(to: &writer)
        }
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU32()
      self.protocolVersion = decoded0
      let decoded1 = try ProtocolV1.LogLevel(binaryReader: &reader)
      self.logLevel = decoded1
      let decoded2: [String: ProtocolV1Value]?
      if try reader.readOptionPresent() {
        let mapCount2O = try reader.readCount(minElementBytes: 4)
        var mapBuf2O: [String: ProtocolV1Value] = [:]
        mapBuf2O.reserveCapacity(mapCount2O)
        for _ in 0..<mapCount2O {
          let mapKey2O = try reader.readString()
          let mapVal2O = try ProtocolV1Value(binaryReader: &reader)
          guard mapBuf2O.updateValue(mapVal2O, forKey: mapKey2O) == nil else {
            throw ProtocolV1BinaryError.duplicateMapKey(mapKey2O)
          }
        }
        let optVal2 = mapBuf2O
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.config = decoded2
      let decoded3: Data?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readBytes()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.snapshot = decoded3
      let decoded4: [String: ProtocolV1Value]?
      if try reader.readOptionPresent() {
        let mapCount4O = try reader.readCount(minElementBytes: 4)
        var mapBuf4O: [String: ProtocolV1Value] = [:]
        mapBuf4O.reserveCapacity(mapCount4O)
        for _ in 0..<mapCount4O {
          let mapKey4O = try reader.readString()
          let mapVal4O = try ProtocolV1Value(binaryReader: &reader)
          guard mapBuf4O.updateValue(mapVal4O, forKey: mapKey4O) == nil else {
            throw ProtocolV1BinaryError.duplicateMapKey(mapKey4O)
          }
        }
        let optVal4 = mapBuf4O
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.hostContext = decoded4
    }
  }

  /// Reply value for host->plugin plugin.mount.
  struct PluginMountReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var ok: Bool
    var protocolVersion: UInt32
    var pluginID: String

    init(ok: Bool, protocolVersion: UInt32, pluginID: String) {
      self.ok = ok
      self.protocolVersion = protocolVersion
      self.pluginID = pluginID
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBool(self.ok)
      writer.writeU32(self.protocolVersion)
      writer.writeString(self.pluginID)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBool()
      self.ok = decoded0
      let decoded1 = try reader.readU32()
      self.protocolVersion = decoded1
      let decoded2 = try reader.readString()
      self.pluginID = decoded2
    }
  }

  /// Empty parameters for host->plugin ping.
  struct PingParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    init() {}

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
    }
  }

  /// Reply value for host->plugin ping.
  struct PingReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var ok: Bool

    init(ok: Bool) {
      self.ok = ok
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBool(self.ok)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBool()
      self.ok = decoded0
    }
  }

  /// Parameters for host->plugin items.query (unifying evaluate and live search).
  struct ItemsQueryParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var source: String? = nil
    var query: String
    /// True when the user explicitly scoped to this source (@type or bound !bang); false on bare
    /// open or speculative preload.
    var scoped: Bool? = nil

    init(source: String? = nil, query: String, scoped: Bool? = nil) {
      self.source = source
      self.query = query
      self.scoped = scoped
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.source {
        writer.writeU8(1)
        writer.writeString(optVal0)
      } else {
        writer.writeU8(0)
      }
      writer.writeString(self.query)
      if let optVal2 = self.scoped {
        writer.writeU8(1)
        writer.writeBool(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: String?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readString()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.source = decoded0
      let decoded1 = try reader.readString()
      self.query = decoded1
      let decoded2: Bool?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readBool()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.scoped = decoded2
    }
  }

  /// Reply value for host->plugin items.query.
  struct ItemsQueryReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var items: [ProtocolV1.Item]

    init(items: [ProtocolV1.Item]) {
      self.items = items
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.items.count))
      for elem0 in self.items {
        elem0.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.Item] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.Item(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.items = decoded0
    }
  }

  /// Parameters for host->plugin hints.collect.
  struct HintsCollectParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var bundleID: String
    var pid: Int32
    var frontWindowFrame: ProtocolV1.Rect
    var displayScale: Double? = nil

    init(
      bundleID: String,
      pid: Int32,
      frontWindowFrame: ProtocolV1.Rect,
      displayScale: Double? = nil
    ) {
      self.bundleID = bundleID
      self.pid = pid
      self.frontWindowFrame = frontWindowFrame
      self.displayScale = displayScale
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.bundleID)
      writer.writeI32(self.pid)
      self.frontWindowFrame.writeBinary(to: &writer)
      if let optVal3 = self.displayScale {
        writer.writeU8(1)
        writer.writeF64(optVal3)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.bundleID = decoded0
      let decoded1 = try reader.readI32()
      self.pid = decoded1
      let decoded2 = try ProtocolV1.Rect(binaryReader: &reader)
      self.frontWindowFrame = decoded2
      let decoded3: Double?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readF64()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.displayScale = decoded3
    }
  }

  /// Reply value for host->plugin hints.collect.
  struct HintsCollectReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var targets: [ProtocolV1.HintTarget]
    var contextPID: Int32? = nil

    init(targets: [ProtocolV1.HintTarget], contextPID: Int32? = nil) {
      self.targets = targets
      self.contextPID = contextPID
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.targets.count))
      for elem0 in self.targets {
        elem0.writeBinary(to: &writer)
      }
      if let optVal1 = self.contextPID {
        writer.writeU8(1)
        writer.writeI32(optVal1)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HintTarget] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HintTarget(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.targets = decoded0
      let decoded1: Int32?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readI32()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.contextPID = decoded1
    }
  }

  /// Parameters for host->plugin hints.text_grid.
  struct HintsTextGridParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var bundleID: String
    var pid: Int32
    var frontWindowFrame: ProtocolV1.Rect
    var displayScale: Double? = nil

    init(
      bundleID: String,
      pid: Int32,
      frontWindowFrame: ProtocolV1.Rect,
      displayScale: Double? = nil
    ) {
      self.bundleID = bundleID
      self.pid = pid
      self.frontWindowFrame = frontWindowFrame
      self.displayScale = displayScale
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.bundleID)
      writer.writeI32(self.pid)
      self.frontWindowFrame.writeBinary(to: &writer)
      if let optVal3 = self.displayScale {
        writer.writeU8(1)
        writer.writeF64(optVal3)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.bundleID = decoded0
      let decoded1 = try reader.readI32()
      self.pid = decoded1
      let decoded2 = try ProtocolV1.Rect(binaryReader: &reader)
      self.frontWindowFrame = decoded2
      let decoded3: Double?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readF64()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.displayScale = decoded3
    }
  }

  /// Reply value for host->plugin hints.text_grid.
  struct HintsTextGridReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var columns: UInt32
    var rows: UInt32
    var lines: [ProtocolV1.TextGridLine]
    var cell: ProtocolV1.TextGridCell? = nil

    init(
      columns: UInt32,
      rows: UInt32,
      lines: [ProtocolV1.TextGridLine],
      cell: ProtocolV1.TextGridCell? = nil
    ) {
      self.columns = columns
      self.rows = rows
      self.lines = lines
      self.cell = cell
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(self.columns)
      writer.writeU32(self.rows)
      writer.writeU32(UInt32(self.lines.count))
      for elem2 in self.lines {
        elem2.writeBinary(to: &writer)
      }
      if let optVal3 = self.cell {
        writer.writeU8(1)
        optVal3.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU32()
      self.columns = decoded0
      let decoded1 = try reader.readU32()
      self.rows = decoded1
      let arrCount2 = try reader.readCount(minElementBytes: 1)
      var arrBuf2: [ProtocolV1.TextGridLine] = []
      arrBuf2.reserveCapacity(arrCount2)
      for _ in 0..<arrCount2 {
        let arrItem2 = try ProtocolV1.TextGridLine(binaryReader: &reader)
        arrBuf2.append(arrItem2)
      }
      let decoded2 = arrBuf2
      self.lines = decoded2
      let decoded3: ProtocolV1.TextGridCell?
      if try reader.readOptionPresent() {
        let optVal3 = try ProtocolV1.TextGridCell(binaryReader: &reader)
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.cell = decoded3
    }
  }

  /// Parameters for host->plugin hints.validate.
  struct HintsValidateParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var bundleID: String
    var pid: Int32
    var frontWindowFrame: ProtocolV1.Rect
    var targetID: String
    var displayScale: Double? = nil

    init(
      bundleID: String,
      pid: Int32,
      frontWindowFrame: ProtocolV1.Rect,
      targetID: String,
      displayScale: Double? = nil
    ) {
      self.bundleID = bundleID
      self.pid = pid
      self.frontWindowFrame = frontWindowFrame
      self.targetID = targetID
      self.displayScale = displayScale
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.bundleID)
      writer.writeI32(self.pid)
      self.frontWindowFrame.writeBinary(to: &writer)
      writer.writeString(self.targetID)
      if let optVal4 = self.displayScale {
        writer.writeU8(1)
        writer.writeF64(optVal4)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.bundleID = decoded0
      let decoded1 = try reader.readI32()
      self.pid = decoded1
      let decoded2 = try ProtocolV1.Rect(binaryReader: &reader)
      self.frontWindowFrame = decoded2
      let decoded3 = try reader.readString()
      self.targetID = decoded3
      let decoded4: Double?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readF64()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.displayScale = decoded4
    }
  }

  /// Reply value for host->plugin hints.validate.
  struct HintsValidateReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var valid: Bool
    var frame: ProtocolV1.Rect? = nil

    init(valid: Bool, frame: ProtocolV1.Rect? = nil) {
      self.valid = valid
      self.frame = frame
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBool(self.valid)
      if let optVal1 = self.frame {
        writer.writeU8(1)
        optVal1.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBool()
      self.valid = decoded0
      let decoded1: ProtocolV1.Rect?
      if try reader.readOptionPresent() {
        let optVal1 = try ProtocolV1.Rect(binaryReader: &reader)
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.frame = decoded1
    }
  }

  /// Parameters for host->plugin perform.
  enum PerformParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case resolve(
      item: ProtocolV1.Item,
      confirmed: Bool?,
      variant: ProtocolV1.SubmitVariant?,
      targetPID: Int32?
    )
    case command(
      command: String,
      subcommand: String,
      args: [String],
      context: ProtocolV1.PerformContext?,
      count: UInt32?,
      confirmed: Bool?,
      variant: ProtocolV1.SubmitVariant?,
      targetPID: Int32?
    )
    case navigate(url: String)
    case rowAction(action: String, item: ProtocolV1.Item)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .resolve(let item, let confirmed, let variant, let targetPID):
        writer.writeU8(0)
        item.writeBinary(to: &writer)
        if let optValV0F1 = confirmed {
          writer.writeU8(1)
          writer.writeBool(optValV0F1)
        } else {
          writer.writeU8(0)
        }
        if let optValV0F2 = variant {
          writer.writeU8(1)
          optValV0F2.writeBinary(to: &writer)
        } else {
          writer.writeU8(0)
        }
        if let optValV0F3 = targetPID {
          writer.writeU8(1)
          writer.writeI32(optValV0F3)
        } else {
          writer.writeU8(0)
        }
      case .command(
        let command,
        let subcommand,
        let args,
        let context,
        let count,
        let confirmed,
        let variant,
        let targetPID
      ):
        writer.writeU8(1)
        writer.writeString(command)
        writer.writeString(subcommand)
        writer.writeU32(UInt32(args.count))
        for elemV1F2 in args {
          writer.writeString(elemV1F2)
        }
        if let optValV1F3 = context {
          writer.writeU8(1)
          optValV1F3.writeBinary(to: &writer)
        } else {
          writer.writeU8(0)
        }
        if let optValV1F4 = count {
          writer.writeU8(1)
          writer.writeU32(optValV1F4)
        } else {
          writer.writeU8(0)
        }
        if let optValV1F5 = confirmed {
          writer.writeU8(1)
          writer.writeBool(optValV1F5)
        } else {
          writer.writeU8(0)
        }
        if let optValV1F6 = variant {
          writer.writeU8(1)
          optValV1F6.writeBinary(to: &writer)
        } else {
          writer.writeU8(0)
        }
        if let optValV1F7 = targetPID {
          writer.writeU8(1)
          writer.writeI32(optValV1F7)
        } else {
          writer.writeU8(0)
        }
      case .navigate(let url):
        writer.writeU8(2)
        writer.writeString(url)
      case .rowAction(let action, let item):
        writer.writeU8(3)
        writer.writeString(action)
        item.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try ProtocolV1.Item(binaryReader: &reader)
        let valV0F1: Bool?
        if try reader.readOptionPresent() {
          let optValV0F1 = try reader.readBool()
          valV0F1 = optValV0F1
        } else {
          valV0F1 = nil
        }
        let valV0F2: ProtocolV1.SubmitVariant?
        if try reader.readOptionPresent() {
          let optValV0F2 = try ProtocolV1.SubmitVariant(binaryReader: &reader)
          valV0F2 = optValV0F2
        } else {
          valV0F2 = nil
        }
        let valV0F3: Int32?
        if try reader.readOptionPresent() {
          let optValV0F3 = try reader.readI32()
          valV0F3 = optValV0F3
        } else {
          valV0F3 = nil
        }
        self = .resolve(item: valV0F0, confirmed: valV0F1, variant: valV0F2, targetPID: valV0F3)
      case 1:
        let valV1F0 = try reader.readString()
        let valV1F1 = try reader.readString()
        let arrCountV1F2 = try reader.readCount(minElementBytes: 1)
        var arrBufV1F2: [String] = []
        arrBufV1F2.reserveCapacity(arrCountV1F2)
        for _ in 0..<arrCountV1F2 {
          let arrItemV1F2 = try reader.readString()
          arrBufV1F2.append(arrItemV1F2)
        }
        let valV1F2 = arrBufV1F2
        let valV1F3: ProtocolV1.PerformContext?
        if try reader.readOptionPresent() {
          let optValV1F3 = try ProtocolV1.PerformContext(binaryReader: &reader)
          valV1F3 = optValV1F3
        } else {
          valV1F3 = nil
        }
        let valV1F4: UInt32?
        if try reader.readOptionPresent() {
          let optValV1F4 = try reader.readU32()
          valV1F4 = optValV1F4
        } else {
          valV1F4 = nil
        }
        let valV1F5: Bool?
        if try reader.readOptionPresent() {
          let optValV1F5 = try reader.readBool()
          valV1F5 = optValV1F5
        } else {
          valV1F5 = nil
        }
        let valV1F6: ProtocolV1.SubmitVariant?
        if try reader.readOptionPresent() {
          let optValV1F6 = try ProtocolV1.SubmitVariant(binaryReader: &reader)
          valV1F6 = optValV1F6
        } else {
          valV1F6 = nil
        }
        let valV1F7: Int32?
        if try reader.readOptionPresent() {
          let optValV1F7 = try reader.readI32()
          valV1F7 = optValV1F7
        } else {
          valV1F7 = nil
        }
        self = .command(
          command: valV1F0,
          subcommand: valV1F1,
          args: valV1F2,
          context: valV1F3,
          count: valV1F4,
          confirmed: valV1F5,
          variant: valV1F6,
          targetPID: valV1F7
        )
      case 2:
        let valV2F0 = try reader.readString()
        self = .navigate(url: valV2F0)
      case 3:
        let valV3F0 = try reader.readString()
        let valV3F1 = try ProtocolV1.Item(binaryReader: &reader)
        self = .rowAction(action: valV3F0, item: valV3F1)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Successful reply value for host->plugin perform.
  struct PerformReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var targetPID: Int32? = nil
    var navigationURL: String? = nil
    var message: String? = nil
    var alert: ProtocolV1.Alert? = nil

    init(
      targetPID: Int32? = nil,
      navigationURL: String? = nil,
      message: String? = nil,
      alert: ProtocolV1.Alert? = nil
    ) {
      self.targetPID = targetPID
      self.navigationURL = navigationURL
      self.message = message
      self.alert = alert
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.targetPID {
        writer.writeU8(1)
        writer.writeI32(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.navigationURL {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.message {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.alert {
        writer.writeU8(1)
        optVal3.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: Int32?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readI32()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.targetPID = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.navigationURL = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.message = decoded2
      let decoded3: ProtocolV1.Alert?
      if try reader.readOptionPresent() {
        let optVal3 = try ProtocolV1.Alert(binaryReader: &reader)
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.alert = decoded3
    }
  }

  /// Empty parameters for host->plugin plugin.snapshot.
  struct PluginSnapshotParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    init() {}

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
    }
  }

  /// Bounded opaque state exported before blue-green reload.
  struct PluginSnapshotReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var state: Data? = nil

    init(state: Data? = nil) {
      self.state = state
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.state {
        writer.writeU8(1)
        writer.writeBytes(optVal0)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: Data?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readBytes()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.state = decoded0
    }
  }

  /// One check entry returned by doctor.check.
  struct DoctorCheckEntry: Sendable, Equatable, ProtocolV1BinaryCodable {
    var name: String
    var status: ProtocolV1.DoctorStatus
    var detail: String? = nil

    init(name: String, status: ProtocolV1.DoctorStatus, detail: String? = nil) {
      self.name = name
      self.status = status
      self.detail = detail
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.name)
      self.status.writeBinary(to: &writer)
      if let optVal2 = self.detail {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.name = decoded0
      let decoded1 = try ProtocolV1.DoctorStatus(binaryReader: &reader)
      self.status = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.detail = decoded2
    }
  }

  /// Empty parameters for host->plugin doctor.check.
  struct DoctorCheckParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    init() {}

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
    }
  }

  /// Diagnostic summary returned by doctor.check.
  struct DoctorCheckReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var status: ProtocolV1.DoctorStatus
    var checks: [ProtocolV1.DoctorCheckEntry]

    init(status: ProtocolV1.DoctorStatus, checks: [ProtocolV1.DoctorCheckEntry]) {
      self.status = status
      self.checks = checks
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      self.status.writeBinary(to: &writer)
      writer.writeU32(UInt32(self.checks.count))
      for elem1 in self.checks {
        elem1.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try ProtocolV1.DoctorStatus(binaryReader: &reader)
      self.status = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [ProtocolV1.DoctorCheckEntry] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try ProtocolV1.DoctorCheckEntry(binaryReader: &reader)
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.checks = decoded1
    }
  }

  /// Security and deadline envelope propagated on host-mediated service.call RPCs.
  struct ServiceCallContext: Sendable, Equatable, ProtocolV1BinaryCodable {
    var origin: String
    var callChain: [String]
    var depth: UInt32
    var deadlineNs: UInt64
    var confirmedToken: String? = nil
    var taint: [String]

    init(
      origin: String,
      callChain: [String],
      depth: UInt32,
      deadlineNs: UInt64,
      confirmedToken: String? = nil,
      taint: [String]
    ) {
      self.origin = origin
      self.callChain = callChain
      self.depth = depth
      self.deadlineNs = deadlineNs
      self.confirmedToken = confirmedToken
      self.taint = taint
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.origin)
      writer.writeU32(UInt32(self.callChain.count))
      for elem1 in self.callChain {
        writer.writeString(elem1)
      }
      writer.writeU32(self.depth)
      writer.writeU64(self.deadlineNs)
      if let optVal4 = self.confirmedToken {
        writer.writeU8(1)
        writer.writeString(optVal4)
      } else {
        writer.writeU8(0)
      }
      writer.writeU32(UInt32(self.taint.count))
      for elem5 in self.taint {
        writer.writeString(elem5)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.origin = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [String] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try reader.readString()
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.callChain = decoded1
      let decoded2 = try reader.readU32()
      self.depth = decoded2
      let decoded3 = try reader.readU64()
      self.deadlineNs = decoded3
      let decoded4: String?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readString()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.confirmedToken = decoded4
      let arrCount5 = try reader.readCount(minElementBytes: 1)
      var arrBuf5: [String] = []
      arrBuf5.reserveCapacity(arrCount5)
      for _ in 0..<arrCount5 {
        let arrItem5 = try reader.readString()
        arrBuf5.append(arrItem5)
      }
      let decoded5 = arrBuf5
      self.taint = decoded5
    }
  }

  /// Parameters for host->plugin service.call.
  struct ServiceCallParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var service: String
    var method: String
    var payload: Data
    var context: ProtocolV1.ServiceCallContext

    init(
      service: String,
      method: String,
      payload: Data,
      context: ProtocolV1.ServiceCallContext
    ) {
      self.service = service
      self.method = method
      self.payload = payload
      self.context = context
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.service)
      writer.writeString(self.method)
      writer.writeBytes(self.payload)
      self.context.writeBinary(to: &writer)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.service = decoded0
      let decoded1 = try reader.readString()
      self.method = decoded1
      let decoded2 = try reader.readBytes()
      self.payload = decoded2
      let decoded3 = try ProtocolV1.ServiceCallContext(binaryReader: &reader)
      self.context = decoded3
    }
  }

  /// Opaque binary reply for service.call and host.service_call.
  struct ServiceCallReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var payload: Data

    init(payload: Data) {
      self.payload = payload
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBytes(self.payload)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBytes()
      self.payload = decoded0
    }
  }

  /// Parameters for plugin->host host.service_call.
  struct HostServiceCallParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var service: String
    var method: String
    var payload: Data
    var timeoutMs: UInt32? = nil

    init(service: String, method: String, payload: Data, timeoutMs: UInt32? = nil) {
      self.service = service
      self.method = method
      self.payload = payload
      self.timeoutMs = timeoutMs
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.service)
      writer.writeString(self.method)
      writer.writeBytes(self.payload)
      if let optVal3 = self.timeoutMs {
        writer.writeU8(1)
        writer.writeU32(optVal3)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.service = decoded0
      let decoded1 = try reader.readString()
      self.method = decoded1
      let decoded2 = try reader.readBytes()
      self.payload = decoded2
      let decoded3: UInt32?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readU32()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.timeoutMs = decoded3
    }
  }

  /// Parameters for plugin->host host.emit.
  struct HostEmitParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var event: String
    var payload: ProtocolV1Value

    init(event: String, payload: ProtocolV1Value) {
      self.event = event
      self.payload = payload
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.event)
      self.payload.writeBinary(to: &writer)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.event = decoded0
      let decoded1 = try ProtocolV1Value(binaryReader: &reader)
      self.payload = decoded1
    }
  }

  /// Parameters for plugin->host host.status_read.
  struct HostStatusReadParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var key: String

    init(key: String) {
      self.key = key
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.key)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.key = decoded0
    }
  }

  /// Reply value for plugin->host host.status_read.
  struct HostStatusReadReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var value: ProtocolV1.StatusValue? = nil

    init(value: ProtocolV1.StatusValue? = nil) {
      self.value = value
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.value {
        writer.writeU8(1)
        optVal0.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: ProtocolV1.StatusValue?
      if try reader.readOptionPresent() {
        let optVal0 = try ProtocolV1.StatusValue(binaryReader: &reader)
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.value = decoded0
    }
  }

  /// Parameters for plugin->host host.open (exactly one of url or bundle_id).
  struct HostOpenParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var url: String? = nil
    var bundleID: String? = nil
    var ifHandled: Bool? = nil

    init(url: String? = nil, bundleID: String? = nil, ifHandled: Bool? = nil) {
      self.url = url
      self.bundleID = bundleID
      self.ifHandled = ifHandled
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.url {
        writer.writeU8(1)
        writer.writeString(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.ifHandled {
        writer.writeU8(1)
        writer.writeBool(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: String?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readString()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.url = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.bundleID = decoded1
      let decoded2: Bool?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readBool()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.ifHandled = decoded2
    }
  }

  /// Reply value for plugin->host host.open.
  struct HostOpenReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var opened: Bool
    var bundleID: String? = nil

    init(opened: Bool, bundleID: String? = nil) {
      self.opened = opened
      self.bundleID = bundleID
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBool(self.opened)
      if let optVal1 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBool()
      self.opened = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.bundleID = decoded1
    }
  }

  /// Parameters for plugin->host host.fetch.
  struct HostFetchParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var url: String
    var timeoutMs: UInt32? = nil
    var maxBytes: UInt32? = nil
    var method: String? = nil
    var body: Data? = nil
    var contentType: String? = nil

    init(
      url: String,
      timeoutMs: UInt32? = nil,
      maxBytes: UInt32? = nil,
      method: String? = nil,
      body: Data? = nil,
      contentType: String? = nil
    ) {
      self.url = url
      self.timeoutMs = timeoutMs
      self.maxBytes = maxBytes
      self.method = method
      self.body = body
      self.contentType = contentType
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.url)
      if let optVal1 = self.timeoutMs {
        writer.writeU8(1)
        writer.writeU32(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.maxBytes {
        writer.writeU8(1)
        writer.writeU32(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.method {
        writer.writeU8(1)
        writer.writeString(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.body {
        writer.writeU8(1)
        writer.writeBytes(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.contentType {
        writer.writeU8(1)
        writer.writeString(optVal5)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.url = decoded0
      let decoded1: UInt32?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readU32()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.timeoutMs = decoded1
      let decoded2: UInt32?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readU32()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.maxBytes = decoded2
      let decoded3: String?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readString()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.method = decoded3
      let decoded4: Data?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readBytes()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.body = decoded4
      let decoded5: String?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readString()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.contentType = decoded5
    }
  }

  /// Reply value for plugin->host host.fetch.
  struct HostFetchReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var status: UInt16
    var body: Data
    var contentType: String? = nil

    init(status: UInt16, body: Data, contentType: String? = nil) {
      self.status = status
      self.body = body
      self.contentType = contentType
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU16(self.status)
      writer.writeBytes(self.body)
      if let optVal2 = self.contentType {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU16()
      self.status = decoded0
      let decoded1 = try reader.readBytes()
      self.body = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.contentType = decoded2
    }
  }

  /// Parameters for plugin->host host.app.
  enum HostAppParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case activate(pid: Int32, allWindows: Bool?, restoreMinimized: Bool?)
    case focused
    case postKeys(pid: Int32, keys: [ProtocolV1.KeyChord], intervalMs: UInt32?)
    case running(bundleIds: [String])
    case installed(bundleIds: [String])
    case launch(bundleID: String)
    case runningAll
    case hide(pid: Int32)
    case unhide(pid: Int32, allWindows: Bool?)
    case launchQuery(query: String)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .activate(let pid, let allWindows, let restoreMinimized):
        writer.writeU8(0)
        writer.writeI32(pid)
        if let optValV0F1 = allWindows {
          writer.writeU8(1)
          writer.writeBool(optValV0F1)
        } else {
          writer.writeU8(0)
        }
        if let optValV0F2 = restoreMinimized {
          writer.writeU8(1)
          writer.writeBool(optValV0F2)
        } else {
          writer.writeU8(0)
        }
      case .focused:
        writer.writeU8(1)
      case .postKeys(let pid, let keys, let intervalMs):
        writer.writeU8(2)
        writer.writeI32(pid)
        writer.writeU32(UInt32(keys.count))
        for elemV2F1 in keys {
          elemV2F1.writeBinary(to: &writer)
        }
        if let optValV2F2 = intervalMs {
          writer.writeU8(1)
          writer.writeU32(optValV2F2)
        } else {
          writer.writeU8(0)
        }
      case .running(let bundleIds):
        writer.writeU8(3)
        writer.writeU32(UInt32(bundleIds.count))
        for elemV3F0 in bundleIds {
          writer.writeString(elemV3F0)
        }
      case .installed(let bundleIds):
        writer.writeU8(4)
        writer.writeU32(UInt32(bundleIds.count))
        for elemV4F0 in bundleIds {
          writer.writeString(elemV4F0)
        }
      case .launch(let bundleID):
        writer.writeU8(5)
        writer.writeString(bundleID)
      case .runningAll:
        writer.writeU8(6)
      case .hide(let pid):
        writer.writeU8(7)
        writer.writeI32(pid)
      case .unhide(let pid, let allWindows):
        writer.writeU8(8)
        writer.writeI32(pid)
        if let optValV8F1 = allWindows {
          writer.writeU8(1)
          writer.writeBool(optValV8F1)
        } else {
          writer.writeU8(0)
        }
      case .launchQuery(let query):
        writer.writeU8(9)
        writer.writeString(query)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readI32()
        let valV0F1: Bool?
        if try reader.readOptionPresent() {
          let optValV0F1 = try reader.readBool()
          valV0F1 = optValV0F1
        } else {
          valV0F1 = nil
        }
        let valV0F2: Bool?
        if try reader.readOptionPresent() {
          let optValV0F2 = try reader.readBool()
          valV0F2 = optValV0F2
        } else {
          valV0F2 = nil
        }
        self = .activate(pid: valV0F0, allWindows: valV0F1, restoreMinimized: valV0F2)
      case 1:
        self = .focused
      case 2:
        let valV2F0 = try reader.readI32()
        let arrCountV2F1 = try reader.readCount(minElementBytes: 1)
        var arrBufV2F1: [ProtocolV1.KeyChord] = []
        arrBufV2F1.reserveCapacity(arrCountV2F1)
        for _ in 0..<arrCountV2F1 {
          let arrItemV2F1 = try ProtocolV1.KeyChord(binaryReader: &reader)
          arrBufV2F1.append(arrItemV2F1)
        }
        let valV2F1 = arrBufV2F1
        let valV2F2: UInt32?
        if try reader.readOptionPresent() {
          let optValV2F2 = try reader.readU32()
          valV2F2 = optValV2F2
        } else {
          valV2F2 = nil
        }
        self = .postKeys(pid: valV2F0, keys: valV2F1, intervalMs: valV2F2)
      case 3:
        let arrCountV3F0 = try reader.readCount(minElementBytes: 1)
        var arrBufV3F0: [String] = []
        arrBufV3F0.reserveCapacity(arrCountV3F0)
        for _ in 0..<arrCountV3F0 {
          let arrItemV3F0 = try reader.readString()
          arrBufV3F0.append(arrItemV3F0)
        }
        let valV3F0 = arrBufV3F0
        self = .running(bundleIds: valV3F0)
      case 4:
        let arrCountV4F0 = try reader.readCount(minElementBytes: 1)
        var arrBufV4F0: [String] = []
        arrBufV4F0.reserveCapacity(arrCountV4F0)
        for _ in 0..<arrCountV4F0 {
          let arrItemV4F0 = try reader.readString()
          arrBufV4F0.append(arrItemV4F0)
        }
        let valV4F0 = arrBufV4F0
        self = .installed(bundleIds: valV4F0)
      case 5:
        let valV5F0 = try reader.readString()
        self = .launch(bundleID: valV5F0)
      case 6:
        self = .runningAll
      case 7:
        let valV7F0 = try reader.readI32()
        self = .hide(pid: valV7F0)
      case 8:
        let valV8F0 = try reader.readI32()
        let valV8F1: Bool?
        if try reader.readOptionPresent() {
          let optValV8F1 = try reader.readBool()
          valV8F1 = optValV8F1
        } else {
          valV8F1 = nil
        }
        self = .unhide(pid: valV8F0, allWindows: valV8F1)
      case 9:
        let valV9F0 = try reader.readString()
        self = .launchQuery(query: valV9F0)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// One running macOS application snapshot returned by host.app op='running_all'.
  struct HostRunningAppEntry: Sendable, Equatable, ProtocolV1BinaryCodable {
    var pid: Int32
    var bundleID: String? = nil
    var localizedName: String? = nil
    var isHidden: Bool

    init(
      pid: Int32,
      bundleID: String? = nil,
      localizedName: String? = nil,
      isHidden: Bool
    ) {
      self.pid = pid
      self.bundleID = bundleID
      self.localizedName = localizedName
      self.isHidden = isHidden
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeI32(self.pid)
      if let optVal1 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.localizedName {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
      writer.writeBool(self.isHidden)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readI32()
      self.pid = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.bundleID = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.localizedName = decoded2
      let decoded3 = try reader.readBool()
      self.isHidden = decoded3
    }
  }

  /// Reply value for host.app op='running_all'.
  struct HostAppRunningAllReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var flashPID: Int32
    var frontmostPID: Int32? = nil
    var apps: [ProtocolV1.HostRunningAppEntry]

    init(
      flashPID: Int32,
      frontmostPID: Int32? = nil,
      apps: [ProtocolV1.HostRunningAppEntry]
    ) {
      self.flashPID = flashPID
      self.frontmostPID = frontmostPID
      self.apps = apps
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeI32(self.flashPID)
      if let optVal1 = self.frontmostPID {
        writer.writeU8(1)
        writer.writeI32(optVal1)
      } else {
        writer.writeU8(0)
      }
      writer.writeU32(UInt32(self.apps.count))
      for elem2 in self.apps {
        elem2.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readI32()
      self.flashPID = decoded0
      let decoded1: Int32?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readI32()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.frontmostPID = decoded1
      let arrCount2 = try reader.readCount(minElementBytes: 1)
      var arrBuf2: [ProtocolV1.HostRunningAppEntry] = []
      arrBuf2.reserveCapacity(arrCount2)
      for _ in 0..<arrCount2 {
        let arrItem2 = try ProtocolV1.HostRunningAppEntry(binaryReader: &reader)
        arrBuf2.append(arrItem2)
      }
      let decoded2 = arrBuf2
      self.apps = decoded2
    }
  }

  /// Reply value for host.app op='focused'.
  struct HostAppFocusedReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var pid: Int32? = nil
    var bundleID: String? = nil
    var windowID: UInt32? = nil
    var frontWindowFrame: ProtocolV1.Rect? = nil

    init(
      pid: Int32? = nil,
      bundleID: String? = nil,
      windowID: UInt32? = nil,
      frontWindowFrame: ProtocolV1.Rect? = nil
    ) {
      self.pid = pid
      self.bundleID = bundleID
      self.windowID = windowID
      self.frontWindowFrame = frontWindowFrame
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.pid {
        writer.writeU8(1)
        writer.writeI32(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.windowID {
        writer.writeU8(1)
        writer.writeU32(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.frontWindowFrame {
        writer.writeU8(1)
        optVal3.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: Int32?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readI32()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.pid = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.bundleID = decoded1
      let decoded2: UInt32?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readU32()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.windowID = decoded2
      let decoded3: ProtocolV1.Rect?
      if try reader.readOptionPresent() {
        let optVal3 = try ProtocolV1.Rect(binaryReader: &reader)
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.frontWindowFrame = decoded3
    }
  }

  /// Reply value for host.app op='running' and op='launch'.
  struct HostAppLookupReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var pid: Int32? = nil
    var bundleID: String? = nil
    var active: Bool? = nil

    init(pid: Int32? = nil, bundleID: String? = nil, active: Bool? = nil) {
      self.pid = pid
      self.bundleID = bundleID
      self.active = active
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.pid {
        writer.writeU8(1)
        writer.writeI32(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.active {
        writer.writeU8(1)
        writer.writeBool(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: Int32?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readI32()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.pid = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.bundleID = decoded1
      let decoded2: Bool?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readBool()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.active = decoded2
    }
  }

  /// Reply value for host.app op='installed'.
  struct HostAppInstalledReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var bundleID: String? = nil
    var path: String? = nil

    init(bundleID: String? = nil, path: String? = nil) {
      self.bundleID = bundleID
      self.path = path
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.path {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: String?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readString()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.bundleID = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.path = decoded1
    }
  }

  /// Parameters for plugin->host host.input.
  enum HostInputParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case borrowPasteAndSubmit(
      pid: Int32,
      bundleID: String,
      text: String,
      newChatMenuTitles: [String]?,
      submit: Bool,
      enterInsert: Bool?
    )

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .borrowPasteAndSubmit(
        let pid,
        let bundleID,
        let text,
        let newChatMenuTitles,
        let submit,
        let enterInsert
      ):
        writer.writeU8(0)
        writer.writeI32(pid)
        writer.writeString(bundleID)
        writer.writeString(text)
        if let optValV0F3 = newChatMenuTitles {
          writer.writeU8(1)
          writer.writeU32(UInt32(optValV0F3.count))
          for elemV0F3O in optValV0F3 {
            writer.writeString(elemV0F3O)
          }
        } else {
          writer.writeU8(0)
        }
        writer.writeBool(submit)
        if let optValV0F5 = enterInsert {
          writer.writeU8(1)
          writer.writeBool(optValV0F5)
        } else {
          writer.writeU8(0)
        }
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readI32()
        let valV0F1 = try reader.readString()
        let valV0F2 = try reader.readString()
        let valV0F3: [String]?
        if try reader.readOptionPresent() {
          let arrCountV0F3O = try reader.readCount(minElementBytes: 1)
          var arrBufV0F3O: [String] = []
          arrBufV0F3O.reserveCapacity(arrCountV0F3O)
          for _ in 0..<arrCountV0F3O {
            let arrItemV0F3O = try reader.readString()
            arrBufV0F3O.append(arrItemV0F3O)
          }
          let optValV0F3 = arrBufV0F3O
          valV0F3 = optValV0F3
        } else {
          valV0F3 = nil
        }
        let valV0F4 = try reader.readBool()
        let valV0F5: Bool?
        if try reader.readOptionPresent() {
          let optValV0F5 = try reader.readBool()
          valV0F5 = optValV0F5
        } else {
          valV0F5 = nil
        }
        self = .borrowPasteAndSubmit(
          pid: valV0F0,
          bundleID: valV0F1,
          text: valV0F2,
          newChatMenuTitles: valV0F3,
          submit: valV0F4,
          enterInsert: valV0F5
        )
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Parameters for plugin->host host.ax.
  enum HostAxParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case snapshot(
      root: ProtocolV1.AxSnapshotRoot,
      pid: Int32?,
      follow: [String]?,
      collect: [String]?,
      pruneRoles: [String]?,
      maxNodes: UInt32?
    )
    case perform(handle: UInt64, action: String?)
    case set(handle: UInt64, attribute: String, value: Bool)
    case selectChild(parent: UInt64, child: UInt64)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .snapshot(let root, let pid, let follow, let collect, let pruneRoles, let maxNodes):
        writer.writeU8(0)
        root.writeBinary(to: &writer)
        if let optValV0F1 = pid {
          writer.writeU8(1)
          writer.writeI32(optValV0F1)
        } else {
          writer.writeU8(0)
        }
        if let optValV0F2 = follow {
          writer.writeU8(1)
          writer.writeU32(UInt32(optValV0F2.count))
          for elemV0F2O in optValV0F2 {
            writer.writeString(elemV0F2O)
          }
        } else {
          writer.writeU8(0)
        }
        if let optValV0F3 = collect {
          writer.writeU8(1)
          writer.writeU32(UInt32(optValV0F3.count))
          for elemV0F3O in optValV0F3 {
            writer.writeString(elemV0F3O)
          }
        } else {
          writer.writeU8(0)
        }
        if let optValV0F4 = pruneRoles {
          writer.writeU8(1)
          writer.writeU32(UInt32(optValV0F4.count))
          for elemV0F4O in optValV0F4 {
            writer.writeString(elemV0F4O)
          }
        } else {
          writer.writeU8(0)
        }
        if let optValV0F5 = maxNodes {
          writer.writeU8(1)
          writer.writeU32(optValV0F5)
        } else {
          writer.writeU8(0)
        }
      case .perform(let handle, let action):
        writer.writeU8(1)
        writer.writeU64(handle)
        if let optValV1F1 = action {
          writer.writeU8(1)
          writer.writeString(optValV1F1)
        } else {
          writer.writeU8(0)
        }
      case .set(let handle, let attribute, let value):
        writer.writeU8(2)
        writer.writeU64(handle)
        writer.writeString(attribute)
        writer.writeBool(value)
      case .selectChild(let parent, let child):
        writer.writeU8(3)
        writer.writeU64(parent)
        writer.writeU64(child)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try ProtocolV1.AxSnapshotRoot(binaryReader: &reader)
        let valV0F1: Int32?
        if try reader.readOptionPresent() {
          let optValV0F1 = try reader.readI32()
          valV0F1 = optValV0F1
        } else {
          valV0F1 = nil
        }
        let valV0F2: [String]?
        if try reader.readOptionPresent() {
          let arrCountV0F2O = try reader.readCount(minElementBytes: 1)
          var arrBufV0F2O: [String] = []
          arrBufV0F2O.reserveCapacity(arrCountV0F2O)
          for _ in 0..<arrCountV0F2O {
            let arrItemV0F2O = try reader.readString()
            arrBufV0F2O.append(arrItemV0F2O)
          }
          let optValV0F2 = arrBufV0F2O
          valV0F2 = optValV0F2
        } else {
          valV0F2 = nil
        }
        let valV0F3: [String]?
        if try reader.readOptionPresent() {
          let arrCountV0F3O = try reader.readCount(minElementBytes: 1)
          var arrBufV0F3O: [String] = []
          arrBufV0F3O.reserveCapacity(arrCountV0F3O)
          for _ in 0..<arrCountV0F3O {
            let arrItemV0F3O = try reader.readString()
            arrBufV0F3O.append(arrItemV0F3O)
          }
          let optValV0F3 = arrBufV0F3O
          valV0F3 = optValV0F3
        } else {
          valV0F3 = nil
        }
        let valV0F4: [String]?
        if try reader.readOptionPresent() {
          let arrCountV0F4O = try reader.readCount(minElementBytes: 1)
          var arrBufV0F4O: [String] = []
          arrBufV0F4O.reserveCapacity(arrCountV0F4O)
          for _ in 0..<arrCountV0F4O {
            let arrItemV0F4O = try reader.readString()
            arrBufV0F4O.append(arrItemV0F4O)
          }
          let optValV0F4 = arrBufV0F4O
          valV0F4 = optValV0F4
        } else {
          valV0F4 = nil
        }
        let valV0F5: UInt32?
        if try reader.readOptionPresent() {
          let optValV0F5 = try reader.readU32()
          valV0F5 = optValV0F5
        } else {
          valV0F5 = nil
        }
        self = .snapshot(
          root: valV0F0,
          pid: valV0F1,
          follow: valV0F2,
          collect: valV0F3,
          pruneRoles: valV0F4,
          maxNodes: valV0F5
        )
      case 1:
        let valV1F0 = try reader.readU64()
        let valV1F1: String?
        if try reader.readOptionPresent() {
          let optValV1F1 = try reader.readString()
          valV1F1 = optValV1F1
        } else {
          valV1F1 = nil
        }
        self = .perform(handle: valV1F0, action: valV1F1)
      case 2:
        let valV2F0 = try reader.readU64()
        let valV2F1 = try reader.readString()
        let valV2F2 = try reader.readBool()
        self = .set(handle: valV2F0, attribute: valV2F1, value: valV2F2)
      case 3:
        let valV3F0 = try reader.readU64()
        let valV3F1 = try reader.readU64()
        self = .selectChild(parent: valV3F0, child: valV3F1)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Columnar reply for host.ax op='snapshot'. All column arrays share equal length N; parents[i]
  /// is -1 for roots or a parent index in 0..<N.
  struct AxColumnarSnapshot: Sendable, Equatable, ProtocolV1BinaryCodable {
    var pid: Int32? = nil
    var handles: [UInt64]
    var roles: [String]
    var titles: [String?]
    var frames: [ProtocolV1.Rect?]
    var parents: [Int32]
    var enabled: [Bool?]
    var extra: [String: [ProtocolV1Value?]]? = nil

    init(
      pid: Int32? = nil,
      handles: [UInt64],
      roles: [String],
      titles: [String?],
      frames: [ProtocolV1.Rect?],
      parents: [Int32],
      enabled: [Bool?],
      extra: [String: [ProtocolV1Value?]]? = nil
    ) {
      self.pid = pid
      self.handles = handles
      self.roles = roles
      self.titles = titles
      self.frames = frames
      self.parents = parents
      self.enabled = enabled
      self.extra = extra
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.pid {
        writer.writeU8(1)
        writer.writeI32(optVal0)
      } else {
        writer.writeU8(0)
      }
      writer.writeU32(UInt32(self.handles.count))
      for elem1 in self.handles {
        writer.writeU64(elem1)
      }
      writer.writeU32(UInt32(self.roles.count))
      for elem2 in self.roles {
        writer.writeString(elem2)
      }
      writer.writeU32(UInt32(self.titles.count))
      for elem3 in self.titles {
        if let optVal3A = elem3 {
          writer.writeU8(1)
          writer.writeString(optVal3A)
        } else {
          writer.writeU8(0)
        }
      }
      writer.writeU32(UInt32(self.frames.count))
      for elem4 in self.frames {
        if let optVal4A = elem4 {
          writer.writeU8(1)
          optVal4A.writeBinary(to: &writer)
        } else {
          writer.writeU8(0)
        }
      }
      writer.writeU32(UInt32(self.parents.count))
      for elem5 in self.parents {
        writer.writeI32(elem5)
      }
      writer.writeU32(UInt32(self.enabled.count))
      for elem6 in self.enabled {
        if let optVal6A = elem6 {
          writer.writeU8(1)
          writer.writeBool(optVal6A)
        } else {
          writer.writeU8(0)
        }
      }
      if let optVal7 = self.extra {
        writer.writeU8(1)
        writer.writeU32(UInt32(optVal7.count))
        for mapKey7O in optVal7.keys.sorted() {
          writer.writeString(mapKey7O)
          writer.writeU32(UInt32(optVal7[mapKey7O]!.count))
          for elem7OM in optVal7[mapKey7O]! {
            if let optVal7OMA = elem7OM {
              writer.writeU8(1)
              optVal7OMA.writeBinary(to: &writer)
            } else {
              writer.writeU8(0)
            }
          }
        }
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: Int32?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readI32()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.pid = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [UInt64] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try reader.readU64()
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.handles = decoded1
      let arrCount2 = try reader.readCount(minElementBytes: 1)
      var arrBuf2: [String] = []
      arrBuf2.reserveCapacity(arrCount2)
      for _ in 0..<arrCount2 {
        let arrItem2 = try reader.readString()
        arrBuf2.append(arrItem2)
      }
      let decoded2 = arrBuf2
      self.roles = decoded2
      let arrCount3 = try reader.readCount(minElementBytes: 1)
      var arrBuf3: [String?] = []
      arrBuf3.reserveCapacity(arrCount3)
      for _ in 0..<arrCount3 {
        let arrItem3: String?
        if try reader.readOptionPresent() {
          let optVal3A = try reader.readString()
          arrItem3 = optVal3A
        } else {
          arrItem3 = nil
        }
        arrBuf3.append(arrItem3)
      }
      let decoded3 = arrBuf3
      self.titles = decoded3
      let arrCount4 = try reader.readCount(minElementBytes: 1)
      var arrBuf4: [ProtocolV1.Rect?] = []
      arrBuf4.reserveCapacity(arrCount4)
      for _ in 0..<arrCount4 {
        let arrItem4: ProtocolV1.Rect?
        if try reader.readOptionPresent() {
          let optVal4A = try ProtocolV1.Rect(binaryReader: &reader)
          arrItem4 = optVal4A
        } else {
          arrItem4 = nil
        }
        arrBuf4.append(arrItem4)
      }
      let decoded4 = arrBuf4
      self.frames = decoded4
      let arrCount5 = try reader.readCount(minElementBytes: 1)
      var arrBuf5: [Int32] = []
      arrBuf5.reserveCapacity(arrCount5)
      for _ in 0..<arrCount5 {
        let arrItem5 = try reader.readI32()
        arrBuf5.append(arrItem5)
      }
      let decoded5 = arrBuf5
      self.parents = decoded5
      let arrCount6 = try reader.readCount(minElementBytes: 1)
      var arrBuf6: [Bool?] = []
      arrBuf6.reserveCapacity(arrCount6)
      for _ in 0..<arrCount6 {
        let arrItem6: Bool?
        if try reader.readOptionPresent() {
          let optVal6A = try reader.readBool()
          arrItem6 = optVal6A
        } else {
          arrItem6 = nil
        }
        arrBuf6.append(arrItem6)
      }
      let decoded6 = arrBuf6
      self.enabled = decoded6
      let decoded7: [String: [ProtocolV1Value?]]?
      if try reader.readOptionPresent() {
        let mapCount7O = try reader.readCount(minElementBytes: 4)
        var mapBuf7O: [String: [ProtocolV1Value?]] = [:]
        mapBuf7O.reserveCapacity(mapCount7O)
        for _ in 0..<mapCount7O {
          let mapKey7O = try reader.readString()
          let arrCount7OM = try reader.readCount(minElementBytes: 1)
          var arrBuf7OM: [ProtocolV1Value?] = []
          arrBuf7OM.reserveCapacity(arrCount7OM)
          for _ in 0..<arrCount7OM {
            let arrItem7OM: ProtocolV1Value?
            if try reader.readOptionPresent() {
              let optVal7OMA = try ProtocolV1Value(binaryReader: &reader)
              arrItem7OM = optVal7OMA
            } else {
              arrItem7OM = nil
            }
            arrBuf7OM.append(arrItem7OM)
          }
          let mapVal7O = arrBuf7OM
          guard mapBuf7O.updateValue(mapVal7O, forKey: mapKey7O) == nil else {
            throw ProtocolV1BinaryError.duplicateMapKey(mapKey7O)
          }
        }
        let optVal7 = mapBuf7O
        decoded7 = optVal7
      } else {
        decoded7 = nil
      }
      self.extra = decoded7
    }
  }

  /// Parameters for plugin->host host.ae (typed Apple Events operations).
  enum HostAeParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case browserTabs(bundleID: String, timeoutMs: UInt32?)
    case browserSelect(
      bundleID: String,
      url: String?,
      title: String?,
      window: UInt32?,
      tab: UInt32?,
      timeoutMs: UInt32?
    )
    case browserTabIndex(bundleID: String, index: UInt32, timeoutMs: UInt32?)
    case browserTabMove(bundleID: String, forward: Bool, timeoutMs: UInt32?)
    case shortcutsList(timeoutMs: UInt32?)
    case shortcutRun(name: String, timeoutMs: UInt32?)
    case chatSubmit(bundleID: String, timeoutMs: UInt32?)
    case mediaNowPlaying(bundleID: String, artist: Bool, timeoutMs: UInt32?)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .browserTabs(let bundleID, let timeoutMs):
        writer.writeU8(0)
        writer.writeString(bundleID)
        if let optValV0F1 = timeoutMs {
          writer.writeU8(1)
          writer.writeU32(optValV0F1)
        } else {
          writer.writeU8(0)
        }
      case .browserSelect(let bundleID, let url, let title, let window, let tab, let timeoutMs):
        writer.writeU8(1)
        writer.writeString(bundleID)
        if let optValV1F1 = url {
          writer.writeU8(1)
          writer.writeString(optValV1F1)
        } else {
          writer.writeU8(0)
        }
        if let optValV1F2 = title {
          writer.writeU8(1)
          writer.writeString(optValV1F2)
        } else {
          writer.writeU8(0)
        }
        if let optValV1F3 = window {
          writer.writeU8(1)
          writer.writeU32(optValV1F3)
        } else {
          writer.writeU8(0)
        }
        if let optValV1F4 = tab {
          writer.writeU8(1)
          writer.writeU32(optValV1F4)
        } else {
          writer.writeU8(0)
        }
        if let optValV1F5 = timeoutMs {
          writer.writeU8(1)
          writer.writeU32(optValV1F5)
        } else {
          writer.writeU8(0)
        }
      case .browserTabIndex(let bundleID, let index, let timeoutMs):
        writer.writeU8(2)
        writer.writeString(bundleID)
        writer.writeU32(index)
        if let optValV2F2 = timeoutMs {
          writer.writeU8(1)
          writer.writeU32(optValV2F2)
        } else {
          writer.writeU8(0)
        }
      case .browserTabMove(let bundleID, let forward, let timeoutMs):
        writer.writeU8(3)
        writer.writeString(bundleID)
        writer.writeBool(forward)
        if let optValV3F2 = timeoutMs {
          writer.writeU8(1)
          writer.writeU32(optValV3F2)
        } else {
          writer.writeU8(0)
        }
      case .shortcutsList(let timeoutMs):
        writer.writeU8(4)
        if let optValV4F0 = timeoutMs {
          writer.writeU8(1)
          writer.writeU32(optValV4F0)
        } else {
          writer.writeU8(0)
        }
      case .shortcutRun(let name, let timeoutMs):
        writer.writeU8(5)
        writer.writeString(name)
        if let optValV5F1 = timeoutMs {
          writer.writeU8(1)
          writer.writeU32(optValV5F1)
        } else {
          writer.writeU8(0)
        }
      case .chatSubmit(let bundleID, let timeoutMs):
        writer.writeU8(6)
        writer.writeString(bundleID)
        if let optValV6F1 = timeoutMs {
          writer.writeU8(1)
          writer.writeU32(optValV6F1)
        } else {
          writer.writeU8(0)
        }
      case .mediaNowPlaying(let bundleID, let artist, let timeoutMs):
        writer.writeU8(7)
        writer.writeString(bundleID)
        writer.writeBool(artist)
        if let optValV7F2 = timeoutMs {
          writer.writeU8(1)
          writer.writeU32(optValV7F2)
        } else {
          writer.writeU8(0)
        }
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readString()
        let valV0F1: UInt32?
        if try reader.readOptionPresent() {
          let optValV0F1 = try reader.readU32()
          valV0F1 = optValV0F1
        } else {
          valV0F1 = nil
        }
        self = .browserTabs(bundleID: valV0F0, timeoutMs: valV0F1)
      case 1:
        let valV1F0 = try reader.readString()
        let valV1F1: String?
        if try reader.readOptionPresent() {
          let optValV1F1 = try reader.readString()
          valV1F1 = optValV1F1
        } else {
          valV1F1 = nil
        }
        let valV1F2: String?
        if try reader.readOptionPresent() {
          let optValV1F2 = try reader.readString()
          valV1F2 = optValV1F2
        } else {
          valV1F2 = nil
        }
        let valV1F3: UInt32?
        if try reader.readOptionPresent() {
          let optValV1F3 = try reader.readU32()
          valV1F3 = optValV1F3
        } else {
          valV1F3 = nil
        }
        let valV1F4: UInt32?
        if try reader.readOptionPresent() {
          let optValV1F4 = try reader.readU32()
          valV1F4 = optValV1F4
        } else {
          valV1F4 = nil
        }
        let valV1F5: UInt32?
        if try reader.readOptionPresent() {
          let optValV1F5 = try reader.readU32()
          valV1F5 = optValV1F5
        } else {
          valV1F5 = nil
        }
        self = .browserSelect(
          bundleID: valV1F0,
          url: valV1F1,
          title: valV1F2,
          window: valV1F3,
          tab: valV1F4,
          timeoutMs: valV1F5
        )
      case 2:
        let valV2F0 = try reader.readString()
        let valV2F1 = try reader.readU32()
        let valV2F2: UInt32?
        if try reader.readOptionPresent() {
          let optValV2F2 = try reader.readU32()
          valV2F2 = optValV2F2
        } else {
          valV2F2 = nil
        }
        self = .browserTabIndex(bundleID: valV2F0, index: valV2F1, timeoutMs: valV2F2)
      case 3:
        let valV3F0 = try reader.readString()
        let valV3F1 = try reader.readBool()
        let valV3F2: UInt32?
        if try reader.readOptionPresent() {
          let optValV3F2 = try reader.readU32()
          valV3F2 = optValV3F2
        } else {
          valV3F2 = nil
        }
        self = .browserTabMove(bundleID: valV3F0, forward: valV3F1, timeoutMs: valV3F2)
      case 4:
        let valV4F0: UInt32?
        if try reader.readOptionPresent() {
          let optValV4F0 = try reader.readU32()
          valV4F0 = optValV4F0
        } else {
          valV4F0 = nil
        }
        self = .shortcutsList(timeoutMs: valV4F0)
      case 5:
        let valV5F0 = try reader.readString()
        let valV5F1: UInt32?
        if try reader.readOptionPresent() {
          let optValV5F1 = try reader.readU32()
          valV5F1 = optValV5F1
        } else {
          valV5F1 = nil
        }
        self = .shortcutRun(name: valV5F0, timeoutMs: valV5F1)
      case 6:
        let valV6F0 = try reader.readString()
        let valV6F1: UInt32?
        if try reader.readOptionPresent() {
          let optValV6F1 = try reader.readU32()
          valV6F1 = optValV6F1
        } else {
          valV6F1 = nil
        }
        self = .chatSubmit(bundleID: valV6F0, timeoutMs: valV6F1)
      case 7:
        let valV7F0 = try reader.readString()
        let valV7F1 = try reader.readBool()
        let valV7F2: UInt32?
        if try reader.readOptionPresent() {
          let optValV7F2 = try reader.readU32()
          valV7F2 = optValV7F2
        } else {
          valV7F2 = nil
        }
        self = .mediaNowPlaying(bundleID: valV7F0, artist: valV7F1, timeoutMs: valV7F2)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Reply value for plugin->host host.ae.
  struct HostAeReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var result: String

    init(result: String) {
      self.result = result
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.result)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.result = decoded0
    }
  }

  /// Parameters for plugin->host host.wifi.
  struct HostWifiParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var requestAuthorization: Bool? = nil

    init(requestAuthorization: Bool? = nil) {
      self.requestAuthorization = requestAuthorization
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.requestAuthorization {
        writer.writeU8(1)
        writer.writeBool(optVal0)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: Bool?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readBool()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.requestAuthorization = decoded0
    }
  }

  /// Reply value for plugin->host host.wifi.
  struct HostWifiReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var authorized: Bool
    var ssid: String? = nil
    var bssid: String? = nil
    var rssi: Int32? = nil
    var noise: Int32? = nil
    var channel: Int32? = nil
    var transmitRate: Double? = nil

    init(
      authorized: Bool,
      ssid: String? = nil,
      bssid: String? = nil,
      rssi: Int32? = nil,
      noise: Int32? = nil,
      channel: Int32? = nil,
      transmitRate: Double? = nil
    ) {
      self.authorized = authorized
      self.ssid = ssid
      self.bssid = bssid
      self.rssi = rssi
      self.noise = noise
      self.channel = channel
      self.transmitRate = transmitRate
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBool(self.authorized)
      if let optVal1 = self.ssid {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.bssid {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.rssi {
        writer.writeU8(1)
        writer.writeI32(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.noise {
        writer.writeU8(1)
        writer.writeI32(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.channel {
        writer.writeU8(1)
        writer.writeI32(optVal5)
      } else {
        writer.writeU8(0)
      }
      if let optVal6 = self.transmitRate {
        writer.writeU8(1)
        writer.writeF64(optVal6)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBool()
      self.authorized = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.ssid = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.bssid = decoded2
      let decoded3: Int32?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readI32()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.rssi = decoded3
      let decoded4: Int32?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readI32()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.noise = decoded4
      let decoded5: Int32?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readI32()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.channel = decoded5
      let decoded6: Double?
      if try reader.readOptionPresent() {
        let optVal6 = try reader.readF64()
        decoded6 = optVal6
      } else {
        decoded6 = nil
      }
      self.transmitRate = decoded6
    }
  }

  /// Parameters for plugin->host host.power.
  enum HostPowerParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case acquire(seconds: UInt64?)
    case release(ids: [UInt32])

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .acquire(let seconds):
        writer.writeU8(0)
        if let optValV0F0 = seconds {
          writer.writeU8(1)
          writer.writeU64(optValV0F0)
        } else {
          writer.writeU8(0)
        }
      case .release(let ids):
        writer.writeU8(1)
        writer.writeU32(UInt32(ids.count))
        for elemV1F0 in ids {
          writer.writeU32(elemV1F0)
        }
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0: UInt64?
        if try reader.readOptionPresent() {
          let optValV0F0 = try reader.readU64()
          valV0F0 = optValV0F0
        } else {
          valV0F0 = nil
        }
        self = .acquire(seconds: valV0F0)
      case 1:
        let arrCountV1F0 = try reader.readCount(minElementBytes: 1)
        var arrBufV1F0: [UInt32] = []
        arrBufV1F0.reserveCapacity(arrCountV1F0)
        for _ in 0..<arrCountV1F0 {
          let arrItemV1F0 = try reader.readU32()
          arrBufV1F0.append(arrItemV1F0)
        }
        let valV1F0 = arrBufV1F0
        self = .release(ids: valV1F0)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Reply value for host.power op='acquire'.
  struct HostPowerAcquireReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var ids: [UInt32]

    init(ids: [UInt32]) {
      self.ids = ids
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.ids.count))
      for elem0 in self.ids {
        writer.writeU32(elem0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [UInt32] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try reader.readU32()
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.ids = decoded0
    }
  }

  /// Parameters for plugin->host host.process_table.
  enum HostProcessTableParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case parents
    case list(pids: [Int32]?, includeNames: Bool?)
    case tree(root: Int32)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .parents:
        writer.writeU8(0)
      case .list(let pids, let includeNames):
        writer.writeU8(1)
        if let optValV1F0 = pids {
          writer.writeU8(1)
          writer.writeU32(UInt32(optValV1F0.count))
          for elemV1F0O in optValV1F0 {
            writer.writeI32(elemV1F0O)
          }
        } else {
          writer.writeU8(0)
        }
        if let optValV1F1 = includeNames {
          writer.writeU8(1)
          writer.writeBool(optValV1F1)
        } else {
          writer.writeU8(0)
        }
      case .tree(let root):
        writer.writeU8(2)
        writer.writeI32(root)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        self = .parents
      case 1:
        let valV1F0: [Int32]?
        if try reader.readOptionPresent() {
          let arrCountV1F0O = try reader.readCount(minElementBytes: 1)
          var arrBufV1F0O: [Int32] = []
          arrBufV1F0O.reserveCapacity(arrCountV1F0O)
          for _ in 0..<arrCountV1F0O {
            let arrItemV1F0O = try reader.readI32()
            arrBufV1F0O.append(arrItemV1F0O)
          }
          let optValV1F0 = arrBufV1F0O
          valV1F0 = optValV1F0
        } else {
          valV1F0 = nil
        }
        let valV1F1: Bool?
        if try reader.readOptionPresent() {
          let optValV1F1 = try reader.readBool()
          valV1F1 = optValV1F1
        } else {
          valV1F1 = nil
        }
        self = .list(pids: valV1F0, includeNames: valV1F1)
      case 2:
        let valV2F0 = try reader.readI32()
        self = .tree(root: valV2F0)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Columnar reply for host.process_table op='parents'. pids and ppids share equal length.
  struct HostProcessParentsReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var pids: [Int32]
    var ppids: [Int32]

    init(pids: [Int32], ppids: [Int32]) {
      self.pids = pids
      self.ppids = ppids
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.pids.count))
      for elem0 in self.pids {
        writer.writeI32(elem0)
      }
      writer.writeU32(UInt32(self.ppids.count))
      for elem1 in self.ppids {
        writer.writeI32(elem1)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [Int32] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try reader.readI32()
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.pids = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [Int32] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try reader.readI32()
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.ppids = decoded1
    }
  }

  /// One process record in HostProcessSnapshotReply.
  struct HostProcessEntry: Sendable, Equatable, ProtocolV1BinaryCodable {
    var pid: Int32
    var cpuNs: UInt64
    var residentBytes: UInt64
    var diskReadBytes: UInt64
    var diskWriteBytes: UInt64
    var startAbstime: UInt64
    var name: String? = nil
    var threads: Int32? = nil
    var sockets: Int32? = nil

    init(
      pid: Int32,
      cpuNs: UInt64,
      residentBytes: UInt64,
      diskReadBytes: UInt64,
      diskWriteBytes: UInt64,
      startAbstime: UInt64,
      name: String? = nil,
      threads: Int32? = nil,
      sockets: Int32? = nil
    ) {
      self.pid = pid
      self.cpuNs = cpuNs
      self.residentBytes = residentBytes
      self.diskReadBytes = diskReadBytes
      self.diskWriteBytes = diskWriteBytes
      self.startAbstime = startAbstime
      self.name = name
      self.threads = threads
      self.sockets = sockets
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeI32(self.pid)
      writer.writeU64(self.cpuNs)
      writer.writeU64(self.residentBytes)
      writer.writeU64(self.diskReadBytes)
      writer.writeU64(self.diskWriteBytes)
      writer.writeU64(self.startAbstime)
      if let optVal6 = self.name {
        writer.writeU8(1)
        writer.writeString(optVal6)
      } else {
        writer.writeU8(0)
      }
      if let optVal7 = self.threads {
        writer.writeU8(1)
        writer.writeI32(optVal7)
      } else {
        writer.writeU8(0)
      }
      if let optVal8 = self.sockets {
        writer.writeU8(1)
        writer.writeI32(optVal8)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readI32()
      self.pid = decoded0
      let decoded1 = try reader.readU64()
      self.cpuNs = decoded1
      let decoded2 = try reader.readU64()
      self.residentBytes = decoded2
      let decoded3 = try reader.readU64()
      self.diskReadBytes = decoded3
      let decoded4 = try reader.readU64()
      self.diskWriteBytes = decoded4
      let decoded5 = try reader.readU64()
      self.startAbstime = decoded5
      let decoded6: String?
      if try reader.readOptionPresent() {
        let optVal6 = try reader.readString()
        decoded6 = optVal6
      } else {
        decoded6 = nil
      }
      self.name = decoded6
      let decoded7: Int32?
      if try reader.readOptionPresent() {
        let optVal7 = try reader.readI32()
        decoded7 = optVal7
      } else {
        decoded7 = nil
      }
      self.threads = decoded7
      let decoded8: Int32?
      if try reader.readOptionPresent() {
        let optVal8 = try reader.readI32()
        decoded8 = optVal8
      } else {
        decoded8 = nil
      }
      self.sockets = decoded8
    }
  }

  /// Reply value for host.process_table op='list' or op='tree'.
  struct HostProcessSnapshotReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var atNs: UInt64
    var processes: [ProtocolV1.HostProcessEntry]
    var path: String? = nil
    var startedAt: Int64? = nil
    var truncated: Bool
    var totalMemoryBytes: UInt64? = nil
    var bundlePath: String? = nil
    var bundleID: String? = nil
    var bundleVersion: String? = nil

    init(
      atNs: UInt64,
      processes: [ProtocolV1.HostProcessEntry],
      path: String? = nil,
      startedAt: Int64? = nil,
      truncated: Bool,
      totalMemoryBytes: UInt64? = nil,
      bundlePath: String? = nil,
      bundleID: String? = nil,
      bundleVersion: String? = nil
    ) {
      self.atNs = atNs
      self.processes = processes
      self.path = path
      self.startedAt = startedAt
      self.truncated = truncated
      self.totalMemoryBytes = totalMemoryBytes
      self.bundlePath = bundlePath
      self.bundleID = bundleID
      self.bundleVersion = bundleVersion
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU64(self.atNs)
      writer.writeU32(UInt32(self.processes.count))
      for elem1 in self.processes {
        elem1.writeBinary(to: &writer)
      }
      if let optVal2 = self.path {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.startedAt {
        writer.writeU8(1)
        writer.writeI64(optVal3)
      } else {
        writer.writeU8(0)
      }
      writer.writeBool(self.truncated)
      if let optVal5 = self.totalMemoryBytes {
        writer.writeU8(1)
        writer.writeU64(optVal5)
      } else {
        writer.writeU8(0)
      }
      if let optVal6 = self.bundlePath {
        writer.writeU8(1)
        writer.writeString(optVal6)
      } else {
        writer.writeU8(0)
      }
      if let optVal7 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal7)
      } else {
        writer.writeU8(0)
      }
      if let optVal8 = self.bundleVersion {
        writer.writeU8(1)
        writer.writeString(optVal8)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU64()
      self.atNs = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [ProtocolV1.HostProcessEntry] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try ProtocolV1.HostProcessEntry(binaryReader: &reader)
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.processes = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.path = decoded2
      let decoded3: Int64?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readI64()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.startedAt = decoded3
      let decoded4 = try reader.readBool()
      self.truncated = decoded4
      let decoded5: UInt64?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readU64()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.totalMemoryBytes = decoded5
      let decoded6: String?
      if try reader.readOptionPresent() {
        let optVal6 = try reader.readString()
        decoded6 = optVal6
      } else {
        decoded6 = nil
      }
      self.bundlePath = decoded6
      let decoded7: String?
      if try reader.readOptionPresent() {
        let optVal7 = try reader.readString()
        decoded7 = optVal7
      } else {
        decoded7 = nil
      }
      self.bundleID = decoded7
      let decoded8: String?
      if try reader.readOptionPresent() {
        let optVal8 = try reader.readString()
        decoded8 = optVal8
      } else {
        decoded8 = nil
      }
      self.bundleVersion = decoded8
    }
  }

  /// Address family for host.hardware op='routes'.
  enum HardwareRouteFamily: String, Sendable, Equatable, Hashable, CaseIterable,
    ProtocolV1BinaryCodable
  {
    case ipv4 = "ipv4"
    case ipv6 = "ipv6"

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .ipv4: writer.writeU8(0)
      case .ipv6: writer.writeU8(1)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0: self = .ipv4
      case 1: self = .ipv6
      default: throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Parameters for plugin->host host.hardware.
  enum HostHardwareParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case cpu
    case gpu
    case memory
    case storage(includeVolumes: Bool?)
    case interfaces
    case routes(family: ProtocolV1.HardwareRouteFamily)
    case power(includeSmartBattery: Bool?)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .cpu:
        writer.writeU8(0)
      case .gpu:
        writer.writeU8(1)
      case .memory:
        writer.writeU8(2)
      case .storage(let includeVolumes):
        writer.writeU8(3)
        if let optValV3F0 = includeVolumes {
          writer.writeU8(1)
          writer.writeBool(optValV3F0)
        } else {
          writer.writeU8(0)
        }
      case .interfaces:
        writer.writeU8(4)
      case .routes(let family):
        writer.writeU8(5)
        family.writeBinary(to: &writer)
      case .power(let includeSmartBattery):
        writer.writeU8(6)
        if let optValV6F0 = includeSmartBattery {
          writer.writeU8(1)
          writer.writeBool(optValV6F0)
        } else {
          writer.writeU8(0)
        }
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        self = .cpu
      case 1:
        self = .gpu
      case 2:
        self = .memory
      case 3:
        let valV3F0: Bool?
        if try reader.readOptionPresent() {
          let optValV3F0 = try reader.readBool()
          valV3F0 = optValV3F0
        } else {
          valV3F0 = nil
        }
        self = .storage(includeVolumes: valV3F0)
      case 4:
        self = .interfaces
      case 5:
        let valV5F0 = try ProtocolV1.HardwareRouteFamily(binaryReader: &reader)
        self = .routes(family: valV5F0)
      case 6:
        let valV6F0: Bool?
        if try reader.readOptionPresent() {
          let optValV6F0 = try reader.readBool()
          valV6F0 = optValV6F0
        } else {
          valV6F0 = nil
        }
        self = .power(includeSmartBattery: valV6F0)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Reply value for host.hardware op='cpu'.
  struct HostHardwareCpuReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var user: UInt64
    var system: UInt64
    var idle: UInt64
    var nice: UInt64
    var load1: Double
    var load5: Double
    var load15: Double

    init(
      user: UInt64,
      system: UInt64,
      idle: UInt64,
      nice: UInt64,
      load1: Double,
      load5: Double,
      load15: Double
    ) {
      self.user = user
      self.system = system
      self.idle = idle
      self.nice = nice
      self.load1 = load1
      self.load5 = load5
      self.load15 = load15
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU64(self.user)
      writer.writeU64(self.system)
      writer.writeU64(self.idle)
      writer.writeU64(self.nice)
      writer.writeF64(self.load1)
      writer.writeF64(self.load5)
      writer.writeF64(self.load15)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU64()
      self.user = decoded0
      let decoded1 = try reader.readU64()
      self.system = decoded1
      let decoded2 = try reader.readU64()
      self.idle = decoded2
      let decoded3 = try reader.readU64()
      self.nice = decoded3
      let decoded4 = try reader.readF64()
      self.load1 = decoded4
      let decoded5 = try reader.readF64()
      self.load5 = decoded5
      let decoded6 = try reader.readF64()
      self.load15 = decoded6
    }
  }

  /// One GPU accelerator entry in HostHardwareGpuReply.
  struct HardwareGpu: Sendable, Equatable, ProtocolV1BinaryCodable {
    var name: String
    var model: String? = nil
    var performance: [String: Double]

    init(name: String, model: String? = nil, performance: [String: Double]) {
      self.name = name
      self.model = model
      self.performance = performance
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.name)
      if let optVal1 = self.model {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      writer.writeU32(UInt32(self.performance.count))
      for mapKey2 in self.performance.keys.sorted() {
        writer.writeString(mapKey2)
        writer.writeF64(self.performance[mapKey2]!)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.name = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.model = decoded1
      let mapCount2 = try reader.readCount(minElementBytes: 4)
      var mapBuf2: [String: Double] = [:]
      mapBuf2.reserveCapacity(mapCount2)
      for _ in 0..<mapCount2 {
        let mapKey2 = try reader.readString()
        let mapVal2 = try reader.readF64()
        guard mapBuf2.updateValue(mapVal2, forKey: mapKey2) == nil else {
          throw ProtocolV1BinaryError.duplicateMapKey(mapKey2)
        }
      }
      let decoded2 = mapBuf2
      self.performance = decoded2
    }
  }

  /// Reply value for host.hardware op='gpu'.
  struct HostHardwareGpuReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var accelerators: [ProtocolV1.HardwareGpu]

    init(accelerators: [ProtocolV1.HardwareGpu]) {
      self.accelerators = accelerators
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.accelerators.count))
      for elem0 in self.accelerators {
        elem0.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HardwareGpu] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HardwareGpu(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.accelerators = decoded0
    }
  }

  /// Reply value for host.hardware op='memory'.
  struct HostHardwareMemoryReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var totalBytes: UInt64
    var pageSize: UInt64
    var freePages: UInt64
    var speculativePages: UInt64
    var wiredPages: UInt64
    var compressorPages: UInt64
    var swapTotalBytes: UInt64
    var swapUsedBytes: UInt64
    var pressureLevel: Int32? = nil

    init(
      totalBytes: UInt64,
      pageSize: UInt64,
      freePages: UInt64,
      speculativePages: UInt64,
      wiredPages: UInt64,
      compressorPages: UInt64,
      swapTotalBytes: UInt64,
      swapUsedBytes: UInt64,
      pressureLevel: Int32? = nil
    ) {
      self.totalBytes = totalBytes
      self.pageSize = pageSize
      self.freePages = freePages
      self.speculativePages = speculativePages
      self.wiredPages = wiredPages
      self.compressorPages = compressorPages
      self.swapTotalBytes = swapTotalBytes
      self.swapUsedBytes = swapUsedBytes
      self.pressureLevel = pressureLevel
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU64(self.totalBytes)
      writer.writeU64(self.pageSize)
      writer.writeU64(self.freePages)
      writer.writeU64(self.speculativePages)
      writer.writeU64(self.wiredPages)
      writer.writeU64(self.compressorPages)
      writer.writeU64(self.swapTotalBytes)
      writer.writeU64(self.swapUsedBytes)
      if let optVal8 = self.pressureLevel {
        writer.writeU8(1)
        writer.writeI32(optVal8)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU64()
      self.totalBytes = decoded0
      let decoded1 = try reader.readU64()
      self.pageSize = decoded1
      let decoded2 = try reader.readU64()
      self.freePages = decoded2
      let decoded3 = try reader.readU64()
      self.speculativePages = decoded3
      let decoded4 = try reader.readU64()
      self.wiredPages = decoded4
      let decoded5 = try reader.readU64()
      self.compressorPages = decoded5
      let decoded6 = try reader.readU64()
      self.swapTotalBytes = decoded6
      let decoded7 = try reader.readU64()
      self.swapUsedBytes = decoded7
      let decoded8: Int32?
      if try reader.readOptionPresent() {
        let optVal8 = try reader.readI32()
        decoded8 = optVal8
      } else {
        decoded8 = nil
      }
      self.pressureLevel = decoded8
    }
  }

  /// One block-storage driver entry in HostHardwareStorageReply.
  struct HardwareBlockStorage: Sendable, Equatable, ProtocolV1BinaryCodable {
    var registryID: UInt64
    var bytesRead: UInt64? = nil
    var bytesWritten: UInt64? = nil

    init(registryID: UInt64, bytesRead: UInt64? = nil, bytesWritten: UInt64? = nil) {
      self.registryID = registryID
      self.bytesRead = bytesRead
      self.bytesWritten = bytesWritten
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU64(self.registryID)
      if let optVal1 = self.bytesRead {
        writer.writeU8(1)
        writer.writeU64(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.bytesWritten {
        writer.writeU8(1)
        writer.writeU64(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU64()
      self.registryID = decoded0
      let decoded1: UInt64?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readU64()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.bytesRead = decoded1
      let decoded2: UInt64?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readU64()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.bytesWritten = decoded2
    }
  }

  /// One mounted local volume entry in HostHardwareStorageReply.
  struct HardwareLocalVolume: Sendable, Equatable, ProtocolV1BinaryCodable {
    var mountPoint: String
    var blockSize: UInt32
    var blocks: UInt64
    var blocksAvailable: UInt64

    init(
      mountPoint: String,
      blockSize: UInt32,
      blocks: UInt64,
      blocksAvailable: UInt64
    ) {
      self.mountPoint = mountPoint
      self.blockSize = blockSize
      self.blocks = blocks
      self.blocksAvailable = blocksAvailable
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.mountPoint)
      writer.writeU32(self.blockSize)
      writer.writeU64(self.blocks)
      writer.writeU64(self.blocksAvailable)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.mountPoint = decoded0
      let decoded1 = try reader.readU32()
      self.blockSize = decoded1
      let decoded2 = try reader.readU64()
      self.blocks = decoded2
      let decoded3 = try reader.readU64()
      self.blocksAvailable = decoded3
    }
  }

  /// Reply value for host.hardware op='storage'.
  struct HostHardwareStorageReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var blockDrivers: [ProtocolV1.HardwareBlockStorage]
    var volumes: [ProtocolV1.HardwareLocalVolume]? = nil

    init(
      blockDrivers: [ProtocolV1.HardwareBlockStorage],
      volumes: [ProtocolV1.HardwareLocalVolume]? = nil
    ) {
      self.blockDrivers = blockDrivers
      self.volumes = volumes
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.blockDrivers.count))
      for elem0 in self.blockDrivers {
        elem0.writeBinary(to: &writer)
      }
      if let optVal1 = self.volumes {
        writer.writeU8(1)
        writer.writeU32(UInt32(optVal1.count))
        for elem1O in optVal1 {
          elem1O.writeBinary(to: &writer)
        }
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HardwareBlockStorage] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HardwareBlockStorage(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.blockDrivers = decoded0
      let decoded1: [ProtocolV1.HardwareLocalVolume]?
      if try reader.readOptionPresent() {
        let arrCount1O = try reader.readCount(minElementBytes: 1)
        var arrBuf1O: [ProtocolV1.HardwareLocalVolume] = []
        arrBuf1O.reserveCapacity(arrCount1O)
        for _ in 0..<arrCount1O {
          let arrItem1O = try ProtocolV1.HardwareLocalVolume(binaryReader: &reader)
          arrBuf1O.append(arrItem1O)
        }
        let optVal1 = arrBuf1O
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.volumes = decoded1
    }
  }

  /// One network interface byte-counter entry in HostHardwareInterfacesReply.
  struct HardwareInterfaceCounters: Sendable, Equatable, ProtocolV1BinaryCodable {
    var name: String
    var receivedBytes: UInt64
    var sentBytes: UInt64

    init(name: String, receivedBytes: UInt64, sentBytes: UInt64) {
      self.name = name
      self.receivedBytes = receivedBytes
      self.sentBytes = sentBytes
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.name)
      writer.writeU64(self.receivedBytes)
      writer.writeU64(self.sentBytes)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.name = decoded0
      let decoded1 = try reader.readU64()
      self.receivedBytes = decoded1
      let decoded2 = try reader.readU64()
      self.sentBytes = decoded2
    }
  }

  /// Reply value for host.hardware op='interfaces'.
  struct HostHardwareInterfacesReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var interfaces: [ProtocolV1.HardwareInterfaceCounters]

    init(interfaces: [ProtocolV1.HardwareInterfaceCounters]) {
      self.interfaces = interfaces
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.interfaces.count))
      for elem0 in self.interfaces {
        elem0.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HardwareInterfaceCounters] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HardwareInterfaceCounters(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.interfaces = decoded0
    }
  }

  /// One default route entry in HostHardwareRoutesReply.
  struct HardwareDefaultRoute: Sendable, Equatable, ProtocolV1BinaryCodable {
    var interfaceIndex: UInt16
    var interface: String? = nil

    init(interfaceIndex: UInt16, interface: String? = nil) {
      self.interfaceIndex = interfaceIndex
      self.interface = interface
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU16(self.interfaceIndex)
      if let optVal1 = self.interface {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU16()
      self.interfaceIndex = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.interface = decoded1
    }
  }

  /// Reply value for host.hardware op='routes'.
  struct HostHardwareRoutesReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var routes: [ProtocolV1.HardwareDefaultRoute]

    init(routes: [ProtocolV1.HardwareDefaultRoute]) {
      self.routes = routes
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.routes.count))
      for elem0 in self.routes {
        elem0.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HardwareDefaultRoute] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HardwareDefaultRoute(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.routes = decoded0
    }
  }

  /// One IOPowerSources entry in HardwarePowerSources.
  struct HardwarePowerSource: Sendable, Equatable, ProtocolV1BinaryCodable {
    var state: String? = nil
    var currentCapacity: Int64? = nil
    var maxCapacity: Int64? = nil
    var isCharging: Bool? = nil
    var isCharged: Bool? = nil
    var isFinishingCharge: Bool? = nil
    var timeToEmpty: Int64? = nil
    var timeToFullCharge: Int64? = nil

    init(
      state: String? = nil,
      currentCapacity: Int64? = nil,
      maxCapacity: Int64? = nil,
      isCharging: Bool? = nil,
      isCharged: Bool? = nil,
      isFinishingCharge: Bool? = nil,
      timeToEmpty: Int64? = nil,
      timeToFullCharge: Int64? = nil
    ) {
      self.state = state
      self.currentCapacity = currentCapacity
      self.maxCapacity = maxCapacity
      self.isCharging = isCharging
      self.isCharged = isCharged
      self.isFinishingCharge = isFinishingCharge
      self.timeToEmpty = timeToEmpty
      self.timeToFullCharge = timeToFullCharge
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.state {
        writer.writeU8(1)
        writer.writeString(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.currentCapacity {
        writer.writeU8(1)
        writer.writeI64(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.maxCapacity {
        writer.writeU8(1)
        writer.writeI64(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.isCharging {
        writer.writeU8(1)
        writer.writeBool(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.isCharged {
        writer.writeU8(1)
        writer.writeBool(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.isFinishingCharge {
        writer.writeU8(1)
        writer.writeBool(optVal5)
      } else {
        writer.writeU8(0)
      }
      if let optVal6 = self.timeToEmpty {
        writer.writeU8(1)
        writer.writeI64(optVal6)
      } else {
        writer.writeU8(0)
      }
      if let optVal7 = self.timeToFullCharge {
        writer.writeU8(1)
        writer.writeI64(optVal7)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: String?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readString()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.state = decoded0
      let decoded1: Int64?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readI64()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.currentCapacity = decoded1
      let decoded2: Int64?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readI64()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.maxCapacity = decoded2
      let decoded3: Bool?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readBool()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.isCharging = decoded3
      let decoded4: Bool?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readBool()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.isCharged = decoded4
      let decoded5: Bool?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readBool()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.isFinishingCharge = decoded5
      let decoded6: Int64?
      if try reader.readOptionPresent() {
        let optVal6 = try reader.readI64()
        decoded6 = optVal6
      } else {
        decoded6 = nil
      }
      self.timeToEmpty = decoded6
      let decoded7: Int64?
      if try reader.readOptionPresent() {
        let optVal7 = try reader.readI64()
        decoded7 = optVal7
      } else {
        decoded7 = nil
      }
      self.timeToFullCharge = decoded7
    }
  }

  /// Power source snapshot in HostHardwarePowerReply.
  struct HardwarePowerSources: Sendable, Equatable, ProtocolV1BinaryCodable {
    var providing: String? = nil
    var sources: [ProtocolV1.HardwarePowerSource]

    init(providing: String? = nil, sources: [ProtocolV1.HardwarePowerSource]) {
      self.providing = providing
      self.sources = sources
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.providing {
        writer.writeU8(1)
        writer.writeString(optVal0)
      } else {
        writer.writeU8(0)
      }
      writer.writeU32(UInt32(self.sources.count))
      for elem1 in self.sources {
        elem1.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: String?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readString()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.providing = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [ProtocolV1.HardwarePowerSource] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try ProtocolV1.HardwarePowerSource(binaryReader: &reader)
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.sources = decoded1
    }
  }

  /// AppleSmartBattery properties in HostHardwarePowerReply.
  struct HardwareSmartBattery: Sendable, Equatable, ProtocolV1BinaryCodable {
    var cycleCount: Int64? = nil
    var designCapacity: Int64? = nil
    var rawMaxCapacity: Int64? = nil
    var nominalChargeCapacity: Int64? = nil
    var temperature: Int64? = nil
    var adapterWatts: Int64? = nil
    var healthCondition: String? = nil

    init(
      cycleCount: Int64? = nil,
      designCapacity: Int64? = nil,
      rawMaxCapacity: Int64? = nil,
      nominalChargeCapacity: Int64? = nil,
      temperature: Int64? = nil,
      adapterWatts: Int64? = nil,
      healthCondition: String? = nil
    ) {
      self.cycleCount = cycleCount
      self.designCapacity = designCapacity
      self.rawMaxCapacity = rawMaxCapacity
      self.nominalChargeCapacity = nominalChargeCapacity
      self.temperature = temperature
      self.adapterWatts = adapterWatts
      self.healthCondition = healthCondition
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.cycleCount {
        writer.writeU8(1)
        writer.writeI64(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.designCapacity {
        writer.writeU8(1)
        writer.writeI64(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.rawMaxCapacity {
        writer.writeU8(1)
        writer.writeI64(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.nominalChargeCapacity {
        writer.writeU8(1)
        writer.writeI64(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.temperature {
        writer.writeU8(1)
        writer.writeI64(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.adapterWatts {
        writer.writeU8(1)
        writer.writeI64(optVal5)
      } else {
        writer.writeU8(0)
      }
      if let optVal6 = self.healthCondition {
        writer.writeU8(1)
        writer.writeString(optVal6)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: Int64?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readI64()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.cycleCount = decoded0
      let decoded1: Int64?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readI64()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.designCapacity = decoded1
      let decoded2: Int64?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readI64()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.rawMaxCapacity = decoded2
      let decoded3: Int64?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readI64()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.nominalChargeCapacity = decoded3
      let decoded4: Int64?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readI64()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.temperature = decoded4
      let decoded5: Int64?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readI64()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.adapterWatts = decoded5
      let decoded6: String?
      if try reader.readOptionPresent() {
        let optVal6 = try reader.readString()
        decoded6 = optVal6
      } else {
        decoded6 = nil
      }
      self.healthCondition = decoded6
    }
  }

  /// Reply value for host.hardware op='power'.
  struct HostHardwarePowerReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var sources: ProtocolV1.HardwarePowerSources
    var smartBattery: ProtocolV1.HardwareSmartBattery? = nil

    init(
      sources: ProtocolV1.HardwarePowerSources,
      smartBattery: ProtocolV1.HardwareSmartBattery? = nil
    ) {
      self.sources = sources
      self.smartBattery = smartBattery
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      self.sources.writeBinary(to: &writer)
      if let optVal1 = self.smartBattery {
        writer.writeU8(1)
        optVal1.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try ProtocolV1.HardwarePowerSources(binaryReader: &reader)
      self.sources = decoded0
      let decoded1: ProtocolV1.HardwareSmartBattery?
      if try reader.readOptionPresent() {
        let optVal1 = try ProtocolV1.HardwareSmartBattery(binaryReader: &reader)
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.smartBattery = decoded1
    }
  }

  /// Parameters for plugin->host host.system.
  struct HostSystemParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var action: String

    init(action: String) {
      self.action = action
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.action)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.action = decoded0
    }
  }

  /// Parameters for plugin->host host.audio.
  enum HostAudioParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case stepVolume(ticks: Int32)
    case toggleMute
    case outputVolume
    case list(direction: String)
    case select(direction: String, uid: String)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .stepVolume(let ticks):
        writer.writeU8(0)
        writer.writeI32(ticks)
      case .toggleMute:
        writer.writeU8(1)
      case .outputVolume:
        writer.writeU8(2)
      case .list(let direction):
        writer.writeU8(3)
        writer.writeString(direction)
      case .select(let direction, let uid):
        writer.writeU8(4)
        writer.writeString(direction)
        writer.writeString(uid)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readI32()
        self = .stepVolume(ticks: valV0F0)
      case 1:
        self = .toggleMute
      case 2:
        self = .outputVolume
      case 3:
        let valV3F0 = try reader.readString()
        self = .list(direction: valV3F0)
      case 4:
        let valV4F0 = try reader.readString()
        let valV4F1 = try reader.readString()
        self = .select(direction: valV4F0, uid: valV4F1)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Reply value for host.audio volume/mute operations.
  struct HostAudioVolumeReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var percent: Int32
    var muted: Bool

    init(percent: Int32, muted: Bool) {
      self.percent = percent
      self.muted = muted
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeI32(self.percent)
      writer.writeBool(self.muted)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readI32()
      self.percent = decoded0
      let decoded1 = try reader.readBool()
      self.muted = decoded1
    }
  }

  /// One CoreAudio device entry in HostAudioDevicesReply.
  struct HostAudioDevice: Sendable, Equatable, ProtocolV1BinaryCodable {
    var uid: String
    var name: String
    var isDefault: Bool

    init(uid: String, name: String, isDefault: Bool) {
      self.uid = uid
      self.name = name
      self.isDefault = isDefault
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.uid)
      writer.writeString(self.name)
      writer.writeBool(self.isDefault)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.uid = decoded0
      let decoded1 = try reader.readString()
      self.name = decoded1
      let decoded2 = try reader.readBool()
      self.isDefault = decoded2
    }
  }

  /// Reply value for host.audio op='list'.
  struct HostAudioDevicesReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var devices: [ProtocolV1.HostAudioDevice]

    init(devices: [ProtocolV1.HostAudioDevice]) {
      self.devices = devices
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.devices.count))
      for elem0 in self.devices {
        elem0.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HostAudioDevice] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HostAudioDevice(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.devices = decoded0
    }
  }

  /// Parameters for plugin->host host.app_items.
  enum HostAppItemsParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case access(kind: String)
    case requestAccess(kind: String)
    case list(kind: String)
    case show(kind: String, id: String)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .access(let kind):
        writer.writeU8(0)
        writer.writeString(kind)
      case .requestAccess(let kind):
        writer.writeU8(1)
        writer.writeString(kind)
      case .list(let kind):
        writer.writeU8(2)
        writer.writeString(kind)
      case .show(let kind, let id):
        writer.writeU8(3)
        writer.writeString(kind)
        writer.writeString(id)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readString()
        self = .access(kind: valV0F0)
      case 1:
        let valV1F0 = try reader.readString()
        self = .requestAccess(kind: valV1F0)
      case 2:
        let valV2F0 = try reader.readString()
        self = .list(kind: valV2F0)
      case 3:
        let valV3F0 = try reader.readString()
        let valV3F1 = try reader.readString()
        self = .show(kind: valV3F0, id: valV3F1)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Reply value for host.app_items op='access' or 'request_access'.
  struct HostAppItemsAccessReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var access: String
    var canRequest: Bool

    init(access: String, canRequest: Bool) {
      self.access = access
      self.canRequest = canRequest
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.access)
      writer.writeBool(self.canRequest)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.access = decoded0
      let decoded1 = try reader.readBool()
      self.canRequest = decoded1
    }
  }

  /// One Notes, Reminders, or Contacts entry in HostAppItemsListReply.
  struct HostAppItemRow: Sendable, Equatable, ProtocolV1BinaryCodable {
    var id: String
    var title: String
    var list: String? = nil
    var listIndex: Int32? = nil
    var createdUnix: Double? = nil
    var searchAliases: String

    init(
      id: String,
      title: String,
      list: String? = nil,
      listIndex: Int32? = nil,
      createdUnix: Double? = nil,
      searchAliases: String
    ) {
      self.id = id
      self.title = title
      self.list = list
      self.listIndex = listIndex
      self.createdUnix = createdUnix
      self.searchAliases = searchAliases
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.id)
      writer.writeString(self.title)
      if let optVal2 = self.list {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.listIndex {
        writer.writeU8(1)
        writer.writeI32(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.createdUnix {
        writer.writeU8(1)
        writer.writeF64(optVal4)
      } else {
        writer.writeU8(0)
      }
      writer.writeString(self.searchAliases)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.id = decoded0
      let decoded1 = try reader.readString()
      self.title = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.list = decoded2
      let decoded3: Int32?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readI32()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.listIndex = decoded3
      let decoded4: Double?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readF64()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.createdUnix = decoded4
      let decoded5 = try reader.readString()
      self.searchAliases = decoded5
    }
  }

  /// Reply value for host.app_items op='list'.
  struct HostAppItemsListReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var access: String
    var items: [ProtocolV1.HostAppItemRow]? = nil
    var truncated: Bool? = nil

    init(
      access: String,
      items: [ProtocolV1.HostAppItemRow]? = nil,
      truncated: Bool? = nil
    ) {
      self.access = access
      self.items = items
      self.truncated = truncated
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.access)
      if let optVal1 = self.items {
        writer.writeU8(1)
        writer.writeU32(UInt32(optVal1.count))
        for elem1O in optVal1 {
          elem1O.writeBinary(to: &writer)
        }
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.truncated {
        writer.writeU8(1)
        writer.writeBool(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.access = decoded0
      let decoded1: [ProtocolV1.HostAppItemRow]?
      if try reader.readOptionPresent() {
        let arrCount1O = try reader.readCount(minElementBytes: 1)
        var arrBuf1O: [ProtocolV1.HostAppItemRow] = []
        arrBuf1O.reserveCapacity(arrCount1O)
        for _ in 0..<arrCount1O {
          let arrItem1O = try ProtocolV1.HostAppItemRow(binaryReader: &reader)
          arrBuf1O.append(arrItem1O)
        }
        let optVal1 = arrBuf1O
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.items = decoded1
      let decoded2: Bool?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readBool()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.truncated = decoded2
    }
  }

  /// Parameters for plugin->host host.calendar.
  enum HostCalendarParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case access
    case requestAccess
    case list(fromUnix: Double, toUnix: Double, calendars: [String])

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .access:
        writer.writeU8(0)
      case .requestAccess:
        writer.writeU8(1)
      case .list(let fromUnix, let toUnix, let calendars):
        writer.writeU8(2)
        writer.writeF64(fromUnix)
        writer.writeF64(toUnix)
        writer.writeU32(UInt32(calendars.count))
        for elemV2F2 in calendars {
          writer.writeString(elemV2F2)
        }
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        self = .access
      case 1:
        self = .requestAccess
      case 2:
        let valV2F0 = try reader.readF64()
        let valV2F1 = try reader.readF64()
        let arrCountV2F2 = try reader.readCount(minElementBytes: 1)
        var arrBufV2F2: [String] = []
        arrBufV2F2.reserveCapacity(arrCountV2F2)
        for _ in 0..<arrCountV2F2 {
          let arrItemV2F2 = try reader.readString()
          arrBufV2F2.append(arrItemV2F2)
        }
        let valV2F2 = arrBufV2F2
        self = .list(fromUnix: valV2F0, toUnix: valV2F1, calendars: valV2F2)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Reply value for host.calendar op='access' or 'request_access'.
  struct HostCalendarAccessReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var access: String

    init(access: String) {
      self.access = access
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.access)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.access = decoded0
    }
  }

  /// One calendar event in HostCalendarListReply (raw notes never cross the wire; only URL runs).
  struct HostCalendarEventRow: Sendable, Equatable, ProtocolV1BinaryCodable {
    var id: String
    var title: String
    var startUnix: Double
    var endUnix: Double
    var isAllDay: Bool
    var calendar: String
    var declined: Bool
    var canceled: Bool
    var url: String? = nil
    var location: String? = nil
    var notesLinks: [String]

    init(
      id: String,
      title: String,
      startUnix: Double,
      endUnix: Double,
      isAllDay: Bool,
      calendar: String,
      declined: Bool,
      canceled: Bool,
      url: String? = nil,
      location: String? = nil,
      notesLinks: [String]
    ) {
      self.id = id
      self.title = title
      self.startUnix = startUnix
      self.endUnix = endUnix
      self.isAllDay = isAllDay
      self.calendar = calendar
      self.declined = declined
      self.canceled = canceled
      self.url = url
      self.location = location
      self.notesLinks = notesLinks
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.id)
      writer.writeString(self.title)
      writer.writeF64(self.startUnix)
      writer.writeF64(self.endUnix)
      writer.writeBool(self.isAllDay)
      writer.writeString(self.calendar)
      writer.writeBool(self.declined)
      writer.writeBool(self.canceled)
      if let optVal8 = self.url {
        writer.writeU8(1)
        writer.writeString(optVal8)
      } else {
        writer.writeU8(0)
      }
      if let optVal9 = self.location {
        writer.writeU8(1)
        writer.writeString(optVal9)
      } else {
        writer.writeU8(0)
      }
      writer.writeU32(UInt32(self.notesLinks.count))
      for elem10 in self.notesLinks {
        writer.writeString(elem10)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.id = decoded0
      let decoded1 = try reader.readString()
      self.title = decoded1
      let decoded2 = try reader.readF64()
      self.startUnix = decoded2
      let decoded3 = try reader.readF64()
      self.endUnix = decoded3
      let decoded4 = try reader.readBool()
      self.isAllDay = decoded4
      let decoded5 = try reader.readString()
      self.calendar = decoded5
      let decoded6 = try reader.readBool()
      self.declined = decoded6
      let decoded7 = try reader.readBool()
      self.canceled = decoded7
      let decoded8: String?
      if try reader.readOptionPresent() {
        let optVal8 = try reader.readString()
        decoded8 = optVal8
      } else {
        decoded8 = nil
      }
      self.url = decoded8
      let decoded9: String?
      if try reader.readOptionPresent() {
        let optVal9 = try reader.readString()
        decoded9 = optVal9
      } else {
        decoded9 = nil
      }
      self.location = decoded9
      let arrCount10 = try reader.readCount(minElementBytes: 1)
      var arrBuf10: [String] = []
      arrBuf10.reserveCapacity(arrCount10)
      for _ in 0..<arrCount10 {
        let arrItem10 = try reader.readString()
        arrBuf10.append(arrItem10)
      }
      let decoded10 = arrBuf10
      self.notesLinks = decoded10
    }
  }

  /// Reply value for host.calendar op='list'.
  struct HostCalendarListReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var access: String
    var events: [ProtocolV1.HostCalendarEventRow]? = nil
    var truncated: Bool? = nil

    init(
      access: String,
      events: [ProtocolV1.HostCalendarEventRow]? = nil,
      truncated: Bool? = nil
    ) {
      self.access = access
      self.events = events
      self.truncated = truncated
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.access)
      if let optVal1 = self.events {
        writer.writeU8(1)
        writer.writeU32(UInt32(optVal1.count))
        for elem1O in optVal1 {
          elem1O.writeBinary(to: &writer)
        }
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.truncated {
        writer.writeU8(1)
        writer.writeBool(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.access = decoded0
      let decoded1: [ProtocolV1.HostCalendarEventRow]?
      if try reader.readOptionPresent() {
        let arrCount1O = try reader.readCount(minElementBytes: 1)
        var arrBuf1O: [ProtocolV1.HostCalendarEventRow] = []
        arrBuf1O.reserveCapacity(arrCount1O)
        for _ in 0..<arrCount1O {
          let arrItem1O = try ProtocolV1.HostCalendarEventRow(binaryReader: &reader)
          arrBuf1O.append(arrItem1O)
        }
        let optVal1 = arrBuf1O
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.events = decoded1
      let decoded2: Bool?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readBool()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.truncated = decoded2
    }
  }

  /// One target process for host.process_signal.
  struct HostProcessSignalTarget: Sendable, Equatable, ProtocolV1BinaryCodable {
    var pid: Int32
    var expectedStartAbstime: UInt64? = nil

    init(pid: Int32, expectedStartAbstime: UInt64? = nil) {
      self.pid = pid
      self.expectedStartAbstime = expectedStartAbstime
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeI32(self.pid)
      if let optVal1 = self.expectedStartAbstime {
        writer.writeU8(1)
        writer.writeU64(optVal1)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readI32()
      self.pid = decoded0
      let decoded1: UInt64?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readU64()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.expectedStartAbstime = decoded1
    }
  }

  /// Parameters for plugin->host host.process_signal.
  struct HostProcessSignalParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var signal: String
    var targets: [ProtocolV1.HostProcessSignalTarget]

    init(signal: String, targets: [ProtocolV1.HostProcessSignalTarget]) {
      self.signal = signal
      self.targets = targets
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.signal)
      writer.writeU32(UInt32(self.targets.count))
      for elem1 in self.targets {
        elem1.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.signal = decoded0
      let arrCount1 = try reader.readCount(minElementBytes: 1)
      var arrBuf1: [ProtocolV1.HostProcessSignalTarget] = []
      arrBuf1.reserveCapacity(arrCount1)
      for _ in 0..<arrCount1 {
        let arrItem1 = try ProtocolV1.HostProcessSignalTarget(binaryReader: &reader)
        arrBuf1.append(arrItem1)
      }
      let decoded1 = arrBuf1
      self.targets = decoded1
    }
  }

  /// Per-target outcome in HostProcessSignalReply.
  struct HostProcessSignalResult: Sendable, Equatable, ProtocolV1BinaryCodable {
    var pid: Int32
    var ok: Bool
    var notFound: Bool
    var error: String? = nil

    init(pid: Int32, ok: Bool, notFound: Bool, error: String? = nil) {
      self.pid = pid
      self.ok = ok
      self.notFound = notFound
      self.error = error
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeI32(self.pid)
      writer.writeBool(self.ok)
      writer.writeBool(self.notFound)
      if let optVal3 = self.error {
        writer.writeU8(1)
        writer.writeString(optVal3)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readI32()
      self.pid = decoded0
      let decoded1 = try reader.readBool()
      self.ok = decoded1
      let decoded2 = try reader.readBool()
      self.notFound = decoded2
      let decoded3: String?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readString()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.error = decoded3
    }
  }

  /// Reply value for plugin->host host.process_signal.
  struct HostProcessSignalReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var results: [ProtocolV1.HostProcessSignalResult]

    init(results: [ProtocolV1.HostProcessSignalResult]) {
      self.results = results
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.results.count))
      for elem0 in self.results {
        elem0.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HostProcessSignalResult] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HostProcessSignalResult(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.results = decoded0
    }
  }

  /// Parameters for plugin->host host.clipboard.
  enum HostClipboardParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case write(
      id: String,
      kind: String,
      text: String,
      html: String?,
      files: [String]?,
      mime: String?,
      plain: Bool,
      paste: Bool,
      targetPID: Int32?
    )

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .write(
        let id,
        let kind,
        let text,
        let html,
        let files,
        let mime,
        let plain,
        let paste,
        let targetPID
      ):
        writer.writeU8(0)
        writer.writeString(id)
        writer.writeString(kind)
        writer.writeString(text)
        if let optValV0F3 = html {
          writer.writeU8(1)
          writer.writeString(optValV0F3)
        } else {
          writer.writeU8(0)
        }
        if let optValV0F4 = files {
          writer.writeU8(1)
          writer.writeU32(UInt32(optValV0F4.count))
          for elemV0F4O in optValV0F4 {
            writer.writeString(elemV0F4O)
          }
        } else {
          writer.writeU8(0)
        }
        if let optValV0F5 = mime {
          writer.writeU8(1)
          writer.writeString(optValV0F5)
        } else {
          writer.writeU8(0)
        }
        writer.writeBool(plain)
        writer.writeBool(paste)
        if let optValV0F8 = targetPID {
          writer.writeU8(1)
          writer.writeI32(optValV0F8)
        } else {
          writer.writeU8(0)
        }
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readString()
        let valV0F1 = try reader.readString()
        let valV0F2 = try reader.readString()
        let valV0F3: String?
        if try reader.readOptionPresent() {
          let optValV0F3 = try reader.readString()
          valV0F3 = optValV0F3
        } else {
          valV0F3 = nil
        }
        let valV0F4: [String]?
        if try reader.readOptionPresent() {
          let arrCountV0F4O = try reader.readCount(minElementBytes: 1)
          var arrBufV0F4O: [String] = []
          arrBufV0F4O.reserveCapacity(arrCountV0F4O)
          for _ in 0..<arrCountV0F4O {
            let arrItemV0F4O = try reader.readString()
            arrBufV0F4O.append(arrItemV0F4O)
          }
          let optValV0F4 = arrBufV0F4O
          valV0F4 = optValV0F4
        } else {
          valV0F4 = nil
        }
        let valV0F5: String?
        if try reader.readOptionPresent() {
          let optValV0F5 = try reader.readString()
          valV0F5 = optValV0F5
        } else {
          valV0F5 = nil
        }
        let valV0F6 = try reader.readBool()
        let valV0F7 = try reader.readBool()
        let valV0F8: Int32?
        if try reader.readOptionPresent() {
          let optValV0F8 = try reader.readI32()
          valV0F8 = optValV0F8
        } else {
          valV0F8 = nil
        }
        self = .write(
          id: valV0F0,
          kind: valV0F1,
          text: valV0F2,
          html: valV0F3,
          files: valV0F4,
          mime: valV0F5,
          plain: valV0F6,
          paste: valV0F7,
          targetPID: valV0F8
        )
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// One display layout in global NSScreen coordinates.
  struct HostWindowScreen: Sendable, Equatable, ProtocolV1BinaryCodable {
    var identity: String
    var frame: ProtocolV1.Rect
    var usableFrame: ProtocolV1.Rect
    var isMain: Bool
    var isActive: Bool

    init(
      identity: String,
      frame: ProtocolV1.Rect,
      usableFrame: ProtocolV1.Rect,
      isMain: Bool,
      isActive: Bool
    ) {
      self.identity = identity
      self.frame = frame
      self.usableFrame = usableFrame
      self.isMain = isMain
      self.isActive = isActive
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.identity)
      self.frame.writeBinary(to: &writer)
      self.usableFrame.writeBinary(to: &writer)
      writer.writeBool(self.isMain)
      writer.writeBool(self.isActive)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.identity = decoded0
      let decoded1 = try ProtocolV1.Rect(binaryReader: &reader)
      self.frame = decoded1
      let decoded2 = try ProtocolV1.Rect(binaryReader: &reader)
      self.usableFrame = decoded2
      let decoded3 = try reader.readBool()
      self.isMain = decoded3
      let decoded4 = try reader.readBool()
      self.isActive = decoded4
    }
  }

  /// One host-tracked application window with opaque window_id.
  struct HostWindowEntry: Sendable, Equatable, ProtocolV1BinaryCodable {
    var windowID: UInt64
    var pid: Int32
    var bundleID: String? = nil
    var appName: String? = nil
    var title: String? = nil
    var windowNumber: UInt32? = nil
    var frame: ProtocolV1.Rect
    var role: String? = nil
    var subrole: String? = nil
    var minimized: Bool
    var onActiveSpace: Bool

    init(
      windowID: UInt64,
      pid: Int32,
      bundleID: String? = nil,
      appName: String? = nil,
      title: String? = nil,
      windowNumber: UInt32? = nil,
      frame: ProtocolV1.Rect,
      role: String? = nil,
      subrole: String? = nil,
      minimized: Bool,
      onActiveSpace: Bool
    ) {
      self.windowID = windowID
      self.pid = pid
      self.bundleID = bundleID
      self.appName = appName
      self.title = title
      self.windowNumber = windowNumber
      self.frame = frame
      self.role = role
      self.subrole = subrole
      self.minimized = minimized
      self.onActiveSpace = onActiveSpace
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU64(self.windowID)
      writer.writeI32(self.pid)
      if let optVal2 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.appName {
        writer.writeU8(1)
        writer.writeString(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.title {
        writer.writeU8(1)
        writer.writeString(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.windowNumber {
        writer.writeU8(1)
        writer.writeU32(optVal5)
      } else {
        writer.writeU8(0)
      }
      self.frame.writeBinary(to: &writer)
      if let optVal7 = self.role {
        writer.writeU8(1)
        writer.writeString(optVal7)
      } else {
        writer.writeU8(0)
      }
      if let optVal8 = self.subrole {
        writer.writeU8(1)
        writer.writeString(optVal8)
      } else {
        writer.writeU8(0)
      }
      writer.writeBool(self.minimized)
      writer.writeBool(self.onActiveSpace)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU64()
      self.windowID = decoded0
      let decoded1 = try reader.readI32()
      self.pid = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.bundleID = decoded2
      let decoded3: String?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readString()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.appName = decoded3
      let decoded4: String?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readString()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.title = decoded4
      let decoded5: UInt32?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readU32()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.windowNumber = decoded5
      let decoded6 = try ProtocolV1.Rect(binaryReader: &reader)
      self.frame = decoded6
      let decoded7: String?
      if try reader.readOptionPresent() {
        let optVal7 = try reader.readString()
        decoded7 = optVal7
      } else {
        decoded7 = nil
      }
      self.role = decoded7
      let decoded8: String?
      if try reader.readOptionPresent() {
        let optVal8 = try reader.readString()
        decoded8 = optVal8
      } else {
        decoded8 = nil
      }
      self.subrole = decoded8
      let decoded9 = try reader.readBool()
      self.minimized = decoded9
      let decoded10 = try reader.readBool()
      self.onActiveSpace = decoded10
    }
  }

  /// One frame apply or park operation inside host.windows op='apply_batch'.
  struct HostWindowBatchOp: Sendable, Equatable, ProtocolV1BinaryCodable {
    var windowID: UInt64
    var park: Bool
    var frame: ProtocolV1.Rect? = nil
    var bounds: ProtocolV1.Rect? = nil
    var parkX: Double? = nil
    var parkY: Double? = nil

    init(
      windowID: UInt64,
      park: Bool,
      frame: ProtocolV1.Rect? = nil,
      bounds: ProtocolV1.Rect? = nil,
      parkX: Double? = nil,
      parkY: Double? = nil
    ) {
      self.windowID = windowID
      self.park = park
      self.frame = frame
      self.bounds = bounds
      self.parkX = parkX
      self.parkY = parkY
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU64(self.windowID)
      writer.writeBool(self.park)
      if let optVal2 = self.frame {
        writer.writeU8(1)
        optVal2.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.bounds {
        writer.writeU8(1)
        optVal3.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.parkX {
        writer.writeU8(1)
        writer.writeF64(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.parkY {
        writer.writeU8(1)
        writer.writeF64(optVal5)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readU64()
      self.windowID = decoded0
      let decoded1 = try reader.readBool()
      self.park = decoded1
      let decoded2: ProtocolV1.Rect?
      if try reader.readOptionPresent() {
        let optVal2 = try ProtocolV1.Rect(binaryReader: &reader)
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.frame = decoded2
      let decoded3: ProtocolV1.Rect?
      if try reader.readOptionPresent() {
        let optVal3 = try ProtocolV1.Rect(binaryReader: &reader)
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.bounds = decoded3
      let decoded4: Double?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readF64()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.parkX = decoded4
      let decoded5: Double?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readF64()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.parkY = decoded5
    }
  }

  /// One authored [[window_rules]] entry projected to plugins with the windows capability.
  struct HostWindowRule: Sendable, Equatable, ProtocolV1BinaryCodable {
    var bundleID: String? = nil
    var app: String? = nil
    var titleContains: String? = nil
    var role: String? = nil
    var subrole: String? = nil
    var floats: Bool? = nil
    var workspace: String? = nil
    var layout: String? = nil
    var movePosition: String? = nil
    var moveX: Double? = nil
    var moveY: Double? = nil
    var moveWidth: Double? = nil
    var moveHeight: Double? = nil
    var moveScreen: Int32? = nil

    init(
      bundleID: String? = nil,
      app: String? = nil,
      titleContains: String? = nil,
      role: String? = nil,
      subrole: String? = nil,
      floats: Bool? = nil,
      workspace: String? = nil,
      layout: String? = nil,
      movePosition: String? = nil,
      moveX: Double? = nil,
      moveY: Double? = nil,
      moveWidth: Double? = nil,
      moveHeight: Double? = nil,
      moveScreen: Int32? = nil
    ) {
      self.bundleID = bundleID
      self.app = app
      self.titleContains = titleContains
      self.role = role
      self.subrole = subrole
      self.floats = floats
      self.workspace = workspace
      self.layout = layout
      self.movePosition = movePosition
      self.moveX = moveX
      self.moveY = moveY
      self.moveWidth = moveWidth
      self.moveHeight = moveHeight
      self.moveScreen = moveScreen
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.app {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.titleContains {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.role {
        writer.writeU8(1)
        writer.writeString(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.subrole {
        writer.writeU8(1)
        writer.writeString(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.floats {
        writer.writeU8(1)
        writer.writeBool(optVal5)
      } else {
        writer.writeU8(0)
      }
      if let optVal6 = self.workspace {
        writer.writeU8(1)
        writer.writeString(optVal6)
      } else {
        writer.writeU8(0)
      }
      if let optVal7 = self.layout {
        writer.writeU8(1)
        writer.writeString(optVal7)
      } else {
        writer.writeU8(0)
      }
      if let optVal8 = self.movePosition {
        writer.writeU8(1)
        writer.writeString(optVal8)
      } else {
        writer.writeU8(0)
      }
      if let optVal9 = self.moveX {
        writer.writeU8(1)
        writer.writeF64(optVal9)
      } else {
        writer.writeU8(0)
      }
      if let optVal10 = self.moveY {
        writer.writeU8(1)
        writer.writeF64(optVal10)
      } else {
        writer.writeU8(0)
      }
      if let optVal11 = self.moveWidth {
        writer.writeU8(1)
        writer.writeF64(optVal11)
      } else {
        writer.writeU8(0)
      }
      if let optVal12 = self.moveHeight {
        writer.writeU8(1)
        writer.writeF64(optVal12)
      } else {
        writer.writeU8(0)
      }
      if let optVal13 = self.moveScreen {
        writer.writeU8(1)
        writer.writeI32(optVal13)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: String?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readString()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.bundleID = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.app = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.titleContains = decoded2
      let decoded3: String?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readString()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.role = decoded3
      let decoded4: String?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readString()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.subrole = decoded4
      let decoded5: Bool?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readBool()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.floats = decoded5
      let decoded6: String?
      if try reader.readOptionPresent() {
        let optVal6 = try reader.readString()
        decoded6 = optVal6
      } else {
        decoded6 = nil
      }
      self.workspace = decoded6
      let decoded7: String?
      if try reader.readOptionPresent() {
        let optVal7 = try reader.readString()
        decoded7 = optVal7
      } else {
        decoded7 = nil
      }
      self.layout = decoded7
      let decoded8: String?
      if try reader.readOptionPresent() {
        let optVal8 = try reader.readString()
        decoded8 = optVal8
      } else {
        decoded8 = nil
      }
      self.movePosition = decoded8
      let decoded9: Double?
      if try reader.readOptionPresent() {
        let optVal9 = try reader.readF64()
        decoded9 = optVal9
      } else {
        decoded9 = nil
      }
      self.moveX = decoded9
      let decoded10: Double?
      if try reader.readOptionPresent() {
        let optVal10 = try reader.readF64()
        decoded10 = optVal10
      } else {
        decoded10 = nil
      }
      self.moveY = decoded10
      let decoded11: Double?
      if try reader.readOptionPresent() {
        let optVal11 = try reader.readF64()
        decoded11 = optVal11
      } else {
        decoded11 = nil
      }
      self.moveWidth = decoded11
      let decoded12: Double?
      if try reader.readOptionPresent() {
        let optVal12 = try reader.readF64()
        decoded12 = optVal12
      } else {
        decoded12 = nil
      }
      self.moveHeight = decoded12
      let decoded13: Int32?
      if try reader.readOptionPresent() {
        let optVal13 = try reader.readI32()
        decoded13 = optVal13
      } else {
        decoded13 = nil
      }
      self.moveScreen = decoded13
    }
  }

  /// Parameters for plugin->host host.windows.
  enum HostWindowsParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case screens
    case list
    case focused
    case applyBatch(ops: [ProtocolV1.HostWindowBatchOp])
    case raise(windowID: UInt64, switcher: Bool?)
    case placeAppWindow(pid: Int32, frame: ProtocolV1.Rect, screenIdentity: String)
    case setManaged(active: Bool, windowIds: [UInt64])
    case windowRules

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .screens:
        writer.writeU8(0)
      case .list:
        writer.writeU8(1)
      case .focused:
        writer.writeU8(2)
      case .applyBatch(let ops):
        writer.writeU8(3)
        writer.writeU32(UInt32(ops.count))
        for elemV3F0 in ops {
          elemV3F0.writeBinary(to: &writer)
        }
      case .raise(let windowID, let switcher):
        writer.writeU8(4)
        writer.writeU64(windowID)
        if let optValV4F1 = switcher {
          writer.writeU8(1)
          writer.writeBool(optValV4F1)
        } else {
          writer.writeU8(0)
        }
      case .placeAppWindow(let pid, let frame, let screenIdentity):
        writer.writeU8(5)
        writer.writeI32(pid)
        frame.writeBinary(to: &writer)
        writer.writeString(screenIdentity)
      case .setManaged(let active, let windowIds):
        writer.writeU8(6)
        writer.writeBool(active)
        writer.writeU32(UInt32(windowIds.count))
        for elemV6F1 in windowIds {
          writer.writeU64(elemV6F1)
        }
      case .windowRules:
        writer.writeU8(7)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        self = .screens
      case 1:
        self = .list
      case 2:
        self = .focused
      case 3:
        let arrCountV3F0 = try reader.readCount(minElementBytes: 1)
        var arrBufV3F0: [ProtocolV1.HostWindowBatchOp] = []
        arrBufV3F0.reserveCapacity(arrCountV3F0)
        for _ in 0..<arrCountV3F0 {
          let arrItemV3F0 = try ProtocolV1.HostWindowBatchOp(binaryReader: &reader)
          arrBufV3F0.append(arrItemV3F0)
        }
        let valV3F0 = arrBufV3F0
        self = .applyBatch(ops: valV3F0)
      case 4:
        let valV4F0 = try reader.readU64()
        let valV4F1: Bool?
        if try reader.readOptionPresent() {
          let optValV4F1 = try reader.readBool()
          valV4F1 = optValV4F1
        } else {
          valV4F1 = nil
        }
        self = .raise(windowID: valV4F0, switcher: valV4F1)
      case 5:
        let valV5F0 = try reader.readI32()
        let valV5F1 = try ProtocolV1.Rect(binaryReader: &reader)
        let valV5F2 = try reader.readString()
        self = .placeAppWindow(pid: valV5F0, frame: valV5F1, screenIdentity: valV5F2)
      case 6:
        let valV6F0 = try reader.readBool()
        let arrCountV6F1 = try reader.readCount(minElementBytes: 1)
        var arrBufV6F1: [UInt64] = []
        arrBufV6F1.reserveCapacity(arrCountV6F1)
        for _ in 0..<arrCountV6F1 {
          let arrItemV6F1 = try reader.readU64()
          arrBufV6F1.append(arrItemV6F1)
        }
        let valV6F1 = arrBufV6F1
        self = .setManaged(active: valV6F0, windowIds: valV6F1)
      case 7:
        self = .windowRules
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Reply value for host.windows op='screens'.
  struct HostWindowsScreensReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var screens: [ProtocolV1.HostWindowScreen]

    init(screens: [ProtocolV1.HostWindowScreen]) {
      self.screens = screens
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.screens.count))
      for elem0 in self.screens {
        elem0.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HostWindowScreen] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HostWindowScreen(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.screens = decoded0
    }
  }

  /// Reply value for host.windows op='list'.
  struct HostWindowsListReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var windows: [ProtocolV1.HostWindowEntry]
    var focusedWindowID: UInt64? = nil

    init(windows: [ProtocolV1.HostWindowEntry], focusedWindowID: UInt64? = nil) {
      self.windows = windows
      self.focusedWindowID = focusedWindowID
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.windows.count))
      for elem0 in self.windows {
        elem0.writeBinary(to: &writer)
      }
      if let optVal1 = self.focusedWindowID {
        writer.writeU8(1)
        writer.writeU64(optVal1)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HostWindowEntry] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HostWindowEntry(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.windows = decoded0
      let decoded1: UInt64?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readU64()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.focusedWindowID = decoded1
    }
  }

  /// Reply value for host.windows op='focused'.
  struct HostWindowsFocusedReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var pid: Int32? = nil
    var bundleID: String? = nil
    var windowID: UInt64? = nil
    var windowNumber: UInt32? = nil
    var windowTitle: String? = nil
    var tabURL: String? = nil
    var tmuxTarget: String? = nil

    init(
      pid: Int32? = nil,
      bundleID: String? = nil,
      windowID: UInt64? = nil,
      windowNumber: UInt32? = nil,
      windowTitle: String? = nil,
      tabURL: String? = nil,
      tmuxTarget: String? = nil
    ) {
      self.pid = pid
      self.bundleID = bundleID
      self.windowID = windowID
      self.windowNumber = windowNumber
      self.windowTitle = windowTitle
      self.tabURL = tabURL
      self.tmuxTarget = tmuxTarget
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      if let optVal0 = self.pid {
        writer.writeU8(1)
        writer.writeI32(optVal0)
      } else {
        writer.writeU8(0)
      }
      if let optVal1 = self.bundleID {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.windowID {
        writer.writeU8(1)
        writer.writeU64(optVal2)
      } else {
        writer.writeU8(0)
      }
      if let optVal3 = self.windowNumber {
        writer.writeU8(1)
        writer.writeU32(optVal3)
      } else {
        writer.writeU8(0)
      }
      if let optVal4 = self.windowTitle {
        writer.writeU8(1)
        writer.writeString(optVal4)
      } else {
        writer.writeU8(0)
      }
      if let optVal5 = self.tabURL {
        writer.writeU8(1)
        writer.writeString(optVal5)
      } else {
        writer.writeU8(0)
      }
      if let optVal6 = self.tmuxTarget {
        writer.writeU8(1)
        writer.writeString(optVal6)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0: Int32?
      if try reader.readOptionPresent() {
        let optVal0 = try reader.readI32()
        decoded0 = optVal0
      } else {
        decoded0 = nil
      }
      self.pid = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.bundleID = decoded1
      let decoded2: UInt64?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readU64()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.windowID = decoded2
      let decoded3: UInt32?
      if try reader.readOptionPresent() {
        let optVal3 = try reader.readU32()
        decoded3 = optVal3
      } else {
        decoded3 = nil
      }
      self.windowNumber = decoded3
      let decoded4: String?
      if try reader.readOptionPresent() {
        let optVal4 = try reader.readString()
        decoded4 = optVal4
      } else {
        decoded4 = nil
      }
      self.windowTitle = decoded4
      let decoded5: String?
      if try reader.readOptionPresent() {
        let optVal5 = try reader.readString()
        decoded5 = optVal5
      } else {
        decoded5 = nil
      }
      self.tabURL = decoded5
      let decoded6: String?
      if try reader.readOptionPresent() {
        let optVal6 = try reader.readString()
        decoded6 = optVal6
      } else {
        decoded6 = nil
      }
      self.tmuxTarget = decoded6
    }
  }

  /// Reply value for host.windows op='place_app_window'.
  struct HostWindowsPlaceReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var placed: Bool
    var window: ProtocolV1.HostWindowEntry? = nil

    init(placed: Bool, window: ProtocolV1.HostWindowEntry? = nil) {
      self.placed = placed
      self.window = window
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBool(self.placed)
      if let optVal1 = self.window {
        writer.writeU8(1)
        optVal1.writeBinary(to: &writer)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBool()
      self.placed = decoded0
      let decoded1: ProtocolV1.HostWindowEntry?
      if try reader.readOptionPresent() {
        let optVal1 = try ProtocolV1.HostWindowEntry(binaryReader: &reader)
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.window = decoded1
    }
  }

  /// Reply value for host.windows op='window_rules'.
  struct HostWindowsRulesReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var rules: [ProtocolV1.HostWindowRule]

    init(rules: [ProtocolV1.HostWindowRule]) {
      self.rules = rules
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.rules.count))
      for elem0 in self.rules {
        elem0.writeBinary(to: &writer)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [ProtocolV1.HostWindowRule] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try ProtocolV1.HostWindowRule(binaryReader: &reader)
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.rules = decoded0
    }
  }

  /// Parameters for plugin->host host.navigate.
  struct HostNavigateParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var url: String

    init(url: String) {
      self.url = url
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.url)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.url = decoded0
    }
  }

  /// Reply value for plugin->host host.navigate.
  struct HostNavigateReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var handled: Bool

    init(handled: Bool) {
      self.handled = handled
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBool(self.handled)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBool()
      self.handled = decoded0
    }
  }

  /// Parameters for plugin->host host.notify.
  enum HostNotifyParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    case send(title: String, subtitle: String?, body: String?, sound: Bool?, id: String?)
    case clear(id: String?)

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      switch self {
      case .send(let title, let subtitle, let body, let sound, let id):
        writer.writeU8(0)
        writer.writeString(title)
        if let optValV0F1 = subtitle {
          writer.writeU8(1)
          writer.writeString(optValV0F1)
        } else {
          writer.writeU8(0)
        }
        if let optValV0F2 = body {
          writer.writeU8(1)
          writer.writeString(optValV0F2)
        } else {
          writer.writeU8(0)
        }
        if let optValV0F3 = sound {
          writer.writeU8(1)
          writer.writeBool(optValV0F3)
        } else {
          writer.writeU8(0)
        }
        if let optValV0F4 = id {
          writer.writeU8(1)
          writer.writeString(optValV0F4)
        } else {
          writer.writeU8(0)
        }
      case .clear(let id):
        writer.writeU8(1)
        if let optValV1F0 = id {
          writer.writeU8(1)
          writer.writeString(optValV1F0)
        } else {
          writer.writeU8(0)
        }
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let tag = try reader.readU8()
      switch tag {
      case 0:
        let valV0F0 = try reader.readString()
        let valV0F1: String?
        if try reader.readOptionPresent() {
          let optValV0F1 = try reader.readString()
          valV0F1 = optValV0F1
        } else {
          valV0F1 = nil
        }
        let valV0F2: String?
        if try reader.readOptionPresent() {
          let optValV0F2 = try reader.readString()
          valV0F2 = optValV0F2
        } else {
          valV0F2 = nil
        }
        let valV0F3: Bool?
        if try reader.readOptionPresent() {
          let optValV0F3 = try reader.readBool()
          valV0F3 = optValV0F3
        } else {
          valV0F3 = nil
        }
        let valV0F4: String?
        if try reader.readOptionPresent() {
          let optValV0F4 = try reader.readString()
          valV0F4 = optValV0F4
        } else {
          valV0F4 = nil
        }
        self = .send(title: valV0F0, subtitle: valV0F1, body: valV0F2, sound: valV0F3, id: valV0F4)
      case 1:
        let valV1F0: String?
        if try reader.readOptionPresent() {
          let optValV1F0 = try reader.readString()
          valV1F0 = optValV1F0
        } else {
          valV1F0 = nil
        }
        self = .clear(id: valV1F0)
      default:
        throw ProtocolV1BinaryError.invalidEnumTag(tag)
      }
    }
  }

  /// Parameters for plugin->host host.alert.
  struct HostAlertParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var title: String
    var value: String? = nil
    var style: String? = nil

    init(title: String, value: String? = nil, style: String? = nil) {
      self.title = title
      self.value = value
      self.style = style
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeString(self.title)
      if let optVal1 = self.value {
        writer.writeU8(1)
        writer.writeString(optVal1)
      } else {
        writer.writeU8(0)
      }
      if let optVal2 = self.style {
        writer.writeU8(1)
        writer.writeString(optVal2)
      } else {
        writer.writeU8(0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readString()
      self.title = decoded0
      let decoded1: String?
      if try reader.readOptionPresent() {
        let optVal1 = try reader.readString()
        decoded1 = optVal1
      } else {
        decoded1 = nil
      }
      self.value = decoded1
      let decoded2: String?
      if try reader.readOptionPresent() {
        let optVal2 = try reader.readString()
        decoded2 = optVal2
      } else {
        decoded2 = nil
      }
      self.style = decoded2
    }
  }

  /// Parameters for plugin->host host.command.
  struct HostCommandParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var argv: [String]

    init(argv: [String]) {
      self.argv = argv
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.argv.count))
      for elem0 in self.argv {
        writer.writeString(elem0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [String] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try reader.readString()
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.argv = decoded0
    }
  }

  /// Reply value for plugin->host host.command.
  struct HostCommandReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var ok: Bool
    var outcome: String

    init(ok: Bool, outcome: String) {
      self.ok = ok
      self.outcome = outcome
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeBool(self.ok)
      writer.writeString(self.outcome)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try reader.readBool()
      self.ok = decoded0
      let decoded1 = try reader.readString()
      self.outcome = decoded1
    }
  }

  /// Parameters for plugin->host host.status_eval.
  struct HostStatusEvalParams: Sendable, Equatable, ProtocolV1BinaryCodable {
    var templates: [String]

    init(templates: [String]) {
      self.templates = templates
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.templates.count))
      for elem0 in self.templates {
        writer.writeString(elem0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [String] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try reader.readString()
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.templates = decoded0
    }
  }

  /// Reply value for plugin->host host.status_eval.
  struct HostStatusEvalReply: Sendable, Equatable, ProtocolV1BinaryCodable {
    var values: [String]

    init(values: [String]) {
      self.values = values
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.values.count))
      for elem0 in self.values {
        writer.writeString(elem0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [String] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try reader.readString()
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.values = decoded0
    }
  }

  /// Payload for core:log_level.changed events.
  struct LogLevelChangedPayload: Sendable, Equatable, ProtocolV1BinaryCodable {
    var level: ProtocolV1.LogLevel

    init(level: ProtocolV1.LogLevel) {
      self.level = level
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      self.level.writeBinary(to: &writer)
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let decoded0 = try ProtocolV1.LogLevel(binaryReader: &reader)
      self.level = decoded0
    }
  }

  /// Payload for core:status.observed events.
  struct StatusObservedPayload: Sendable, Equatable, ProtocolV1BinaryCodable {
    var segments: [String]

    init(segments: [String]) {
      self.segments = segments
    }

    func writeBinary(to writer: inout ProtocolV1.BinaryWriter) {
      writer.writeU32(UInt32(self.segments.count))
      for elem0 in self.segments {
        writer.writeString(elem0)
      }
    }

    init(binaryReader reader: inout ProtocolV1.BinaryReader) throws {
      let arrCount0 = try reader.readCount(minElementBytes: 1)
      var arrBuf0: [String] = []
      arrBuf0.reserveCapacity(arrCount0)
      for _ in 0..<arrCount0 {
        let arrItem0 = try reader.readString()
        arrBuf0.append(arrItem0)
      }
      let decoded0 = arrBuf0
      self.segments = decoded0
    }
  }

}

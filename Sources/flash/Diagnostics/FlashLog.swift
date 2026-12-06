import Darwin
import Foundation
import Synchronization
import os

/// Single sink for the app's diagnostics. Every emitted line is one
/// compact JSON object, written to stderr and appended to
/// `~/Library/Logs/Flash/flash.log`.
///
/// The calling thread only decides whether the record passes and builds the
/// record value; JSON encoding, the stderr write, and the file append all run
/// on one background I/O queue so the input hot path never blocks on a
/// `write(2)`. A suppressed call costs one atomic load (no lock on macOS 15+)
/// and no allocation: the message autoclosure is not evaluated and the default
/// `source` is derived from `StaticString` literals only for records that pass.
enum FlashLog {
  /// Severity ordering. The configured `minLevel` is the floor —
  /// messages below it are dropped before any string interpolation
  /// runs (autoclosure args stay un-evaluated).
  enum Level: Int, Comparable, Sendable {
    case trace = 0
    case debug = 1
    case info = 2
    case warn = 3
    case error = 4
    case fatal = 5

    static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

    var name: String {
      switch self {
      case .trace: return "trace"
      case .debug: return "debug"
      case .info: return "info"
      case .warn: return "warn"
      case .error: return "error"
      case .fatal: return "fatal"
      }
    }

    /// Permissive parser — accepts the canonical lowercase names
    /// plus `warning` (synonym for `warn`) since both spellings
    /// turn up in other tools' configs.
    static func parse(_ s: String) -> Level? {
      switch s.lowercased() {
      case "trace": return .trace
      case "debug": return .debug
      case "info": return .info
      case "warn", "warning": return .warn
      case "error": return .error
      case "fatal": return .fatal
      default: return nil
      }
    }
  }

  struct Record: Sendable {
    var level: Level
    var source: String
    var message: String
    var fields: [String: String]
    var pid: Int
    var timeUnixMs: Int64
    /// The interaction this line belongs to (`Trace`), when there is one.
    var trace: String? = nil

    var jsonObject: [String: Any] {
      var object: [String: Any] = [
        "level": level.name,
        "message": message,
        "pid": pid,
        "source": source,
        "time_unix_ms": timeUnixMs,
      ]
      if !fields.isEmpty {
        object["fields"] = fields
      }
      if let trace {
        object["trace"] = trace
      }
      return object
    }
  }

  typealias Sink = (Record) -> Void
  /// A consumer that receives each record alongside its already-encoded
  /// compact JSON object (without trailing newline) on `ioQueue`, sharing the
  /// single `JSONSerialization` pass with stderr and file output.
  typealias EncodedSink = (_ record: Record, _ jsonObject: Data) -> Void

  /// An in-memory consumer (the HTTP inspector, tests) and the lowest level it
  /// takes; `nil` follows the configured level, so the inspector never forces
  /// trace messages on hot paths to be built.
  private struct SinkEntry {
    var minLevel: Level?
    var sink: Sink
  }

  private struct EncodedSinkEntry {
    var minLevel: Level?
    var sink: EncodedSink
  }

  private static let lock = NSLock()
  /// Guarded by `lock`.
  nonisolated(unsafe) private static var minLevel: Level = .info
  /// Lowest level currently reaching either the log file or any sink, mirrored
  /// into a lock-free atomic on macOS 15+ so suppressed log sites return
  /// without taking `lock`.
  @available(macOS 15.0, *)
  private static let atomicEffectiveMinLevel = Atomic<Int32>(Int32(Level.info.rawValue))
  private static let fallbackEffectiveMinLevel = OSAllocatedUnfairLock<Int32>(
    initialState: Int32(Level.info.rawValue))
  /// The last state `changed(_:to:)` saw per key. Guarded by `lock`.
  nonisolated(unsafe) private static var conditionStates: [String: String] = [:]
  nonisolated(unsafe) private static var sinks: [UUID: SinkEntry] = [:]
  nonisolated(unsafe) private static var encodedSinks: [UUID: EncodedSinkEntry] = [:]
  nonisolated(unsafe) private static var levelObservers: [UUID: @Sendable (Level) -> Void] = [:]
  private static let pid = Int(getpid())
  /// Serial queue owning every byte of log output (stderr and file).
  private static let ioQueue = DispatchQueue(label: "flash.log.io", qos: .utility)
  static let defaultLogFileURL: URL? = {
    guard NSClassFromString("XCTestCase") == nil else { return nil }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/Flash/flash.log")
  }()
  private static let fileWriter = defaultLogFileURL.map {
    FlashLogFileWriter(url: $0, queue: ioQueue)
  }

  @inline(__always)
  private static func loadEffectiveMinLevel() -> Int32 {
    if #available(macOS 15.0, *) {
      return atomicEffectiveMinLevel.load(ordering: .acquiring)
    }
    return fallbackEffectiveMinLevel.withLock { $0 }
  }

  /// Under `lock`: publish `min(minLevel, min of explicit sink minLevels)`.
  private static func updateEffectiveMinLevelLocked() {
    var lowest = minLevel
    for entry in sinks.values {
      if let sinkMin = entry.minLevel, sinkMin < lowest {
        lowest = sinkMin
      }
    }
    for entry in encodedSinks.values {
      if let sinkMin = entry.minLevel, sinkMin < lowest {
        lowest = sinkMin
      }
    }
    let raw = Int32(lowest.rawValue)
    if #available(macOS 15.0, *) {
      atomicEffectiveMinLevel.store(raw, ordering: .releasing)
    } else {
      fallbackEffectiveMinLevel.withLock { $0 = raw }
    }
  }

  /// Whether `level` currently reaches the log file or a sink. Diagnostic-only
  /// machinery (pipeline summaries, request tracing) uses this to
  /// stay off entirely when nothing would read its output.
  static func wouldEmit(_ level: Level) -> Bool {
    Int32(level.rawValue) >= loadEffectiveMinLevel()
  }

  static var currentLevel: Level {
    lock.lock()
    defer { lock.unlock() }
    return minLevel
  }

  static func setLevel(_ level: Level) {
    lock.lock()
    let changed = minLevel != level
    minLevel = level
    updateEffectiveMinLevelLocked()
    let observers = changed ? Array(levelObservers.values) : []
    lock.unlock()
    for observer in observers {
      observer(level)
    }
  }

  static func addLevelObserver(_ observer: @escaping @Sendable (Level) -> Void) -> UUID {
    let id = UUID()
    lock.lock()
    levelObservers[id] = observer
    lock.unlock()
    return id
  }

  static func removeLevelObserver(_ id: UUID) {
    lock.lock()
    levelObservers.removeValue(forKey: id)
    lock.unlock()
  }

  /// `minLevel: nil` follows the configured level.
  static func addSink(minLevel: Level? = .trace, _ sink: @escaping Sink) -> UUID {
    let id = UUID()
    lock.lock()
    sinks[id] = SinkEntry(minLevel: minLevel, sink: sink)
    updateEffectiveMinLevelLocked()
    lock.unlock()
    return id
  }

  static func removeSink(_ id: UUID) {
    lock.lock()
    sinks.removeValue(forKey: id)
    updateEffectiveMinLevelLocked()
    lock.unlock()
  }

  /// `minLevel: nil` follows the configured level. Delivered on `ioQueue`
  /// with the single encoded JSON object bytes shared with stderr and disk.
  static func addEncodedSink(minLevel: Level? = .trace, _ sink: @escaping EncodedSink) -> UUID {
    let id = UUID()
    lock.lock()
    encodedSinks[id] = EncodedSinkEntry(minLevel: minLevel, sink: sink)
    updateEffectiveMinLevelLocked()
    lock.unlock()
    return id
  }

  static func removeEncodedSink(_ id: UUID) {
    lock.lock()
    encodedSinks.removeValue(forKey: id)
    updateEffectiveMinLevelLocked()
    lock.unlock()
  }

  /// Block until every record emitted so far has been written out.
  static func flush() {
    ioQueue.sync {}
  }

  static func coreSource(fileID: StaticString, function: StaticString) -> String {
    let fileID = fileID.description
    let file = fileID.split(separator: "/").last.map(String.init) ?? fileID
    return "core:\(file).\(function)"
  }

  /// Whether `state` differs from the last one recorded under `key`, which
  /// it then becomes. A condition that persists across many events warns
  /// when it starts or changes and logs its repeats a level lower, so it
  /// never storms (`docs/observability.md`); recording its cleared state
  /// lets the next occurrence warn again.
  static func changed(_ key: String, to state: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard conditionStates[key] != state else { return false }
    conditionStates[key] = state
    return true
  }

  /// A line at a level chosen at run time.
  static func log(
    _ level: Level,
    _ message: @autoclosure () -> String,
    fields: @autoclosure () -> [String: String] = [:],
    source: String? = nil,
    fileID: StaticString = #fileID,
    function: StaticString = #function
  ) {
    emit(level, source: source, fileID: fileID, function: function, fields: fields, message)
  }

  static func debug(
    _ message: @autoclosure () -> String,
    fields: @autoclosure () -> [String: String] = [:],
    source: String? = nil,
    fileID: StaticString = #fileID,
    function: StaticString = #function
  ) {
    emit(.debug, source: source, fileID: fileID, function: function, fields: fields, message)
  }
  static func trace(
    _ message: @autoclosure () -> String,
    fields: @autoclosure () -> [String: String] = [:],
    source: String? = nil,
    fileID: StaticString = #fileID,
    function: StaticString = #function
  ) {
    emit(.trace, source: source, fileID: fileID, function: function, fields: fields, message)
  }
  static func info(
    _ message: @autoclosure () -> String,
    fields: @autoclosure () -> [String: String] = [:],
    source: String? = nil,
    fileID: StaticString = #fileID,
    function: StaticString = #function
  ) {
    emit(.info, source: source, fileID: fileID, function: function, fields: fields, message)
  }
  static func warn(
    _ message: @autoclosure () -> String,
    fields: @autoclosure () -> [String: String] = [:],
    source: String? = nil,
    fileID: StaticString = #fileID,
    function: StaticString = #function
  ) {
    emit(.warn, source: source, fileID: fileID, function: function, fields: fields, message)
  }
  static func error(
    _ message: @autoclosure () -> String,
    fields: @autoclosure () -> [String: String] = [:],
    source: String? = nil,
    fileID: StaticString = #fileID,
    function: StaticString = #function
  ) {
    emit(.error, source: source, fileID: fileID, function: function, fields: fields, message)
  }
  /// A line from, or about, plugin `pluginID`. `trace` is the interaction
  /// it serves when known off the main thread (a plugin echoes it back).
  static func plugin(
    _ level: Level,
    pluginID: String,
    message: @autoclosure () -> String,
    fields: @autoclosure () -> [String: String] = [:],
    trace: String? = nil
  ) {
    emit(
      level, source: nil, sourceBuilder: { "plugin:\(pluginID)" }, fileID: #fileID,
      function: #function, fields: fields, trace: trace, message)
  }

  private static func emit(
    _ level: Level,
    source: String?,
    sourceBuilder: (() -> String)? = nil,
    fileID: StaticString,
    function: StaticString,
    fields: () -> [String: String],
    trace: String? = nil,
    _ message: () -> String
  ) {
    guard Int32(level.rawValue) >= loadEffectiveMinLevel() else { return }
    lock.lock()
    let pass = level >= minLevel
    let receivers: [Sink] =
      sinks.isEmpty
      ? []
      : sinks.values.compactMap { level >= ($0.minLevel ?? minLevel) ? $0.sink : nil }
    let encodedReceivers: [EncodedSink] =
      encodedSinks.isEmpty
      ? []
      : encodedSinks.values.compactMap { level >= ($0.minLevel ?? minLevel) ? $0.sink : nil }
    lock.unlock()
    guard pass || !receivers.isEmpty || !encodedReceivers.isEmpty else { return }
    let record = Record(
      level: level,
      source: source ?? sourceBuilder?() ?? coreSource(fileID: fileID, function: function),
      message: message(),
      fields: fields(),
      pid: pid,
      timeUnixMs: Int64((Date().timeIntervalSince1970 * 1000).rounded()),
      trace: trace ?? Trace.current?.text)
    for sink in receivers {
      sink(record)
    }
    guard pass || !encodedReceivers.isEmpty else { return }
    // Sinks execute serially on `ioQueue` alone.
    nonisolated(unsafe) let queuedEncodedReceivers = encodedReceivers
    ioQueue.async {
      let line = jsonLineData(record)
      if !queuedEncodedReceivers.isEmpty {
        let jsonObject = line.last == 0x0A ? line.dropLast() : line
        for sink in queuedEncodedReceivers {
          sink(record, jsonObject)
        }
      }
      guard pass else { return }
      line.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        _ = fwrite(base, 1, bytes.count, stderr)
      }
      fileWriter?.writeOnQueue(line)
    }
  }

  /// One newline-terminated JSON object, encoded exactly once.
  static func jsonLineData(_ record: Record) -> Data {
    let object = record.jsonObject
    guard
      var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    else {
      return Data(
        "{\"level\":\"error\",\"message\":\"log serialization failed\",\"source\":\"core:FlashLog\"}\n"
          .utf8)
    }
    data.append(0x0A)
    return data
  }

}

/// `@unchecked Sendable`: all mutable state (`handle`, `removalWatch`,
/// `bytesWritten`) is confined to `queue`.
final class FlashLogFileWriter: @unchecked Sendable {
  private let url: URL
  private let rotationByteLimit: UInt64
  private let rotationKeep: Int
  private let queue: DispatchQueue
  private var handle: FileHandle?
  /// Watches the open file for leaving its path: a cleaner deleting the logs
  /// directory or moving the file away, and this writer's own rotation.
  private var removalWatch: DispatchSourceFileSystemObject?
  private var bytesWritten: UInt64 = 0

  init(
    url: URL,
    rotationByteLimit: UInt64 = 10 * 1024 * 1024,
    rotationKeep: Int = 3,
    queue: DispatchQueue = DispatchQueue(label: "flash.log.write", qos: .utility)
  ) {
    precondition(rotationByteLimit > 0 && rotationKeep > 0)
    self.url = url
    self.rotationByteLimit = rotationByteLimit
    self.rotationKeep = rotationKeep
    self.queue = queue
  }

  func append(_ data: Data) {
    queue.async { [self] in
      writeOnQueue(data)
    }
  }

  /// Append from a block already running on this writer's queue.
  func writeOnQueue(_ data: Data) {
    dispatchPrecondition(condition: .onQueue(queue))
    openIfNeeded()
    guard let handle else { return }
    do { try handle.write(contentsOf: data) } catch { return }
    bytesWritten &+= UInt64(data.count)
    if bytesWritten >= rotationByteLimit { rotate() }
  }

  func flush() { queue.sync {} }

  private func openIfNeeded() {
    guard handle == nil else { return }
    let fm = FileManager.default
    try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { return }
    let opened = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    handle = opened
    let attributes = try? fm.attributesOfItem(atPath: url.path)
    bytesWritten = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    // A file that leaves its path takes every later line with it until the
    // process ends, so drop it then: the next line recreates the file (and
    // its directory) at the path. The descriptor closes only once the watch
    // is cancelled, and an old watch never closes a newer file.
    let watch = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor, eventMask: [.delete, .rename, .revoke], queue: queue)
    watch.setEventHandler { [weak self, weak watch] in
      guard let self, let watch, self.removalWatch === watch else { return }
      self.closeHandle()
    }
    watch.setCancelHandler { try? opened.close() }
    removalWatch = watch
    watch.resume()
  }

  private func closeHandle() {
    handle = nil
    removalWatch?.cancel()
    removalWatch = nil
  }

  private func rotate() {
    let fm = FileManager.default
    let base = url.deletingLastPathComponent()
    let name = url.lastPathComponent
    let oldest = base.appendingPathComponent("\(name).\(rotationKeep)")
    try? fm.removeItem(at: oldest)
    for index in stride(from: rotationKeep - 1, through: 1, by: -1) {
      let from = base.appendingPathComponent("\(name).\(index)")
      let to = base.appendingPathComponent("\(name).\(index + 1)")
      try? fm.moveItem(at: from, to: to)
    }
    do {
      try fm.moveItem(at: url, to: base.appendingPathComponent("\(name).1"))
    } catch {
      bytesWritten = 0
      return
    }
    closeHandle()
    openIfNeeded()
  }
}

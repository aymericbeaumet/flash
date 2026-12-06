import Foundation
import XCTest

@testable import flash

final class FlashLogTests: XCTestCase {
  private func temporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-log-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return directory
  }

  private func record(_ id: Int) -> Data { Data("{\"id\":\(id)}\n".utf8) }

  private func identifiers(in files: [URL]) throws -> [Int] {
    try files.flatMap { file in
      try Data(contentsOf: file).split(separator: 10).map { line in
        let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Int]
        return try XCTUnwrap(object?["id"])
      }
    }
  }

  func testXCTestDisablesDefaultFileOutputAndKeepsInMemorySinks() {
    XCTAssertNil(FlashLog.defaultLogFileURL)
    let emitted = expectation(description: "isolated in-memory log")
    let sink = FlashLog.addSink { record in
      guard record.source == "core:FlashLogTests" else { return }
      XCTAssertEqual(record.message, "isolated log test")
      emitted.fulfill()
    }
    defer { FlashLog.removeSink(sink) }
    FlashLog.info("isolated log test", source: "core:FlashLogTests")
    wait(for: [emitted], timeout: 1)
  }

  func testSuppressedLevelLeavesMessageUnevaluated() {
    FlashLog.setLevel(.info)
    var evaluated = false
    func message() -> String {
      evaluated = true
      return "never formatted"
    }
    FlashLog.trace(message())
    FlashLog.debug(message())
    XCTAssertFalse(evaluated)
    FlashLog.warn(message())
    XCTAssertTrue(evaluated)
    FlashLog.flush()
  }

  func testSuppressedLevelLeavesFieldsUnevaluated() {
    FlashLog.setLevel(.info)
    var evaluated = false
    func fields() -> [String: String] {
      evaluated = true
      return ["k": "v"]
    }
    FlashLog.debug("never formatted", fields: fields())
    XCTAssertFalse(evaluated)
    FlashLog.flush()
  }

  /// A sink following the configured level doesn't turn lower levels on,
  /// so an open inspector never forces trace messages to be built.
  func testASinkFollowingTheConfiguredLevelKeepsLowerLevelsOff() {
    FlashLog.setLevel(.info)
    var received: [String] = []
    let sink = FlashLog.addSink(minLevel: nil) { received.append($0.message) }
    defer { FlashLog.removeSink(sink) }
    XCTAssertFalse(FlashLog.wouldEmit(.debug))
    var evaluated = false
    func message() -> String {
      evaluated = true
      return "debug"
    }
    FlashLog.debug(message())
    XCTAssertFalse(evaluated)
    FlashLog.info("info reaches the sink")
    XCTAssertEqual(received, ["info reaches the sink"])
    FlashLog.flush()
  }

  /// The atomic `effectiveMinLevel` tracks `setLevel`, `addSink`, and
  /// `removeSink` accurately, keeping suppressed `FlashLog.plugin` calls
  /// un-evaluated and letting explicit lower-level sinks receive their records.
  func testAtomicEffectiveMinLevelTracksLevelAndSinks() {
    defer { FlashLog.setLevel(.info) }
    FlashLog.setLevel(.warn)
    XCTAssertFalse(FlashLog.wouldEmit(.info))
    XCTAssertTrue(FlashLog.wouldEmit(.warn))

    var pluginEvaluated = false
    func pluginMessage() -> String {
      pluginEvaluated = true
      return "suppressed"
    }
    FlashLog.plugin(.info, pluginID: "demo", message: pluginMessage())
    XCTAssertFalse(pluginEvaluated)

    // A sink following the configured level leaves effectiveMinLevel at warn.
    let followingSink = FlashLog.addSink(minLevel: nil) { _ in }
    XCTAssertFalse(FlashLog.wouldEmit(.info))

    var received: [String] = []
    let debugSink = FlashLog.addSink(minLevel: .debug) { record in
      guard record.source == "plugin:demo" else { return }
      received.append(record.message)
    }
    XCTAssertFalse(FlashLog.wouldEmit(.trace))
    XCTAssertTrue(FlashLog.wouldEmit(.debug))
    FlashLog.plugin(.debug, pluginID: "demo", message: "reached debug sink")
    XCTAssertEqual(received, ["reached debug sink"])

    FlashLog.removeSink(debugSink)
    FlashLog.removeSink(followingSink)
    XCTAssertFalse(FlashLog.wouldEmit(.debug))
    XCTAssertFalse(FlashLog.wouldEmit(.info))
    XCTAssertTrue(FlashLog.wouldEmit(.warn))
    FlashLog.flush()
  }

  func testDefaultSourceNamesTheCallSite() {
    let emitted = expectation(description: "call-site source")
    let sink = FlashLog.addSink { record in
      guard record.message == "call-site source" else { return }
      XCTAssertEqual(
        record.source, "core:FlashLogTests.swift.testDefaultSourceNamesTheCallSite()")
      emitted.fulfill()
    }
    defer { FlashLog.removeSink(sink) }
    FlashLog.info("call-site source")
    wait(for: [emitted], timeout: 1)
  }

  func testJSONLineIsNewlineTerminatedAndSorted() throws {
    let record = FlashLog.Record(
      level: .info, source: "core:test", message: "m", fields: ["k": "v"], pid: 7,
      timeUnixMs: 42)
    let line = FlashLog.jsonLineData(record)
    XCTAssertEqual(line.last, 0x0A)
    let object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
    XCTAssertEqual(object["message"] as? String, "m")
    XCTAssertEqual((object["fields"] as? [String: String])?["k"], "v")
    XCTAssertTrue(String(decoding: line, as: UTF8.self).hasPrefix("{\"fields\""))
  }

  func testEncodedSinkReceivesPreEncodedJSONObjectWithoutTrailingNewline() throws {
    let previous = FlashLog.currentLevel
    FlashLog.setLevel(.info)
    defer { FlashLog.setLevel(previous) }

    var captured: (FlashLog.Record, Data)?
    let sinkID = FlashLog.addEncodedSink(minLevel: nil) { record, data in
      guard record.source == "core:FlashLogEncodedTest" else { return }
      captured = (record, data)
    }
    defer { FlashLog.removeEncodedSink(sinkID) }

    XCTAssertFalse(FlashLog.wouldEmit(.debug))
    FlashLog.info("encoded once", fields: ["a": "1"], source: "core:FlashLogEncodedTest")
    FlashLog.flush()

    let (record, data) = try XCTUnwrap(captured)
    XCTAssertNotEqual(data.last, 0x0A)
    XCTAssertEqual(data, FlashLog.jsonLineData(record).dropLast())
  }

  func testQueuedRecordsSurviveRepeatedRotation() throws {
    let directory = try temporaryDirectory()
    let writer = FlashLogFileWriter(
      url: directory.appendingPathComponent("flash.log"),
      rotationByteLimit: 80, rotationKeep: 100)
    for id in 0..<200 { writer.append(record(id)) }
    writer.flush()
    let files = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    XCTAssertGreaterThan(files.count, 2)
    XCTAssertEqual(try identifiers(in: files).sorted(), Array(0..<200))
  }

  /// A cleaner deleting the log's directory, or moving the log away, under a
  /// running writer: the lines that follow recreate it at its path instead of
  /// going to a file no path reaches.
  func testADeletedOrMovedLogIsRecreatedAtItsPath() throws {
    let directory = try temporaryDirectory()
    let logs = directory.appendingPathComponent("Logs")
    let url = logs.appendingPathComponent("flash.log")
    let writer = FlashLogFileWriter(url: url)
    writer.append(record(0))
    writer.flush()
    XCTAssertEqual(try identifiers(in: [url]), [0])

    try FileManager.default.removeItem(at: logs)
    let afterDelete = try appendUntilRecreated(writer, at: url, from: 1)
    XCTAssertEqual(try identifiers(in: [url]).last, afterDelete)

    try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent("moved.log"))
    let afterMove = try appendUntilRecreated(writer, at: url, from: 1_000)
    XCTAssertEqual(try identifiers(in: [url]).last, afterMove)
  }

  /// Append one record per check until `url` exists again; the last one
  /// appended.
  private func appendUntilRecreated(
    _ writer: FlashLogFileWriter, at url: URL, from first: Int
  ) throws -> Int {
    var next = first
    let recreated = expectation(
      for: NSPredicate { [self] _, _ in
        writer.append(record(next))
        writer.flush()
        next += 1
        return FileManager.default.fileExists(atPath: url.path)
      }, evaluatedWith: nil)
    wait(for: [recreated], timeout: 5)
    return next - 1
  }

  func testIndependentConcurrentWritersAppendWithoutOverwriting() throws {
    let directory = try temporaryDirectory()
    let url = directory.appendingPathComponent("flash.log")
    try record(-1).write(to: url)
    let writers = (0..<4).map { _ in FlashLogFileWriter(url: url) }
    DispatchQueue.concurrentPerform(iterations: 400) { id in
      writers[id % writers.count].append(record(id))
    }
    for writer in writers { writer.flush() }
    XCTAssertEqual(try identifiers(in: [url]).sorted(), Array(-1..<400))
  }
}

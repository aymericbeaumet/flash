import Darwin
import FlashCore
import XCTest

@testable import flash

/// Plugin diagnostics stay truthful and bounded: CPU time in real units,
/// stderr as capped, rate-limited lines, and malformed Protocol v1 replies
/// still extracting `callID` from the 16-byte binary header so the caller
/// fails fast instead of timing out.
final class PluginDiagnosticsTests: XCTestCase {
  func testRusageTicksConvertToNanoseconds() {
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    let ticks: UInt64 = 24_000_000
    XCTAssertEqual(
      MachTime.nanoseconds(fromTicks: ticks),
      ticks * UInt64(timebase.numer) / UInt64(timebase.denom))
    XCTAssertEqual(MachTime.nanoseconds(fromTicks: .max), .max)
  }

  func testStderrIsSplitIntoCappedLines() {
    var lines = PluginStderrLines()
    XCTAssertEqual(lines.append(Data("partial".utf8), now: 1).lines, [])
    XCTAssertEqual(
      lines.append(Data(" line\nnext\n\n".utf8), now: 2).lines, ["partial line", "next"])
    let long = Data(repeating: UInt8(ascii: "x"), count: PluginStderrLines.maxLineBytes + 10)
    let output = lines.append(long, now: 3)
    XCTAssertEqual(output.lines.count, 1)
    XCTAssertTrue(output.lines[0].hasSuffix("…"))
    XCTAssertEqual(output.lines[0].count, PluginStderrLines.maxLineBytes + 1)
  }

  func testStderrFloodsAreCountedNotLogged() {
    var lines = PluginStderrLines()
    let flood = Data(String(repeating: "boom\n", count: 50).utf8)
    let first = lines.append(flood, now: 1)
    XCTAssertEqual(first.lines.count, PluginStderrLines.maxLines)
    XCTAssertEqual(first.suppressed, 0)
    let nextWindow = lines.append(Data("again\n".utf8), now: 1 + PluginStderrLines.windowNs)
    XCTAssertEqual(nextWindow.suppressed, 50 - PluginStderrLines.maxLines)
    XCTAssertEqual(nextWindow.lines, ["again"])
  }

  func testMalformedReplyStillExtractsCallIDFromBinaryHeader() throws {
    let pair = try PluginSocketTransport.makeSocketPair()
    defer { Darwin.close(pair.childFD) }

    let lock = NSLock()
    nonisolated(unsafe) var malformed: [(reason: String, callID: UInt64?)] = []
    let receivedAll = expectation(description: "received 3 malformed frames")
    receivedAll.expectedFulfillmentCount = 3

    let connection = PluginChildConnection.attach(hostFD: pair.hostFD, label: "diag-test") {
      event in
      if case .malformedFrame(let reason, let callID) = event {
        lock.lock()
        malformed.append((reason: reason, callID: callID))
        lock.unlock()
        receivedAll.fulfill()
      }
    }
    defer { connection.closeTransport() }

    func writeRawFrame(
      kind: ProtocolV1.FrameKind, methodTag: UInt8, callID: UInt64, payload: Data
    ) {
      let header = ProtocolV1.FrameHeader(
        payloadLength: UInt32(payload.count), flags: 0, kind: kind, methodTag: methodTag,
        callID: callID)
      let bytes = Array(PluginSocketFrame(header: header, payload: payload).wireData())
      bytes.withUnsafeBufferPointer { buf in
        var offset = 0
        while offset < buf.count {
          let written = Darwin.write(pair.childFD, buf.baseAddress! + offset, buf.count - offset)
          if written <= 0 { break }
          offset += written
        }
      }
    }

    // Blank replyError message fails semantic validation while preserving callID=5 from header.
    writeRawFrame(
      kind: .replyError, methodTag: ProtocolV1.MethodTag.perform.rawValue, callID: 5,
      payload: ProtocolV1.ReplyErrorPayload(message: "   ").encodeBinary())

    // Truncated binary replyError payload fails binary decode while preserving callID=9.
    writeRawFrame(
      kind: .replyError, methodTag: ProtocolV1.MethodTag.itemsQuery.rawValue, callID: 9,
      payload: Data([0xFF, 0xFF, 0xFF, 0xFF]))

    // Malformed call frame must not attribute a reply callID (callID == nil).
    writeRawFrame(
      kind: .call, methodTag: ProtocolV1.MethodTag.hostOpen.rawValue, callID: 7,
      payload: Data([0x01]))

    wait(for: [receivedAll], timeout: 5)
    lock.lock()
    defer { lock.unlock() }
    XCTAssertEqual(malformed.count, 3)
    XCTAssertEqual(malformed[0].callID, 5)
    XCTAssertEqual(malformed[1].callID, 9)
    XCTAssertNil(malformed[2].callID)
  }

  func testRunningApplicationsSignatureIgnoresOrderAndNames() {
    let a: [[String: Any]] = [
      ["pid": 2, "bundle_id": "b", "localized_name": "B"],
      ["pid": 1, "bundle_id": "a", "localized_name": "A"],
    ]
    let reordered: [[String: Any]] = [
      ["pid": 1, "bundle_id": "a", "localized_name": "Renamed"],
      ["pid": 2, "bundle_id": "b", "localized_name": "B"],
    ]
    XCTAssertEqual(
      PluginManager.runningApplicationsSignature(a),
      PluginManager.runningApplicationsSignature(reordered))
    XCTAssertNotEqual(
      PluginManager.runningApplicationsSignature(a),
      PluginManager.runningApplicationsSignature(Array(a.prefix(1))))
  }

  func testAFailedSourceCommandKeepsItsReasonAndSource() {
    let result = SourceCommandResult.failed(reason: "tmux command failed").attributed(
      to: "plugin:tmux")
    XCTAssertEqual(result.disposition, .failed)
    XCTAssertEqual(result.failureReason, "tmux command failed")
    XCTAssertEqual(result.source, "plugin:tmux")
  }
}

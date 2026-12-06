import Foundation
import XCTest

@testable import flash

/// Verifies Protocol v1 zero-AST binary encoding/decoding bit-for-bit against
/// `protocol/conformance.json`, exercises `BinaryMetadataReader` (`FLSHMETA` v1)
/// against both synthetic envelopes and live built Rust binaries, and verifies
/// `RustPluginBuilder`'s `otool -L` system-library audit.
final class ProtocolV1BinaryCodecTests: XCTestCase {
  private func hexBytes(_ hex: String) -> Data {
    let cleaned = hex.replacingOccurrences(of: " ", with: "")
    var data = Data(capacity: cleaned.count / 2)
    var idx = cleaned.startIndex
    while idx < cleaned.endIndex {
      let next = cleaned.index(idx, offsetBy: 2)
      data.append(UInt8(cleaned[idx..<next], radix: 16)!)
      idx = next
    }
    return data
  }

  private func conformance() throws -> [String: Any] {
    let url = TestPaths.repoRoot.appendingPathComponent("protocol/conformance.json")
    let data = try Data(contentsOf: url)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  // MARK: - Bit-for-bit binary payload parity with Rust

  func testConformanceBinaryPayloadsMatchExactBytes() throws {
    let corpus = try conformance()
    let payloads = try XCTUnwrap(corpus["binary_payloads"] as? [String: String])

    // 1. PluginMountParams
    let mountParams = ProtocolV1.PluginMountParams(
      protocolVersion: 1,
      logLevel: .info,
      config: ["refresh_seconds": .int(30)],
      snapshot: nil,
      hostContext: nil)
    let mountParamsHex = try XCTUnwrap(payloads["plugin_mount_params_hex"])
    XCTAssertEqual(mountParams.encodeBinary(), hexBytes(mountParamsHex))
    XCTAssertEqual(
      try ProtocolV1.PluginMountParams.decodeBinary(hexBytes(mountParamsHex)), mountParams)

    // 2. PluginMountReply
    let mountReply = ProtocolV1.PluginMountReply(ok: true, protocolVersion: 1, pluginID: "probe")
    let mountReplyHex = try XCTUnwrap(payloads["plugin_mount_reply_hex"])
    XCTAssertEqual(mountReply.encodeBinary(), hexBytes(mountReplyHex))
    XCTAssertEqual(
      try ProtocolV1.PluginMountReply.decodeBinary(hexBytes(mountReplyHex)), mountReply)

    // 3. ItemsQueryParams
    let queryParams = ProtocolV1.ItemsQueryParams(source: nil, query: "=2+2", scoped: true)
    let queryParamsHex = try XCTUnwrap(payloads["items_query_params_hex"])
    XCTAssertEqual(queryParams.encodeBinary(), hexBytes(queryParamsHex))
    XCTAssertEqual(
      try ProtocolV1.ItemsQueryParams.decodeBinary(hexBytes(queryParamsHex)), queryParams)

    // 4. ItemsQueryReply
    let queryReply = ProtocolV1.ItemsQueryReply(items: [
      ProtocolV1.Item(
        id: "calc:result",
        source: nil,
        title: "4",
        subtitle: "2 + 2",
        url: nil,
        metadata: nil,
        effect: .copyText(text: "4"),
        confirm: nil,
        priority: .important,
        order: 7,
        icon: .terminal,
        frecencyKey: nil,
        variants: nil)
    ])
    let queryReplyHex = try XCTUnwrap(payloads["items_query_reply_hex"])
    XCTAssertEqual(queryReply.encodeBinary(), hexBytes(queryReplyHex))
    XCTAssertEqual(
      try ProtocolV1.ItemsQueryReply.decodeBinary(hexBytes(queryReplyHex)), queryReply)

    // 5. HintsValidateParams
    let validateParams = ProtocolV1.HintsValidateParams(
      bundleID: "com.mitchellh.ghostty",
      pid: 1234,
      frontWindowFrame: ProtocolV1.Rect(x: 10, y: 20, width: 800, height: 600),
      targetID: "pane:%0",
      displayScale: 2.0)
    let validateParamsHex = try XCTUnwrap(payloads["hints_validate_params_hex"])
    XCTAssertEqual(validateParams.encodeBinary(), hexBytes(validateParamsHex))
    XCTAssertEqual(
      try ProtocolV1.HintsValidateParams.decodeBinary(hexBytes(validateParamsHex)), validateParams)

    // 6. HintsValidateReply
    let validateReply = ProtocolV1.HintsValidateReply(
      valid: true,
      frame: ProtocolV1.Rect(x: 12, y: 24, width: 400, height: 300))
    let validateReplyHex = try XCTUnwrap(payloads["hints_validate_reply_hex"])
    XCTAssertEqual(validateReply.encodeBinary(), hexBytes(validateReplyHex))
    XCTAssertEqual(
      try ProtocolV1.HintsValidateReply.decodeBinary(hexBytes(validateReplyHex)), validateReply)

    // 7. AxColumnarSnapshot
    let axSnapshot = ProtocolV1.AxColumnarSnapshot(
      pid: 42,
      handles: [1],
      roles: ["AXButton"],
      titles: ["OK"],
      frames: [nil],
      parents: [-1],
      enabled: [true],
      extra: nil)
    let axHex = try XCTUnwrap(payloads["ax_columnar_snapshot_hex"])
    XCTAssertEqual(axSnapshot.encodeBinary(), hexBytes(axHex))
    XCTAssertEqual(try ProtocolV1.AxColumnarSnapshot.decodeBinary(hexBytes(axHex)), axSnapshot)
  }

  // MARK: - ProtocolV1Value edge cases & malformed input rejection

  func testProtocolV1ValueRoundTripsAllVariantsAndRejectsMalformedInputs() throws {
    let sample = ProtocolV1Value.object([
      "null": .null,
      "bool": .bool(true),
      "int": .int(-9_000_000_000),
      "uint": .uint(18_000_000_000_000),
      "double": .double(3.141592653589793),
      "string": .string("hello ⚡️"),
      "bytes": .bytes(Data([0x00, 0xFF, 0x89, 0x50])),
      "array": .array([.int(1), .string("two"), .bool(false)]),
    ])
    let bytes = sample.encodeBinary()
    XCTAssertEqual(try ProtocolV1Value.decodeBinary(bytes), sample)

    // Trailing byte must be rejected.
    var trailing = bytes
    trailing.append(0x00)
    XCTAssertThrowsError(try ProtocolV1Value.decodeBinary(trailing))

    // Truncated input must be rejected.
    XCTAssertThrowsError(try ProtocolV1Value.decodeBinary(bytes.dropLast()))

    // Invalid type tag must be rejected.
    XCTAssertThrowsError(try ProtocolV1Value.decodeBinary(Data([0xFF])))

    // Duplicate map keys must be rejected.
    var dupWriter = ProtocolV1.BinaryWriter()
    dupWriter.writeU8(8)  // object
    dupWriter.writeU32(2)
    dupWriter.writeString("k")
    ProtocolV1Value.int(1).writeBinary(to: &dupWriter)
    dupWriter.writeString("k")
    ProtocolV1Value.int(2).writeBinary(to: &dupWriter)
    XCTAssertThrowsError(try ProtocolV1Value.decodeBinary(dupWriter.finish()))

    // Nesting beyond maxNestingDepth (64) must be rejected.
    var deep = ProtocolV1Value.null
    for _ in 0..<70 {
      deep = .array([deep])
    }
    XCTAssertThrowsError(try ProtocolV1Value.decodeBinary(deep.encodeBinary()))
  }

  // MARK: - BinaryMetadataReader (FLSHMETA v1)

  func testBinaryMetadataReaderSyntheticUniversalAndTamperDetection() throws {
    let manifestJSON = Data(
      """
      {
        "id": "demo",
        "name": "Demo",
        "version": "1.0.0",
        "description": "Embedded metadata test",
        "binary": "flash-plugin-demo"
      }
      """.utf8)
    let envelope = BinaryMetadataReader.encodeEnvelope(payload: manifestJSON)

    // Simulate a universal Mach-O binary containing leading garbage, a false
    // magic header, and two slices containing the valid envelope.
    var synthetic = Data(repeating: 0xCE, count: 128)
    synthetic.append(contentsOf: BinaryMetadataReader.magic)  // decoy magic
    synthetic.append(Data([0x09, 0x00, 0x00, 0x00]))  // bad version
    synthetic.append(Data(repeating: 0xAA, count: 64))
    synthetic.append(envelope)
    synthetic.append(Data(repeating: 0xBB, count: 32))
    synthetic.append(envelope)

    let extracted = try BinaryMetadataReader.extractPayload(from: Array(synthetic))
    XCTAssertEqual(extracted, manifestJSON)
    let decoded = try PluginManifest.decode(data: extracted)
    XCTAssertEqual(decoded.id, "demo")
    XCTAssertEqual(decoded.binary, "flash-plugin-demo")

    // Tampered payload fails SHA-256 verification.
    var tampered = Array(envelope)
    tampered[BinaryMetadataReader.headerBytes + 2] ^= 0x01
    XCTAssertThrowsError(try BinaryMetadataReader.extractPayload(from: tampered)) { error in
      XCTAssertEqual(error as? BinaryMetadataReader.ReadError, .checksumMismatch)
    }

    // Corrupt trailer fails validation.
    var badTrailer = Array(envelope)
    badTrailer[badTrailer.count - 1] ^= 0xFF
    XCTAssertThrowsError(try BinaryMetadataReader.extractPayload(from: badTrailer)) { error in
      XCTAssertEqual(error as? BinaryMetadataReader.ReadError, .invalidTrailer)
    }

    // Unsupported flags fail validation.
    let badFlags = BinaryMetadataReader.encodeEnvelope(payload: manifestJSON, flags: 1)
    XCTAssertThrowsError(try BinaryMetadataReader.extractPayload(from: Array(badFlags))) { error in
      XCTAssertEqual(error as? BinaryMetadataReader.ReadError, .unsupportedFlags(1))
    }

    // Unsupported version fails validation.
    let badVer = BinaryMetadataReader.encodeEnvelope(payload: manifestJSON, version: 2)
    XCTAssertThrowsError(try BinaryMetadataReader.extractPayload(from: Array(badVer))) { error in
      XCTAssertEqual(error as? BinaryMetadataReader.ReadError, .unsupportedVersion(2))
    }
  }

  func testBinaryMetadataReaderAndRustPluginBuilderAuditLiveBuiltPluginBinary() throws {
    let caffeinateDir = TestPaths.repoRoot.appendingPathComponent("Plugins/caffeinate")
    let binaryURL = caffeinateDir.appendingPathComponent("flash-plugin-caffeinate")
    try XCTSkipUnless(
      FileManager.default.isExecutableFile(atPath: binaryURL.path),
      "Plugins/caffeinate/flash-plugin-caffeinate not built")

    // 1. Live embedded FLSHMETA v1 matches manifest.json on disk.
    let diskManifest = try PluginManifest.load(from: caffeinateDir)
    let embeddedManifest = try BinaryMetadataReader.readManifest(fromBinaryURL: binaryURL)
    XCTAssertEqual(embeddedManifest, diskManifest)

    // 2. PluginManifest.load(from:) falls back to embedded FLSHMETA when manifest.json is absent.
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-embedded-only-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.copyItem(
      at: binaryURL, to: temp.appendingPathComponent("flash-plugin-caffeinate"))
    let fallbackLoaded = try PluginManifest.load(from: temp)
    XCTAssertEqual(fallbackLoaded, diskManifest)

    // 3. RustPluginBuilder.auditBinary verifies system-libraries-only linkage and SHA-256.
    let audit = try RustPluginBuilder.auditBinary(at: binaryURL)
    XCTAssertEqual(audit.sha256.count, 64)
    XCTAssertFalse(audit.linkedLibraries.isEmpty)
    XCTAssertTrue(
      audit.linkedLibraries.allSatisfy {
        $0.hasPrefix("/System/Library/") || $0.hasPrefix("/usr/lib/")
      })
  }

  func testRustPluginBuilderOtoolLibraryValidation() throws {
    let sampleOtool = """
      /path/to/flash-plugin-demo:
      \t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1351.0.0)
      \t/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation (compatibility version 150.0.0)
      """
    let parsed = RustPluginBuilder.parseOtoolLibraries(sampleOtool)
    XCTAssertEqual(
      parsed,
      [
        "/usr/lib/libSystem.B.dylib",
        "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation",
      ])
    XCTAssertNoThrow(try RustPluginBuilder.validateLinkedLibraries(parsed))

    for forbidden in [
      "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib",
      "@rpath/libcustom.dylib",
      "/usr/local/lib/libfoo.dylib",
    ] {
      XCTAssertThrowsError(
        try RustPluginBuilder.validateLinkedLibraries(parsed + [forbidden])
      ) { error in
        XCTAssertEqual(
          error as? RustPluginBuilder.BuildError, .disallowedDynamicLibrary(forbidden))
      }
    }
  }

  // MARK: - Zero-AST encode/decode latency sanity

  func testZeroASTBinaryEncodeDecode100ItemsLatency() throws {
    let items: [ProtocolV1.Item] = (0..<100).map { i in
      ProtocolV1.Item(
        id: "item-\(i)",
        source: "bench",
        title: "Result item \(i) with realistic title text",
        subtitle: "Secondary detail \(i)",
        url: "https://example.com/item/\(i)",
        metadata: ["k": "v\(i)"],
        effect: .copyText(text: "value-\(i)"),
        confirm: nil,
        priority: .normal,
        order: UInt32(i),
        icon: .terminal,
        frecencyKey: nil,
        variants: nil)
    }
    let reply = ProtocolV1.ItemsQueryReply(items: items)
    // Warm up once, then measure 20 round-trips.
    _ = try ProtocolV1.ItemsQueryReply.decodeBinary(reply.encodeBinary())
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<20 {
      let bytes = reply.encodeBinary()
      let decoded = try ProtocolV1.ItemsQueryReply.decodeBinary(bytes)
      XCTAssertEqual(decoded.items.count, 100)
    }
    let avgMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 20.0 / 1_000_000.0
    XCTAssertLessThan(
      avgMs, 5.0,
      String(format: "zero-AST 100-item binary round-trip averaged %.3f ms", avgMs))
  }
}

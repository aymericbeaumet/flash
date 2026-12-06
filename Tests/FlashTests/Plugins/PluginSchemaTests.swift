import AppKit
import FlashCore
import XCTest

@testable import flash

/// Pins `protocol/v1.json` and `protocol/conformance.json` against the Swift
/// Protocol v1 wire codec, manifest validator, and host RPC handlers.
final class PluginSchemaTests: XCTestCase {
  private static let root = TestPaths.repoRoot

  private func loadJSON(_ relativePath: String) throws -> [String: Any] {
    let data = try Data(contentsOf: Self.root.appendingPathComponent(relativePath))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private func decodeHex(_ hex: String) throws -> Data {
    XCTAssertEqual(hex.count % 2, 0, "hex string must have even length")
    var bytes: [UInt8] = []
    bytes.reserveCapacity(hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      let byte = try XCTUnwrap(UInt8(hex[index..<next], radix: 16), "invalid hex byte")
      bytes.append(byte)
      index = next
    }
    return Data(bytes)
  }

  func testProtocolV1SpecMatchesGeneratedSwiftConstants() throws {
    let spec = try loadJSON("protocol/v1.json")
    XCTAssertEqual(spec["protocol_version"] as? Int, ProtocolV1.version)
    XCTAssertEqual(spec["protocol_version"] as? Int, PluginProtocol.version)

    let methods = try XCTUnwrap(spec["methods"] as? [String: Any])
    let hostToPlugin = Set((methods["host_to_plugin"] as? [String: Any])?.keys ?? [:].keys)
    let pluginToHost = Set((methods["plugin_to_host"] as? [String: Any])?.keys ?? [:].keys)
    XCTAssertEqual(
      hostToPlugin,
      [
        ProtocolV1.Methods.HostToPlugin.pluginMount,
        ProtocolV1.Methods.HostToPlugin.ping,
        ProtocolV1.Methods.HostToPlugin.itemsQuery,
        ProtocolV1.Methods.HostToPlugin.hintsCollect,
        ProtocolV1.Methods.HostToPlugin.hintsTextGrid,
        ProtocolV1.Methods.HostToPlugin.hintsValidate,
        ProtocolV1.Methods.HostToPlugin.perform,
        ProtocolV1.Methods.HostToPlugin.pluginSnapshot,
        ProtocolV1.Methods.HostToPlugin.doctorCheck,
        ProtocolV1.Methods.HostToPlugin.serviceCall,
      ])
    XCTAssertEqual(
      pluginToHost,
      [
        ProtocolV1.Methods.PluginToHost.hostOpen,
        ProtocolV1.Methods.PluginToHost.hostFetch,
        ProtocolV1.Methods.PluginToHost.hostApp,
        ProtocolV1.Methods.PluginToHost.hostAX,
        ProtocolV1.Methods.PluginToHost.hostAE,
        ProtocolV1.Methods.PluginToHost.hostWifi,
        ProtocolV1.Methods.PluginToHost.hostPower,
        ProtocolV1.Methods.PluginToHost.hostProcessTable,
        ProtocolV1.Methods.PluginToHost.hostHardware,
        ProtocolV1.Methods.PluginToHost.hostInput,
        ProtocolV1.Methods.PluginToHost.hostSystem,
        ProtocolV1.Methods.PluginToHost.hostAudio,
        ProtocolV1.Methods.PluginToHost.hostAppItems,
        ProtocolV1.Methods.PluginToHost.hostCalendar,
        ProtocolV1.Methods.PluginToHost.hostProcessSignal,
        ProtocolV1.Methods.PluginToHost.hostServiceCall,
        ProtocolV1.Methods.PluginToHost.hostEmit,
        ProtocolV1.Methods.PluginToHost.hostStatusRead,
        ProtocolV1.Methods.PluginToHost.hostClipboard,
        ProtocolV1.Methods.PluginToHost.hostWindows,
        ProtocolV1.Methods.PluginToHost.hostNavigate,
        ProtocolV1.Methods.PluginToHost.hostNotify,
        ProtocolV1.Methods.PluginToHost.hostAlert,
        ProtocolV1.Methods.PluginToHost.hostCommand,
        ProtocolV1.Methods.PluginToHost.hostStatusEval,
      ])
  }

  func testAllConformanceValidAndInvalidVectorsMatchSwiftDecoder() throws {
    let doc = try loadJSON("protocol/conformance.json")
    XCTAssertEqual(doc["protocol_version"] as? Int, ProtocolV1.version)
    let framing = try XCTUnwrap(doc["framing"] as? [String: Any])
    let valid = try XCTUnwrap(framing["valid"] as? [[String: Any]])
    let invalid = try XCTUnwrap(framing["invalid"] as? [[String: Any]])
    XCTAssertGreaterThanOrEqual(valid.count, 16)
    XCTAssertGreaterThanOrEqual(invalid.count, 15)

    for entry in valid {
      let name = try XCTUnwrap(entry["name"] as? String)
      let wireHex = try XCTUnwrap(entry["wire_hex"] as? String)
      let wireBytes = try decodeHex(wireHex)

      var reader = PluginFrameReader()
      let outputs = reader.append(wireBytes)
      XCTAssertFalse(reader.poisoned, "valid vector poisoned reader: \(name)")
      XCTAssertEqual(reader.bufferedBytes, 0, "valid vector left trailing bytes: \(name)")
      guard outputs.count == 1, case .frame(let socketFrame) = outputs[0] else {
        XCTFail("expected single frame for \(name), got \(outputs)")
        continue
      }
      if let expectedCallID = entry["call_id"] as? NSNumber {
        XCTAssertEqual(socketFrame.header.callID, expectedCallID.uint64Value, name)
      }
      if let expectedMethod = entry["method"] as? String {
        XCTAssertEqual(
          ProtocolV1.MethodTag(rawValue: socketFrame.header.methodTag)?.wireName,
          expectedMethod, name)
      }

      let decoded = try PluginWireCodec.decodeFrame(socketFrame, strictConformance: true)
      let reencoded = try PluginWireCodec.encodeFrame(decoded)
      XCTAssertEqual(reencoded.wireData(), wireBytes, "bit-exact round-trip mismatch for \(name)")
      let redecoded = try PluginWireCodec.decodeFrame(reencoded, strictConformance: true)
      XCTAssertEqual(decoded, redecoded, "decoded round-trip mismatch for \(name)")
    }

    for entry in invalid {
      let name = try XCTUnwrap(entry["name"] as? String)
      let wireHex = try XCTUnwrap(entry["wire_hex"] as? String)
      let reason = try XCTUnwrap(entry["reason"] as? String)
      let wireBytes = try decodeHex(wireHex)

      var reader = PluginFrameReader()
      let outputs = reader.append(wireBytes)
      if reason == "truncated_header" || reason == "truncated_payload" {
        XCTAssertTrue(outputs.isEmpty, "truncated vector must not emit frame: \(name)")
        XCTAssertGreaterThan(reader.bufferedBytes, 0, name)
        if reason == "truncated_header" {
          XCTAssertThrowsError(
            try ProtocolV1.FrameHeader.decodeBytes(Array(wireBytes)),
            "truncated header must throw: \(name)")
        } else {
          let header = try ProtocolV1.FrameHeader.decodeBytes(Array(wireBytes))
          let partialPayload = Data(wireBytes.dropFirst(ProtocolV1.FrameHeader.byteCount))
          XCTAssertLessThan(partialPayload.count, Int(header.payloadLength), name)
        }
      } else {
        XCTAssertTrue(reader.poisoned, "invalid vector must poison reader: \(name)")
        guard outputs.count == 1, case .invalidFrame = outputs[0] else {
          XCTFail("expected single .invalidFrame for \(name), got \(outputs)")
          continue
        }
      }
    }

    let binaryPayloads = try XCTUnwrap(doc["binary_payloads"] as? [String: String])
    func assertRoundTrip<T: ProtocolV1BinaryCodable>(_ key: String, as type: T.Type) throws {
      let bytes = try decodeHex(try XCTUnwrap(binaryPayloads[key], "missing \(key)"))
      let decoded = try type.decodeBinary(bytes)
      XCTAssertEqual(decoded.encodeBinary(), bytes, "binary payload round-trip mismatch: \(key)")
    }
    try assertRoundTrip("plugin_mount_params_hex", as: ProtocolV1.PluginMountParams.self)
    try assertRoundTrip("plugin_mount_reply_hex", as: ProtocolV1.PluginMountReply.self)
    try assertRoundTrip("items_query_params_hex", as: ProtocolV1.ItemsQueryParams.self)
    try assertRoundTrip("items_query_reply_hex", as: ProtocolV1.ItemsQueryReply.self)
    try assertRoundTrip("hints_validate_params_hex", as: ProtocolV1.HintsValidateParams.self)
    try assertRoundTrip("hints_validate_reply_hex", as: ProtocolV1.HintsValidateReply.self)
    try assertRoundTrip("ax_columnar_snapshot_hex", as: ProtocolV1.AxColumnarSnapshot.self)
  }

  func testManifestBinaryAndDataPackValidationRules() throws {
    func decode(_ json: String) throws -> PluginManifest {
      let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(json.utf8))
      try manifest.validate()
      return manifest
    }

    // Pure DataPack (no binary).
    let pack = try decode(
      """
      { "id": "pack", "name": "Pack", "version": "1.0.0", "description": "data pack",
        "own_text_editing": ["com.example.ed"] }
      """)
    XCTAssertTrue(pack.isDataPack)
    XCTAssertFalse(pack.hasRuntimeProcess)
    XCTAssertEqual(pack.activation, .manifestOnly)

    // Sandboxed standalone binary manifest.
    let sandboxed = try decode(
      """
      { "id": "sb", "name": "SB", "version": "1.0.0", "description": "binary",
        "binary": "flash-plugin-sb", "status": ["state"] }
      """)
    XCTAssertFalse(sandboxed.isDataPack)
    XCTAssertEqual(sandboxed.binary, "flash-plugin-sb")
    XCTAssertNotNil(sandboxed.sandboxSpec)

    // Unsandboxed (host) standalone binary manifest.
    let host = try decode(
      """
      { "id": "hw", "name": "HW", "version": "1.0.0", "description": "host binary",
        "binary": "flash-plugin-hw", "sandbox": false, "status": ["state"] }
      """)
    XCTAssertEqual(host.binary, "flash-plugin-hw")
    XCTAssertNil(host.sandboxSpec)

    // Mixed pushed + live sources of one pull mode are accepted.
    let mixed = try decode(
      """
      { "id": "mix", "name": "Mix", "version": "1.0.0", "description": "mixed",
        "binary": "flash-plugin-mix",
        "sources": [
          { "name": "mix.tabs", "type": "tabs", "kind": "locations" },
          { "name": "mix.history", "type": "history", "live": "per_scope" }
        ] }
      """)
    XCTAssertEqual(mixed.pushedSources, ["mix.tabs"])
    XCTAssertEqual(mixed.liveSources, .perScope)
    XCTAssertFalse(mixed.isLiveBound)
    XCTAssertEqual(mixed.activation, .resident)

    // Mixed live pull modes (`per_scope` + `per_query`) are allowed identically to core sources.
    let mixedLive = try decode(
      """
      { "id": "ml", "name": "M", "version": "1.0.0", "description": "x",
        "binary": "flash-plugin-ml",
        "sources": [
          { "name": "a.x", "type": "history", "live": "per_scope" },
          { "name": "a.y", "type": "bookmarks", "live": "per_query" }
        ] }
      """)
    XCTAssertEqual(mixedLive.sources.map(\.live), [.perScope, .perQuery])

    // Obsolete `worker`/`dylib`/`exec`/`install`/`codec` fields and invalid `binary` declarations
    // must be rejected.
    for invalid in [
      #"{ "id": "w1", "name": "W", "version": "1.0.0", "description": "x", "worker": "sandboxed" }"#,
      #"{ "id": "w2", "name": "W", "version": "1.0.0", "description": "x", "dylib": "libflash_plugin_w2.dylib" }"#,
      #"{ "id": "w3", "name": "W", "version": "1.0.0", "description": "x", "exec": ["./a"] }"#,
      #"{ "id": "w4", "name": "W", "version": "1.0.0", "description": "x", "install": "true" }"#,
      // Retired `codec` field is rejected for both standalone binaries and data packs.
      #"{ "id": "sa", "name": "SA", "version": "1.0.0", "description": "x", "binary": "flash-plugin-sa", "codec": "json" }"#,
      #"{ "id": "sb2", "name": "SB", "version": "1.0.0", "description": "x", "binary": "flash-plugin-sb", "codec": "binary" }"#,
      #"{ "id": "dc", "name": "D", "version": "1.0.0", "description": "x", "codec": "json" }"#,
      // Invalid binary filenames (traversal, absolute path, subdir, dot segments, empty).
      #"{ "id": "d1", "name": "D", "version": "1.0.0", "description": "x", "binary": "../escape" }"#,
      #"{ "id": "d2", "name": "D", "version": "1.0.0", "description": "x", "binary": "/usr/bin/true" }"#,
      #"{ "id": "d3", "name": "D", "version": "1.0.0", "description": "x", "binary": "sub/bin" }"#,
      #"{ "id": "d4", "name": "D", "version": "1.0.0", "description": "x", "binary": "." }"#,
      #"{ "id": "d5", "name": "D", "version": "1.0.0", "description": "x", "binary": ".." }"#,
      #"{ "id": "d6", "name": "D", "version": "1.0.0", "description": "x", "binary": "" }"#,
      // Bang specifying both `source` and `type`.
      #"{ "id": "bt", "name": "B", "version": "1.0.0", "description": "x", "binary": "flash-plugin-bt", "sources": [{ "name": "bt.x", "type": "history", "live": "per_scope" }], "bangs": [{ "token": "bt", "source": "bt.x", "type": "history" }] }"#,
    ] {
      XCTAssertThrowsError(try decode(invalid), invalid)
    }
  }

  func testHostRPCEnforcesCapabilitiesAndStrictParamsForAllMethods() throws {
    let rpc = PluginHostRPC()

    func invoke(_ method: ProtocolV1.MethodTag, _ params: Data) -> ProtocolV1.ReplyOutcome {
      let done = expectation(description: method.wireName)
      nonisolated(unsafe) var result: ProtocolV1.ReplyOutcome?
      rpc.handleHostRequest(
        method: method, params: params, pluginID: "unprivileged",
        capabilities: [], scope: PluginHostRequestScope(isCurrent: { true })
      ) { outcome in
        result = outcome
        done.fulfill()
      }
      wait(for: [done], timeout: 5)
      return result ?? .error("no reply")
    }

    let calls: [(ProtocolV1.MethodTag, Data)] = [
      (
        .hostOpen,
        ProtocolV1.HostOpenParams(url: "https://example.com").encodeBinary()
      ),
      (
        .hostFetch,
        ProtocolV1.HostFetchParams(url: "https://example.com").encodeBinary()
      ),
      (
        .hostApp,
        ProtocolV1.HostAppParams.focused.encodeBinary()
      ),
      (
        .hostAX,
        ProtocolV1.HostAxParams.snapshot(
          root: .windows, pid: 1, follow: nil, collect: nil, pruneRoles: nil, maxNodes: nil
        ).encodeBinary()
      ),
      (
        .hostAE,
        ProtocolV1.HostAeParams.shortcutsList(timeoutMs: nil).encodeBinary()
      ),
      (
        .hostWifi,
        ProtocolV1.HostWifiParams().encodeBinary()
      ),
      (
        .hostPower,
        ProtocolV1.HostPowerParams.acquire(seconds: 60).encodeBinary()
      ),
      (
        .hostProcessTable,
        ProtocolV1.HostProcessTableParams.parents.encodeBinary()
      ),
      (
        .hostHardware,
        ProtocolV1.HostHardwareParams.cpu.encodeBinary()
      ),
    ]

    for (method, params) in calls {
      let outcome = invoke(method, params)
      if case .error(let msg) = outcome {
        XCTAssertTrue(
          msg.contains("capability"), "\(method.wireName) expected capability denial, got \(msg)")
      } else {
        XCTFail("\(method.wireName) must fail when capability is missing, got \(outcome)")
      }
    }
  }
}

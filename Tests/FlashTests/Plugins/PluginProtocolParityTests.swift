import AppKit
import FlashCore
import Foundation
import XCTest

@testable import flash

/// Verifies Protocol v1 host constants and runtime codec against the single
/// source of truth in `protocol/v1.json` and `protocol/conformance.json`.
final class PluginProtocolParityTests: XCTestCase {
  private var repoRoot: URL {
    TestPaths.repoRoot
  }

  private func spec() throws -> [String: Any] {
    let data = try Data(contentsOf: repoRoot.appendingPathComponent("protocol/v1.json"))
    return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private func conformance() throws -> [String: Any] {
    let data = try Data(contentsOf: repoRoot.appendingPathComponent("protocol/conformance.json"))
    return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  func testProtocolVersionAndConstantsMatchV1Spec() throws {
    let spec = try spec()
    XCTAssertEqual(spec["protocol_version"] as? Int, PluginProtocol.version)
    XCTAssertEqual(PluginProtocol.version, 1)

    let deadlines = try XCTUnwrap(spec["deadlines_ms"] as? [String: Any])
    XCTAssertEqual(deadlines["startup"] as? Int, PluginProtocol.startupDeadlineMs)
    XCTAssertEqual(deadlines["query"] as? Int, PluginProtocol.queryDeadlineMs)
    XCTAssertEqual(deadlines["hints"] as? Int, PluginProtocol.hintsDeadlineMs)
    XCTAssertEqual(deadlines["text_grid"] as? Int, PluginProtocol.textGridDeadlineMs)
    XCTAssertEqual(deadlines["search"] as? Int, PluginProtocol.searchDeadlineMs)
    XCTAssertEqual(deadlines["perform"] as? Int, PluginProtocol.performDeadlineMs)
    XCTAssertEqual(deadlines["ping"] as? Int, PluginProtocol.pingDeadlineMs)
    XCTAssertEqual(deadlines["idle_before_ping"] as? Int, PluginProtocol.idleBeforePingMs)
    XCTAssertEqual(deadlines["shutdown_grace"] as? Int, PluginProtocol.shutdownGraceMs)
    XCTAssertEqual(deadlines["snapshot"] as? Int, PluginProtocol.snapshotDeadlineMs)
    XCTAssertEqual(deadlines["doctor"] as? Int, PluginProtocol.doctorDeadlineMs)
    XCTAssertEqual(
      Config().plugins.startupTimeoutSeconds * 1_000, PluginProtocol.startupDeadlineMs)

    let quotas = try XCTUnwrap(spec["quotas"] as? [String: Any])
    XCTAssertEqual(quotas["frame_bytes"] as? Int, PluginProtocol.maxFrameBytes)
    XCTAssertEqual(quotas["snapshot_bytes"] as? Int, PluginProtocol.maxSnapshotBytes)
    XCTAssertEqual(quotas["catalog_rows"] as? Int, PluginProtocol.maxCatalogRows)
    XCTAssertEqual(quotas["catalog_bytes"] as? Int, PluginProtocol.maxCatalogBytes)
    XCTAssertEqual(quotas["id_bytes"] as? Int, PluginProtocol.maxIDBytes)
    XCTAssertEqual(quotas["title_bytes"] as? Int, PluginProtocol.maxTitleBytes)
    XCTAssertEqual(quotas["url_bytes"] as? Int, PluginProtocol.maxURLBytes)
    XCTAssertEqual(quotas["metadata_entries"] as? Int, PluginProtocol.maxMetadataEntries)
    XCTAssertEqual(quotas["metadata_key_bytes"] as? Int, PluginProtocol.maxMetadataKeyBytes)
    XCTAssertEqual(quotas["metadata_value_bytes"] as? Int, PluginProtocol.maxMetadataValueBytes)
    XCTAssertEqual(quotas["effect_text_bytes"] as? Int, PluginProtocol.maxEffectTextBytes)
    XCTAssertEqual(quotas["answers"] as? Int, PluginProtocol.maxAnswers)
    XCTAssertEqual(quotas["answers_bytes"] as? Int, PluginProtocol.maxAnswersBytes)
    XCTAssertEqual(quotas["answer_field_bytes"] as? Int, PluginProtocol.maxAnswerFieldBytes)
    XCTAssertEqual(quotas["fetch_response_bytes"] as? Int, PluginProtocol.maxFetchResponseBytes)
    XCTAssertEqual(quotas["fetch_timeout_ms"] as? Int, PluginProtocol.fetchTimeoutMs)
    XCTAssertEqual(
      quotas["fetch_response_bytes_max"] as? Int, PluginProtocol.fetchResponseBytesCeiling)
    XCTAssertEqual(quotas["fetch_timeout_ms_max"] as? Int, PluginProtocol.fetchTimeoutMsCeiling)
    XCTAssertEqual(quotas["text_grid_dimension"] as? Int, PluginProtocol.maxTextGridDimension)
    XCTAssertEqual(quotas["inline_preview_bytes"] as? Int, PluginProtocol.maxInlinePreviewBytes)
    XCTAssertEqual(quotas["alert_title_bytes"] as? Int, PluginProtocol.maxAlertTitleBytes)
    XCTAssertEqual(quotas["alert_value_bytes"] as? Int, PluginProtocol.maxAlertValueBytes)
    XCTAssertEqual(quotas["confirm_bytes"] as? Int, PluginProtocol.maxConfirmBytes)
    XCTAssertEqual(quotas["patch_max_ops"] as? Int, PluginProtocol.maxPatchOps)
    XCTAssertEqual(quotas["sub_max_rules"] as? Int, PluginProtocol.maxSubRules)
    XCTAssertEqual(quotas["post_keys_max_chords"] as? Int, PluginProtocol.maxPostKeysChords)
  }

  func testTransportTimersCapabilitiesAndErrorsMatchV1Spec() throws {
    let spec = try spec()

    let limits = try XCTUnwrap(spec["transport_limits"] as? [String: Any])
    XCTAssertEqual(limits["host_pending_requests"] as? Int, PluginProtocol.maxPendingRequests)
    XCTAssertEqual(limits["host_host_rpcs"] as? Int, PluginProtocol.maxHostRPCs)
    XCTAssertEqual(limits["host_outbound_frames"] as? Int, PluginProtocol.maxOutboundFrames)
    XCTAssertEqual(limits["host_outbound_bytes"] as? Int, PluginProtocol.maxOutboundBytes)
    XCTAssertEqual(limits["host_inbound_frames"] as? Int, PluginProtocol.maxInboundFrames)
    XCTAssertEqual(limits["host_inbound_bytes"] as? Int, PluginProtocol.maxInboundBytes)

    let timers = try XCTUnwrap(spec["timers"] as? [String: Any])
    XCTAssertEqual(timers["priorities"] as? [String], PluginProtocol.pollPriorities.map(\.name))
    XCTAssertFalse(PluginProtocol.pollPriorities.contains { $0.scheduler == .system })
    XCTAssertEqual(timers["min_every_ms"] as? Int, PluginProtocol.pollMinEveryMs)
    XCTAssertEqual(timers["max_seconds"] as? Int, PluginProtocol.pollMaxSeconds)
    XCTAssertEqual(timers["max_registrations"] as? Int, PluginProtocol.pollMaxRegistrations)
    XCTAssertEqual(timers["max_name_bytes"] as? Int, PluginProtocol.pollMaxNameBytes)

    let capabilities = try XCTUnwrap(spec["capabilities"] as? [String])
    XCTAssertEqual(Set(capabilities), Set(PluginCapability.allCases.map(\.rawValue)))

    let ae = try XCTUnwrap(spec["apple_events"] as? [String: Any])
    XCTAssertEqual(ae["script_bytes"] as? Int, PluginProtocol.maxAppleScriptScriptBytes)
    XCTAssertEqual(ae["result_bytes"] as? Int, PluginProtocol.maxAppleScriptResultBytes)
    XCTAssertEqual(ae["default_timeout_ms"] as? Int, PluginProtocol.appleScriptDefaultTimeoutMs)
    XCTAssertEqual(ae["max_timeout_ms"] as? Int, PluginProtocol.appleScriptMaxTimeoutMs)
    XCTAssertEqual(ae["concurrency"] as? Int, PluginProtocol.appleScriptConcurrency)

    let errors = try XCTUnwrap(spec["errors"] as? [String: Any])
    XCTAssertEqual(
      errors["unknown_method"] as? String, PluginProtocol.unknownMethodError("<method>"))
    XCTAssertEqual(
      errors["unknown_plugin"] as? String, PluginProtocol.unknownPluginError("<plugin>"))
    XCTAssertEqual(
      errors["protocol_mismatch"] as? String, PluginProtocol.protocolMismatchErrorTemplate)
    XCTAssertEqual(errors["mount_repeated"] as? String, PluginProtocol.mountRepeatedError)
    XCTAssertEqual(errors["host_closed"] as? String, PluginProtocol.hostClosedError)
    XCTAssertEqual(errors["host_call_timeout"] as? String, PluginProtocol.hostCallTimeoutError)
    XCTAssertEqual(errors["frame_overflow"] as? String, PluginProtocol.frameOverflowError)
    XCTAssertEqual(errors["request_capacity"] as? String, PluginProtocol.requestCapacityError)
    XCTAssertEqual(errors["host_call_capacity"] as? String, PluginProtocol.hostCallCapacityError)
    XCTAssertEqual(errors["deadline_exceeded"] as? String, PluginProtocol.deadlineExceededError)
    XCTAssertEqual(errors["cancelled"] as? String, PluginProtocol.cancelledError)
    XCTAssertEqual(
      errors["confirmation_required"] as? String, PluginProtocol.confirmationRequiredError)
    XCTAssertEqual(
      errors["capability_denied"] as? String,
      PluginProtocol.capabilityDeniedError("<capability>"))
  }

  func testHostEventsAndAXNotificationsMatchV1Spec() throws {
    let events = try XCTUnwrap(try spec()["host_events"] as? [String: Any])
    XCTAssertEqual(events["names"] as? [String], PluginProtocol.hostEvents)
    XCTAssertEqual(events["replacement"] as? [String], PluginProtocol.replacementEvents)
    XCTAssertEqual(events["ax_notifications"] as? [String], AppMonitor.observedNotifications)
    XCTAssertTrue(PluginProtocol.hostEvents.contains(HostEvent.calendarChanged.rawValue))
    XCTAssertTrue(PluginProtocol.hostEvents.contains(HostEvent.logLevelChanged.rawValue))
    XCTAssertTrue(PluginProtocol.replacementEvents.contains(HostEvent.logLevelChanged.rawValue))
  }

  func testPluginToHostMethodsMatchV1Spec() throws {
    let methods = try XCTUnwrap(try spec()["methods"] as? [String: Any])
    let rpcs = try XCTUnwrap(methods["plugin_to_host"] as? [String: [String: Any]])
    let contract = rpcs.compactMapValues { $0["capability"] as? String }
    let table = Dictionary(
      uniqueKeysWithValues: PluginHostRequest.Method.allCases.compactMap { method in
        method.capability.map { (method.rawValue, $0.rawValue) }
      })
    XCTAssertEqual(table, contract)
    XCTAssertEqual(Set(PluginHostRequest.Method.allCases.map(\.rawValue)), Set(rpcs.keys))
  }

  func testEveryEventTheHostEmitsIsPinned() throws {
    let root = repoRoot.appendingPathComponent("Sources/flash")
    let literal = try NSRegularExpression(pattern: #""(core:[a-z_]+(?:\.[a-z_]+)+)""#)
    var emitted = Set<String>()
    let files = try XCTUnwrap(
      FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
    var spelledOutside: Set<String> = []
    let allowedFiles: Set<String> = ["PluginProtocol.swift", "ProtocolV1.swift"]
    for case let file as URL in files where file.pathExtension == "swift" {
      let text = try String(contentsOf: file, encoding: .utf8)
      for match in literal.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        guard let range = Range(match.range(at: 1), in: text) else { continue }
        emitted.insert(String(text[range]))
        if !allowedFiles.contains(file.lastPathComponent) {
          spelledOutside.insert("\(file.lastPathComponent): \(text[range])")
        }
      }
    }
    XCTAssertEqual(spelledOutside, [], "name host events by HostEvent case")
    XCTAssertEqual(emitted, Set(HostEvent.allCases.map(\.rawValue)))
  }

  func testTraceIDsAndConfirmPrompts() throws {
    let pattern = "^[0-9a-z]{1,16}$"
    let minted = Trace.ID(value: UInt64(Date().timeIntervalSince1970 * 1000) << 12).text
    XCTAssertNotNil(minted.range(of: pattern, options: .regularExpression), minted)
    for text in ["k3f9", "0", String(repeating: "z", count: 16)] {
      XCTAssertTrue(Trace.isValid(text), text)
    }
    for text in ["", "K3F9", "k3-f9", String(repeating: "z", count: 17)] {
      XCTAssertFalse(Trace.isValid(text), text)
    }
    XCTAssertEqual(PluginProtocol.confirmPrompt(" Restart this Mac? "), "Restart this Mac?")
    XCTAssertNil(PluginProtocol.confirmPrompt(" \n"))
    XCTAssertNil(
      PluginProtocol.confirmPrompt(
        String(repeating: "é", count: PluginProtocol.maxConfirmBytes / 2 + 1)))
  }

  func testConformanceFramingVectorsRoundTripBitForBit() throws {
    let corpus = try conformance()
    let framing = try XCTUnwrap(corpus["framing"] as? [String: Any])
    let valid = try XCTUnwrap(framing["valid"] as? [[String: Any]])
    XCTAssertEqual(valid.count, 16)
    for entry in valid {
      let name = try XCTUnwrap(entry["name"] as? String)
      let bytes = try XCTUnwrap(Self.dataFromHex(try XCTUnwrap(entry["wire_hex"] as? String)))
      var reader = PluginFrameReader()
      let outputs = reader.append(bytes)
      XCTAssertEqual(outputs.count, 1, name)
      guard case .frame(let raw)? = outputs.first else {
        return XCTFail("expected valid frame for \(name)")
      }
      let frame = try PluginWireCodec.decodeFrame(raw, strictConformance: true)
      let reencoded = try PluginWireCodec.encodeFrame(frame)
      XCTAssertEqual(reencoded.wireData(), bytes, name)
    }
    let invalid = try XCTUnwrap(framing["invalid"] as? [[String: Any]])
    XCTAssertEqual(invalid.count, 15)
    for entry in invalid {
      let name = try XCTUnwrap(entry["name"] as? String)
      let bytes = try XCTUnwrap(Self.dataFromHex(try XCTUnwrap(entry["wire_hex"] as? String)))
      var reader = PluginFrameReader()
      let outputs = reader.append(bytes)
      if let expectedReason = entry["reason"] as? String,
        expectedReason == "truncated_header" || expectedReason == "truncated_payload"
      {
        XCTAssertTrue(outputs.isEmpty, "truncated frame \(name) must not emit complete frame")
      } else {
        guard case .invalidFrame? = outputs.first else {
          return XCTFail("expected invalidFrame for \(name), got \(outputs)")
        }
      }
    }
  }

  private static func dataFromHex(_ hex: String) -> Data? {
    guard hex.count.isMultiple(of: 2) else { return nil }
    var data = Data(capacity: hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
      data.append(byte)
      index = next
    }
    return data
  }
}

final class HostEventTests: XCTestCase {
  func testWireCasesMatchContractOrder() {
    XCTAssertEqual(
      HostEvent.allCases.map(\.rawValue),
      PluginProtocol.hostEvents)
    XCTAssertEqual(
      PluginProtocol.replacementEvents,
      [
        "core:apps.changed", "core:focus.changed", "core:window.focus.changed",
        "core:windows.catalog", "core:windows.focused", "core:windows.rules_changed",
        "core:screens.changed", "core:ax.changed", "core:config.changed", "core:power.changed",
        "core:network.changed", "core:volumes.changed", "core:log_level.changed",
        "core:calendar.changed", "core:status.observed", "core:space.changed",
        "core:mode.changed",
      ])
    let event = PluginEvent(.powerChanged)
    XCTAssertEqual(event.name, "core:power.changed")
    XCTAssertTrue(event.payload.isEmpty)
    XCTAssertNil(event.bundleID)
  }
}

import Carbon.HIToolbox
import FlashCore
import Foundation
import XCTest

@testable import flash

/// Every capability-gated arm of the Protocol v1 plugin->host RPC surface
/// (`host.open`, `host.fetch`, `host.app`, `host.ax`, `host.ae`, `host.wifi`,
/// `host.power`, `host.process_table`, `host.hardware`), driven through
/// `PluginHostRPC.handleHostRequest` with synthetic capability sets.
final class PluginHostRPCArmTests: XCTestCase {
  private func protocolSpec() throws -> [String: Any] {
    let url = TestPaths.repoRoot
      .appendingPathComponent("protocol/v1.json")
    let data = try Data(contentsOf: url)
    return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  private func hostReply(
    _ rpc: PluginHostRPC,
    _ method: ProtocolV1.MethodTag,
    _ params: Data,
    pluginID: String = "rpctest",
    capabilities: Set<PluginCapability> = [],
    fetchURLs: [String] = [],
    appleEventsTargets: [String] = [],
    scope: PluginHostRequestScope = PluginHostRequestScope(isCurrent: { true }),
    timeout: TimeInterval = 5
  ) -> ProtocolV1.ReplyOutcome {
    let lock = NSLock()
    var outcome: ProtocolV1.ReplyOutcome = .error("unanswered")
    let replied = expectation(description: method.wireName)
    rpc.handleHostRequest(
      method: method,
      params: params,
      pluginID: pluginID,
      capabilities: capabilities,
      fetchURLs: fetchURLs,
      appleEventsTargets: appleEventsTargets,
      scope: scope
    ) { result in
      lock.lock()
      outcome = result
      lock.unlock()
      replied.fulfill()
    }
    wait(for: [replied], timeout: timeout)
    lock.lock()
    defer { lock.unlock() }
    return outcome
  }

  private func decodeOK<T: ProtocolV1BinaryCodable>(
    _ outcome: ProtocolV1.ReplyOutcome, as type: T.Type
  ) throws -> T {
    guard case .ok(let data) = outcome else {
      throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(outcome)"])
    }
    return try type.decodeBinary(data)
  }

  private func errorMessage(_ outcome: ProtocolV1.ReplyOutcome) -> String? {
    if case .error(let msg) = outcome { return msg }
    return nil
  }

  // MARK: - Capability gate, table-driven from protocol/v1.json

  func testEveryCapabilityGatedArmRepliesTheExactCanonicalDenial() throws {
    let methods = try XCTUnwrap(
      (try protocolSpec()["methods"] as? [String: Any])?["plugin_to_host"]
        as? [String: [String: Any]])
    XCTAssertEqual(
      methods.count, 25,
      "Protocol v1 has 25 plugin_to_host methods (22 capability-gated + 3 bus/service/status)")
    let capabilityGated = methods.compactMap { method, spec -> (String, String)? in
      guard let capability = spec["capability"] as? String else { return nil }
      return (method, capability)
    }
    XCTAssertEqual(
      capabilityGated.count, 22, "Protocol v1 has exactly 22 capability-gated host.* RPCs")
    let rpc = PluginHostRPC()
    for (method, capability) in capabilityGated {
      let tag = try XCTUnwrap(ProtocolV1.MethodTag(wireName: method), method)
      let outcome = hostReply(rpc, tag, Data())
      XCTAssertEqual(
        errorMessage(outcome), "missing \(capability) capability",
        "\(method) must reply the exact denial string before param decoding")
    }
  }

  func testUnknownHostMethodRepliesTheCanonicalError() {
    XCTAssertNil(ProtocolV1.MethodTag(wireName: "host.bogus"))
    let outcome = hostReply(
      PluginHostRPC(), .ping, Data(), capabilities: [.accessibility])
    XCTAssertEqual(errorMessage(outcome), "unknown method: ping")
  }

  func testMalformedAndContradictoryParamsRefuseCallBeforeSideEffects() {
    let originalURLOpener = PluginHostRPC.urlOpener
    defer { PluginHostRPC.urlOpener = originalURLOpener }
    var ran = 0
    PluginHostRPC.urlOpener = { _ in
      ran += 1
      return true
    }
    let rpc = PluginHostRPC()
    rpc.onSyntheticKeysRequested = { _, _, _, _ in ran += 1 }
    rpc.onNormalModeTargetRequested = {
      ran += 1
      return nil
    }
    var openWithTrailing = ProtocolV1.HostOpenParams(url: "https://example.com/").encodeBinary()
    openWithTrailing.append(0x01)
    XCTAssertEqual(
      errorMessage(hostReply(rpc, .hostOpen, openWithTrailing, capabilities: [.open])),
      "invalid host.open params")
    XCTAssertEqual(
      errorMessage(hostReply(rpc, .hostOpen, Data([0x01]), capabilities: [.open])),
      "invalid host.open params")
    var focusedWithTrailing = ProtocolV1.HostAppParams.focused.encodeBinary()
    focusedWithTrailing.append(0x01)
    XCTAssertEqual(
      errorMessage(hostReply(rpc, .hostApp, focusedWithTrailing, capabilities: [.appControl])),
      "invalid host.app params")
    XCTAssertEqual(
      errorMessage(hostReply(rpc, .hostApp, Data([0x7F]), capabilities: [.appControl])),
      "invalid host.app params")
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostOpen,
          ProtocolV1.HostOpenParams(
            url: "https://example.com/", bundleID: "com.example.app"
          ).encodeBinary(),
          capabilities: [.open])),
      "host.open requires exactly one of url or bundle_id")
    XCTAssertEqual(ran, 0)
  }

  // MARK: - host.wifi

  func testWiFiInfoReturnsTypedHostWifiReply() throws {
    final class Stub: WiFiInfoProviding {
      var ssid: String?
      var authorizationRequests: [Bool] = []
      init(ssid: String?) { self.ssid = ssid }
      func fetchSSID(requestAuthorization: Bool, completion: @escaping (String?) -> Void) {
        authorizationRequests.append(requestAuthorization)
        completion(ssid)
      }
    }

    let rpc = PluginHostRPC()
    let provider = Stub(ssid: "Studio")
    rpc.wifiInfoProvider = provider

    let present = try decodeOK(
      hostReply(
        rpc, .hostWifi, ProtocolV1.HostWifiParams(requestAuthorization: false).encodeBinary(),
        capabilities: [.wifiInfo]),
      as: ProtocolV1.HostWifiReply.self)
    XCTAssertTrue(present.authorized)
    XCTAssertEqual(present.ssid, "Studio")

    provider.ssid = nil
    let suppressed = try decodeOK(
      hostReply(
        rpc, .hostWifi, ProtocolV1.HostWifiParams(requestAuthorization: true).encodeBinary(),
        capabilities: [.wifiInfo],
        scope: PluginHostRequestScope(isCurrent: { true }, servesUser: { false })),
      as: ProtocolV1.HostWifiReply.self)
    XCTAssertFalse(suppressed.authorized)
    XCTAssertNil(suppressed.ssid)

    let prompted = try decodeOK(
      hostReply(
        rpc, .hostWifi, ProtocolV1.HostWifiParams(requestAuthorization: true).encodeBinary(),
        capabilities: [.wifiInfo],
        scope: PluginHostRequestScope(isCurrent: { true }, servesUser: { true })),
      as: ProtocolV1.HostWifiReply.self)
    XCTAssertFalse(prompted.authorized)
    XCTAssertNil(prompted.ssid)
    XCTAssertEqual(provider.authorizationRequests, [false, false, true])
  }

  // MARK: - Live host mechanisms (used directly by native plugins)

  func testTheLiveMechanismsPostTheLockChordAndRunFixedScripts() throws {
    XCTAssertFalse(HostSystemActions.mechanismsAllowed)
    let chord = try XCTUnwrap(HotkeySyntax.parse(hotkey: SystemActionExecution.lockScreenShortcut))
    XCTAssertEqual(chord.virtualKey, UInt32(kVK_ANSI_Q))
    XCTAssertEqual(chord.eventFlags, [.maskControl, .maskCommand])

    var locks = 0
    var scripts: [String] = []
    var live = LiveSystemActions(lockScreen: {
      locks += 1
      return locks == 1
    })
    live.appleScript = { source, timeout in
      scripts.append("\(Int(timeout))s \(source)")
      return AppleScriptOutput(
        status: scripts.count == 1 ? 0 : 1, stdout: "",
        stderr: "execution error: Not authorized to send Apple events to Finder. (-1743)\n")
    }
    XCTAssertNil(live.perform(.lockScreenChord))
    XCTAssertEqual(live.perform(.lockScreenChord), "lock screen shortcut unavailable")
    XCTAssertEqual(locks, 2)
    XCTAssertNil(live.perform(HostSystemAction.logout.execution))
    XCTAssertEqual(
      live.perform(HostSystemAction.emptyTrash.execution),
      "applescript status=1 execution error: Not authorized to send Apple events to Finder. (-1743)"
    )
  }

  func testHostProcessSignalsRefusesLaunchdGroupsAndFlashItself() {
    XCTAssertEqual(HostProcessSignals.refusal(of: 1), "refusing pid 1")
    XCTAssertEqual(HostProcessSignals.refusal(of: 0), "refusing pid 0")
    XCTAssertEqual(HostProcessSignals.refusal(of: -7), "refusing pid -7")
    XCTAssertEqual(
      HostProcessSignals.refusal(of: 4242, own: 4242), "refusing to signal Flash itself")
    XCTAssertNil(HostProcessSignals.refusal(of: 4242, own: 99))
    XCTAssertEqual(HostProcessSignal.allCases.map(\.number), [SIGTERM, SIGKILL])
  }

  // MARK: - host.open

  func testHostOpenRoutesURLsAndBundleIDsAndRefusesFiles() throws {
    let originalURLOpener = PluginHostRPC.urlOpener
    let originalURLHandler = PluginHostRPC.urlHandler
    let originalAppOpener = PluginHostRPC.appOpener
    defer {
      PluginHostRPC.urlOpener = originalURLOpener
      PluginHostRPC.urlHandler = originalURLHandler
      PluginHostRPC.appOpener = originalAppOpener
    }
    var openedURLs: [URL] = []
    var openedBundles: [String] = []
    PluginHostRPC.urlOpener = { url in
      openedURLs.append(url)
      return true
    }
    PluginHostRPC.urlHandler = { $0.scheme == "msteams" ? nil : "com.example.browser" }
    PluginHostRPC.appOpener = { bundleID, done in
      openedBundles.append(bundleID)
      done(nil)
    }
    let rpc = PluginHostRPC()

    let urlReply = try decodeOK(
      hostReply(
        rpc, .hostOpen,
        ProtocolV1.HostOpenParams(url: "https://example.com/x").encodeBinary(),
        capabilities: [.open]),
      as: ProtocolV1.HostOpenReply.self)
    XCTAssertTrue(urlReply.opened)
    XCTAssertEqual(urlReply.bundleID, "com.example.browser")

    let appReply = try decodeOK(
      hostReply(
        rpc, .hostOpen,
        ProtocolV1.HostOpenParams(bundleID: "com.example.app").encodeBinary(),
        capabilities: [.open]),
      as: ProtocolV1.HostOpenReply.self)
    XCTAssertTrue(appReply.opened)
    XCTAssertEqual(appReply.bundleID, "com.example.app")

    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostOpen,
          ProtocolV1.HostOpenParams(url: "msteams://meet/1", ifHandled: true).encodeBinary(),
          capabilities: [.open])),
      PluginHostRPC.unhandledURLError)

    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostOpen,
          ProtocolV1.HostOpenParams(url: "file:///tmp/run.command").encodeBinary(),
          capabilities: [.open])),
      "host.open does not open local files")
    XCTAssertEqual(openedURLs, [URL(string: "https://example.com/x")])
    XCTAssertEqual(openedBundles, ["com.example.app"])
  }

  // MARK: - host.app (focused, activate, post_keys)

  func testHostAppFocusedActivateAndPostKeys() throws {
    let rpc = PluginHostRPC()
    rpc.onNormalModeTargetRequested = {
      (
        pid: 42, bundleID: "com.example.app", windowID: CGWindowID(9_001),
        frontWindowFrame: CGRect(x: 10, y: 20, width: 800, height: 600)
      )
    }
    let focused = try decodeOK(
      hostReply(
        rpc, .hostApp, ProtocolV1.HostAppParams.focused.encodeBinary(),
        capabilities: [.appControl]),
      as: ProtocolV1.HostAppFocusedReply.self)
    XCTAssertEqual(focused.pid, 42)
    XCTAssertEqual(focused.bundleID, "com.example.app")
    XCTAssertEqual(focused.frontWindowFrame, ProtocolV1.Rect(x: 10, y: 20, width: 800, height: 600))

    rpc.onNormalModeTargetRequested = { nil }
    let empty = try decodeOK(
      hostReply(
        rpc, .hostApp, ProtocolV1.HostAppParams.focused.encodeBinary(),
        capabilities: [.appControl]),
      as: ProtocolV1.HostAppFocusedReply.self)
    XCTAssertNil(empty.pid)
    XCTAssertNil(empty.bundleID)

    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostApp,
          ProtocolV1.HostAppParams.activate(pid: 1, allWindows: nil, restoreMinimized: nil)
            .encodeBinary(),
          capabilities: [.appControl])),
      "no running app for pid")

    var captured: [(pid: pid_t, chords: [(key: CGKeyCode, flags: CGEventFlags)], interval: Int)] =
      []
    rpc.onSyntheticKeysRequested = { pid, chords, interval, _ in
      captured.append((pid, chords, interval))
    }
    let chord = ProtocolV1.KeyChord(keyCode: UInt16(kVK_ANSI_8), modifiers: [.command])
    let posted = try decodeOK(
      hostReply(
        rpc, .hostApp,
        ProtocolV1.HostAppParams.postKeys(
          pid: 123,
          keys: [chord, ProtocolV1.KeyChord(keyCode: 0x79, modifiers: [.control, .shift])],
          intervalMs: 1
        ).encodeBinary(),
        capabilities: [.appControl]),
      as: ProtocolV1.OkReply.self)
    XCTAssertTrue(posted.ok)
    XCTAssertEqual(captured.count, 1)
    XCTAssertEqual(captured[0].interval, 8, "clamped to 8 ms floor")
    XCTAssertEqual(captured[0].chords.last?.flags, [.maskControl, .maskShift])

    // Empty chords or >32 chords rejected.
    XCTAssertNotNil(
      errorMessage(
        hostReply(
          rpc, .hostApp,
          ProtocolV1.HostAppParams.postKeys(
            pid: 123, keys: Array(repeating: chord, count: 33), intervalMs: nil
          ).encodeBinary(),
          capabilities: [.appControl])))
  }

  // MARK: - host.fetch (allowlist & binary payload)

  func testFetchHonorsAllowlistBoundaries() {
    let rpc = PluginHostRPC()
    let allowlist = ["https://example.com/api"]
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostFetch,
          ProtocolV1.HostFetchParams(url: "http://example.com/api/x").encodeBinary(),
          capabilities: [.networkFetch], fetchURLs: allowlist)),
      "host.fetch requires a valid https url param")
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostFetch,
          ProtocolV1.HostFetchParams(url: "https://example.com/apix").encodeBinary(),
          capabilities: [.networkFetch], fetchURLs: allowlist)),
      "url not in the fetch allowlist")

    // Loopback HTTP requires `fetch_loopback`.
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostFetch,
          ProtocolV1.HostFetchParams(url: "http://127.0.0.1:11434/api/tags").encodeBinary(),
          capabilities: [.networkFetch], fetchURLs: ["http://127.0.0.1:11434"])),
      PluginProtocol.capabilityDeniedError(PluginCapability.fetchLoopback.rawValue))

    // Flash's own loopback ports stay blocked even with `fetch_loopback`.
    rpc.blockedLoopbackPortsProvider = { [4242, 4318] }
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostFetch,
          ProtocolV1.HostFetchParams(url: "http://127.0.0.1:4242/api/state").encodeBinary(),
          capabilities: [.networkFetch, .fetchLoopback], fetchURLs: ["http://127.0.0.1:4242"])),
      "url not in the fetch allowlist")

    // Method/body/content_type validation.
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostFetch,
          ProtocolV1.HostFetchParams(url: "https://example.com/api", method: "DELETE")
            .encodeBinary(),
          capabilities: [.networkFetch], fetchURLs: allowlist)),
      "host.fetch method must be GET or POST")
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostFetch,
          ProtocolV1.HostFetchParams(url: "https://example.com/api", body: Data("x".utf8))
            .encodeBinary(),
          capabilities: [.networkFetch], fetchURLs: allowlist)),
      "host.fetch body is only allowed on POST requests")
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostFetch,
          ProtocolV1.HostFetchParams(
            url: "https://example.com/api", method: "POST",
            body: Data(repeating: 0x41, count: PluginHostRequest.maxFetchRequestBodyBytes + 1)
          ).encodeBinary(),
          capabilities: [.networkFetch], fetchURLs: allowlist)),
      "host.fetch body exceeds \(PluginHostRequest.maxFetchRequestBodyBytes) bytes")
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostFetch,
          ProtocolV1.HostFetchParams(
            url: "https://example.com/api", method: "POST",
            contentType: "application/json\r\nX-Injected: 1"
          ).encodeBinary(),
          capabilities: [.networkFetch], fetchURLs: allowlist)),
      "host.fetch content_type must be a single-line header value")
  }

  // MARK: - host.ae

  func testHostAEValidatesOperationsAndBoundsResults() throws {
    let rpc = PluginHostRPC()
    var executions = 0
    rpc.appleScriptRunner = { source, _ in
      executions += 1
      XCTAssertTrue(source.contains("com.apple.shortcuts.events"))
      return AppleScriptOutput(status: 0, stdout: "names\n", stderr: "")
    }
    let granted: Set<PluginCapability> = [.appleEvents]
    let targets = ["com.apple.shortcuts.events"]
    let ok = try decodeOK(
      hostReply(
        rpc, .hostAE,
        ProtocolV1.HostAeParams.shortcutsList(timeoutMs: nil).encodeBinary(),
        capabilities: granted, appleEventsTargets: targets),
      as: ProtocolV1.HostAeReply.self)
    XCTAssertEqual(ok.result, "names")
    XCTAssertEqual(executions, 1)

    rpc.appleScriptRunner = { _, _ in
      AppleScriptOutput(
        status: 0,
        stdout: String(repeating: "x", count: PluginProtocol.maxAppleScriptResultBytes + 1),
        stderr: "")
    }
    XCTAssertNotNil(
      errorMessage(
        hostReply(
          rpc, .hostAE,
          ProtocolV1.HostAeParams.shortcutsList(timeoutMs: nil).encodeBinary(),
          capabilities: granted, appleEventsTargets: targets)))
  }

  func testStaleAppleScriptRequestDoesNotExecute() {
    let unexpected = expectation(description: "stale operation never executes")
    unexpected.isInverted = true
    PluginHostAppleScript.handle(
      .shortcutsList(timeoutMs: nil), targets: ["com.apple.shortcuts.events"],
      browsers: BrowserEngineTable(), pluginID: "stale-operation",
      scope: PluginHostRequestScope(isCurrent: { false }),
      runner: { _, _ in
        unexpected.fulfill()
        return AppleScriptOutput(status: 0, stdout: "", stderr: "")
      }, reply: { _ in unexpected.fulfill() })
    wait(for: [unexpected], timeout: 0.1)
  }

  // MARK: - host.ax routing

  func testAXSnapshotContractMatchesV1Spec() throws {
    let spec = try XCTUnwrap(try protocolSpec()["ax_snapshot"] as? [String: Any])
    XCTAssertEqual(spec["roots"] as? [String], ProtocolV1.AxSnapshot.roots)
    XCTAssertEqual(spec["default_max_nodes"] as? Int, AXBroker.defaultMaxNodes)
    XCTAssertEqual(spec["timeout_ms"] as? Int, AXBroker.snapshotTimeoutMs)
  }

  func testAXArmsRouteAndSurfaceValidationErrors() {
    let rpc = PluginHostRPC()
    let caps: Set<PluginCapability> = [.accessibility]
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostAX,
          ProtocolV1.HostAxParams.snapshot(
            root: .windows, pid: nil, follow: nil, collect: nil, pruneRoles: nil, maxNodes: nil
          ).encodeBinary(),
          capabilities: caps)),
      "host.ax snapshot root=windows requires positive pid")
    XCTAssertEqual(
      errorMessage(
        hostReply(
          rpc, .hostAX,
          ProtocolV1.HostAxParams.perform(handle: 424_242, action: nil).encodeBinary(),
          capabilities: caps)),
      "stale ax handle")
  }
}

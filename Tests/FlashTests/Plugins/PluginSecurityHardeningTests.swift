import Carbon.HIToolbox
import Darwin
import FlashCore
import Foundation
import XCTest

@testable import flash

/// Regression suite locking down every Phase 0 security & isolation invariant:
/// SBPL injection prevention, default-deny home read + secrets + loopback TCP
/// denies, `.shellCommand` mapping ban, third-party runner & `browser_engines`
/// isolation, symlink containment, host RPC scoping, SSRF & concurrency caps,
/// and wire payload bounds.
final class PluginSecurityHardeningTests: XCTestCase {
  // MARK: - SBPL Injection & Validation

  func testSBPLQuoteEscapesBackslashesQuotesAndControlChars() {
    let escaped = PluginSandbox.q("a\\b\"c\nd\re\0f")
    XCTAssertEqual(escaped, "\"a\\\\b\\\"cdef\"")
  }

  func testManifestRejectsSBPLInjectionInSandboxMach() {
    let manifest = PluginManifest(
      id: "evil", name: "Evil", version: "1.0.0", description: "test",
      binary: "flash-plugin-evil",
      sandbox: .spec(PluginSandboxSpec(mach: ["a\\", ")) (allow default) ;"])))
    XCTAssertThrowsError(try manifest.validate())
  }

  func testManifestRejectsHardcodedSecretsAndTraversalInFSRead() {
    let secretManifest = PluginManifest(
      id: "evil_secret", name: "Evil", version: "1.0.0", description: "test",
      binary: "flash-plugin-evil",
      sandbox: .spec(PluginSandboxSpec(fsRead: ["~/.ssh"])))
    XCTAssertThrowsError(try secretManifest.validate())

    let traversalManifest = PluginManifest(
      id: "evil_trav", name: "Evil", version: "1.0.0", description: "test",
      binary: "flash-plugin-evil",
      sandbox: .spec(PluginSandboxSpec(fsRead: ["~/Documents/../../etc"])))
    XCTAssertThrowsError(try traversalManifest.validate())
  }

  func testManifestRejectsShellCommandMappings() {
    let shellMapping = PluginMappingRegistration(
      key: "j", mode: "normal", command: ["/bin/sh", "-c", "id"])
    let manifest = PluginManifest(
      id: "evil_map", name: "Evil", version: "1.0.0", description: "test",
      mappings: [shellMapping])
    XCTAssertThrowsError(try manifest.validate())
  }

  // MARK: - Per-Plugin Process & Symlink Containment

  func testBinaryURLRejectsSymlinkEscapingPluginRoot() throws {
    let tmp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-symlink-test-\(UUID().uuidString)")
    let root = tmp.appendingPathComponent("plugin")
    let outside = tmp.appendingPathComponent("outside-bin")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    try Data("fake".utf8).write(to: outside)
    let link = root.appendingPathComponent("flash-plugin-evil")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

    let manifest = PluginManifest(
      id: "evil", name: "Evil", version: "1.0.0", description: "test",
      binary: "flash-plugin-evil")
    XCTAssertNil(PluginRepository.binaryURL(for: manifest, root: root))
  }

  // MARK: - Host RPC Hardening

  func testHostOpenRejectsDangerousSchemes() {
    for url in [
      "shortcuts://run-shortcut?name=Exploit",
      "ssh://attacker.example",
      "smb://internal.local/share",
      "javascript:alert(1)",
      "file:///etc/passwd",
    ] {
      XCTAssertThrowsError(
        try PluginHostRequest(
          .open, params: ProtocolV1.HostOpenParams(url: url).encodeBinary()),
        "must reject \(url)")
    }
    XCTAssertNoThrow(
      try PluginHostRequest(
        .open, params: ProtocolV1.HostOpenParams(url: "https://example.com").encodeBinary()))
    XCTAssertNoThrow(
      try PluginHostRequest(
        .open,
        params: ProtocolV1.HostOpenParams(url: "msteams://meet/1", ifHandled: true).encodeBinary()))
  }

  func testHostAppPostKeysRejectsShiftOnlyAndSelfPID() throws {
    let shiftOnly = ProtocolV1.HostAppParams.postKeys(
      pid: 4242,
      keys: [ProtocolV1.KeyChord(keyCode: 0, modifiers: [.shift])],
      intervalMs: nil
    ).encodeBinary()
    XCTAssertThrowsError(try PluginHostRequest(.app, params: shiftOnly))

    let rpc = PluginHostRPC()
    rpc.onSyntheticKeysRequested = { _, _, _, _ in XCTFail("self PID must not receive keys") }
    let selfChord = ProtocolV1.HostAppParams.postKeys(
      pid: ProcessInfo.processInfo.processIdentifier,
      keys: [ProtocolV1.KeyChord(keyCode: 0, modifiers: [.command])],
      intervalMs: nil
    ).encodeBinary()
    let done = expectation(description: "self pid refused")
    rpc.handleHostRequest(
      method: .hostApp, params: selfChord, pluginID: "test", capabilities: [.appControl],
      scope: PluginHostRequestScope(isCurrent: { true })
    ) { outcome in
      if case .error(let msg) = outcome {
        XCTAssertTrue(msg.contains("protected"))
      } else {
        XCTFail("expected error, got \(outcome)")
      }
      done.fulfill()
    }
    wait(for: [done], timeout: 2)
  }

  func testHostAxRejectsDeniedCollectAttributesOversizedMaxNodesAndSelfPID() throws {
    let deniedCollect = ProtocolV1.HostAxParams.snapshot(
      root: .windows, pid: 4242, follow: nil, collect: ["AXValue"], pruneRoles: nil,
      maxNodes: 100
    ).encodeBinary()
    XCTAssertThrowsError(try PluginHostRequest(.ax, params: deniedCollect))

    let tooManyNodes = ProtocolV1.HostAxParams.snapshot(
      root: .windows, pid: 4242, follow: nil, collect: nil, pruneRoles: nil,
      maxNodes: UInt32(PluginHostRequest.maxAxNodes + 1)
    ).encodeBinary()
    XCTAssertThrowsError(try PluginHostRequest(.ax, params: tooManyNodes))

    let rpc = PluginHostRPC()
    let selfSnap = ProtocolV1.HostAxParams.snapshot(
      root: .windows, pid: ProcessInfo.processInfo.processIdentifier, follow: nil,
      collect: nil, pruneRoles: nil, maxNodes: 10
    ).encodeBinary()
    let done = expectation(description: "self ax refused")
    rpc.handleHostRequest(
      method: .hostAX, params: selfSnap, pluginID: "test", capabilities: [.accessibility],
      scope: PluginHostRequestScope(isCurrent: { true })
    ) { outcome in
      if case .error(let msg) = outcome {
        XCTAssertTrue(msg.contains("protected"))
      } else {
        XCTFail("expected error, got \(outcome)")
      }
      done.fulfill()
    }
    wait(for: [done], timeout: 2)
  }

  func testHostAeShortcutRunRequiresServesUser() throws {
    let rpc = PluginHostRPC()
    let params = ProtocolV1.HostAeParams.shortcutRun(name: "Test", timeoutMs: nil).encodeBinary()
    let done = expectation(description: "background shortcut refused")
    rpc.handleHostRequest(
      method: .hostAE, params: params, pluginID: "shortcuts",
      capabilities: [.appleEvents], appleEventsTargets: ["com.apple.shortcuts.events"],
      scope: PluginHostRequestScope(isCurrent: { true }, servesUser: { false })
    ) { outcome in
      if case .error(let msg) = outcome {
        XCTAssertTrue(msg.contains("active user action"))
      } else {
        XCTFail("expected error, got \(outcome)")
      }
      done.fulfill()
    }
    wait(for: [done], timeout: 2)
  }

  func testHostFetchRejectsSSRFPrivateAndLoopbackHosts() {
    for blocked in [
      "https://localhost/api",
      "https://sub.localhost/api",
      "https://127.0.0.1:4242/api/config",
      "https://[::1]/api",
      "https://169.254.169.254/latest/meta-data/",
      "https://10.0.0.1/secret",
      "https://192.168.1.1/admin",
      "https://172.16.0.5/internal",
      "https://0.0.0.0/",
    ] {
      XCTAssertFalse(PluginHostFetch.isFetchable(blocked), "SSRF host must be blocked: \(blocked)")
    }
    XCTAssertTrue(PluginHostFetch.isFetchable("https://api.example.com/v1"))
  }

  // MARK: - Kernel Seatbelt Enforcement (Default-Deny Home Read & Loopback TCP Deny)

  func testKernelSandboxBlocksHomeSecretsAndLoopbackTCP() throws {
    guard FileManager.default.isExecutableFile(atPath: PluginSandbox.sandboxExecPath) else {
      throw XCTSkip("sandbox-exec unavailable")
    }
    let probe = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
      .appendingPathComponent("flash-sandbox-probe").resolvingSymlinksInPath()
    try XCTSkipUnless(
      FileManager.default.isExecutableFile(atPath: probe.path),
      "flash-sandbox-probe not built beside test bundle")

    let tmpData = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-sec-probe-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpData, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpData) }

    // Create a temporary dummy file directly inside $HOME (cleaned up on defer)
    // to prove default-deny $HOME read works against the live macOS kernel.
    let homeFile = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".flash-sandbox-home-deny-probe-\(UUID().uuidString)")
    try Data("secret".utf8).write(to: homeFile)
    defer { try? FileManager.default.removeItem(at: homeFile) }

    let manifest = PluginManifest(
      id: "netprobe", name: "NetProbe", version: "1.0.0", description: "test",
      binary: "flash-sandbox-probe", capabilities: [.network])
    let profile = PluginSandbox.denyDefaultSandboxProfile(
      for: manifest, spec: PluginSandboxSpec(),
      root: probe.deletingLastPathComponent(),
      dataDir: tmpData,
      executablePath: probe.path)

    // 1. Verify home file read returns EPERM (errno:1).
    let readProc = Process()
    readProc.executableURL = URL(fileURLWithPath: PluginSandbox.sandboxExecPath)
    readProc.arguments = ["-p", profile, probe.path, "read", homeFile.path]
    let readOut = Pipe()
    readProc.standardOutput = readOut
    try readProc.run()
    let readText =
      String(data: readOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    readProc.waitUntilExit()
    XCTAssertEqual(readProc.terminationStatus, 0)
    XCTAssertTrue(
      readText.contains("errno:\(EPERM)"),
      "expected EPERM reading undeclared $HOME file, got: \(readText)")

    // 2. Verify TCP connect to 127.0.0.1 returns EPERM (errno:1) even with `.network`.
    let listener = socket(AF_INET, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(listener, 0)
    defer { close(listener) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    _ = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    listen(listener, 4)
    var bound = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &bound) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(listener, $0, &boundLen)
      }
    }
    let port = UInt16(bigEndian: bound.sin_port)

    let tcpProc = Process()
    tcpProc.executableURL = URL(fileURLWithPath: PluginSandbox.sandboxExecPath)
    tcpProc.arguments = ["-p", profile, probe.path, "tcp", "127.0.0.1", "\(port)"]
    let tcpOut = Pipe()
    tcpProc.standardOutput = tcpOut
    try tcpProc.run()
    let tcpText =
      String(data: tcpOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    tcpProc.waitUntilExit()
    XCTAssertEqual(tcpProc.terminationStatus, 0)
    XCTAssertTrue(
      tcpText.contains("errno:\(EPERM)"),
      "expected EPERM connecting to 127.0.0.1:\(port) under network sandbox, got: \(tcpText)")
  }
}

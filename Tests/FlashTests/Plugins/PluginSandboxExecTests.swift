import FlashCore
import XCTest

@testable import flash

/// Every sandboxed bundled manifest's RESOLVED seatbelt profile (each plugin
/// that runs a process and does not declare `"sandbox": false`), against the
/// real `sandbox-exec`. The compile test catches a profile with a syntax error
/// (which used to ship green — the old tests asserted substrings of the string,
/// never compilability — and fail only at user runtime as an unlaunchable
/// plugin). The boot test then spawns each BUILT plugin binary under its
/// profile with the scrubbed plugin environment and drives the protocol the
/// way the host does: initialize must answer immediately and warm-sources
/// plugins must publish.
///
/// sandbox-exec exit codes, pinned empirically: 65 = profile failed to
/// compile, 71 = compiled but exec of the target denied, 0 = ran.
final class PluginSandboxExecTests: XCTestCase {
  private static let browserBookmarkURL = "https://example.invalid/sandbox-bookmark"

  /// We append a narrow allowance for `/usr/bin/true` to the profile under
  /// test (append-only rules can only widen, so the original text still has
  /// to compile) and require a clean 0.
  private static let trueAllowance = """

    (allow process-exec (literal "/usr/bin/true"))
    (allow file-map-executable (literal "/usr/bin/true"))
    (allow file-read* (literal "/usr/bin/true"))
    """

  private func sandboxedManifests() throws -> [(root: URL, manifest: PluginManifest)] {
    guard FileManager.default.isExecutableFile(atPath: PluginSandbox.sandboxExecPath) else {
      throw XCTSkip("sandbox-exec unavailable")
    }
    let roots = PluginRepository.officialPluginRoots()
    XCTAssertFalse(roots.isEmpty, "no bundled plugins found — run from the repo root")
    var manifests: [(root: URL, manifest: PluginManifest)] = []
    for root in roots {
      do {
        let manifest = try PluginManifest.load(from: root)
        if manifest.hasRuntimeProcess, manifest.sandboxSpec != nil {
          manifests.append((root, manifest))
        }
      } catch {
        XCTFail("unloadable manifest at \(root.path): \(error)")
      }
    }
    return manifests
  }

  func testEveryBundledSandboxSpecCompilesAndRuns() throws {
    var checked = 0
    for (root, manifest) in try sandboxedManifests() {
      let dataDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("flash-sandbox-test/\(manifest.id)")
      try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
      let resolved = PluginSandbox.resolvedSandboxProfile(
        manifest: manifest, settings: [:], root: root, dataDir: dataDir)
      let profile = try XCTUnwrap(resolved.profile, "\(manifest.id): no profile resolved")
      XCTAssertEqual(resolved.mode, "deny_default", manifest.id)

      let process = Process()
      process.executableURL = URL(fileURLWithPath: PluginSandbox.sandboxExecPath)
      process.arguments = ["-p", profile + Self.trueAllowance, "/usr/bin/true"]
      let stderr = Pipe()
      process.standardError = stderr
      try process.run()
      process.waitUntilExit()
      let diagnostics =
        String(
          data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
      XCTAssertEqual(
        process.terminationStatus, 0,
        "\(manifest.id): sandbox-exec exit \(process.terminationStatus) — \(diagnostics)")
      XCTAssertFalse(
        diagnostics.contains("syntax error"),
        "\(manifest.id): profile failed to compile — \(diagnostics)")
      checked += 1
    }
    // Regression floor: the bundled tree carries a large sandboxed majority;
    // a collapse of this number means manifest loading or spec resolution
    // broke, not that plugins legitimately dropped their sandboxes.
    XCTAssertGreaterThanOrEqual(checked, 8, "only \(checked) sandboxed manifests checked")
  }

  /// Boots every built sandboxed plugin under its resolved profile. Host RPCs
  /// are answered like a host that grants nothing. Skips when no binary is
  /// built (`mise run build:plugins`).
  func testEveryBuiltSandboxedPluginBootsUnderItsProfile() throws {
    var booted = 0
    var unbuilt: [String] = []
    for (root, manifest) in try sandboxedManifests() {
      guard let binaryURL = PluginRepository.binaryURL(for: manifest, root: root),
        FileManager.default.isExecutableFile(atPath: binaryURL.path)
      else {
        unbuilt.append(manifest.id)
        continue
      }
      try boot(manifest: manifest, root: root, executablePath: Self.canonicalURL(binaryURL).path)
      booted += 1
    }
    if ProcessInfo.processInfo.environment["FLASH_REQUIRE_PLUGIN_BINARIES"] == "1" {
      XCTAssertEqual(unbuilt, [], "every sandboxed plugin must be built and booted")
    }
    if booted == 0 {
      throw XCTSkip(
        "no built sandboxed plugin binaries (\(unbuilt.count) unbuilt) — run `mise run build:plugins`"
      )
    }
  }

  /// `realpath(3)`: the kernel's own canonical path, `/private` prefix and all.
  private static func canonicalURL(_ url: URL) -> URL {
    guard let resolved = realpath(url.path, nil) else { return url.resolvingSymlinksInPath() }
    defer { free(resolved) }
    return URL(fileURLWithPath: String(cString: resolved))
  }

  /// Spawn `executablePath` under the profile `manifest` resolves to, with
  /// the scrubbed plugin environment and one-shot `FLASH_PLUGIN_SOCK`
  /// handshake, answer its Protocol v1 `plugin.mount` and hand the running
  /// plugin to `body`; then half-close (`SHUT_WR`), which must end it cleanly.
  private func launch(
    manifest: PluginManifest, root: URL, executablePath: String,
    body: (SandboxBootDriver) throws -> Void
  ) throws {
    let dataDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-sandbox-boot/\(manifest.id)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dataDir) }
    let canonicalDataDir = Self.canonicalURL(dataDir)
    let listener = try PluginSocketTransport.makeHandshakeListener()
    let resolved = PluginSandbox.resolvedSandboxProfile(
      manifest: manifest, settings: [:], root: root, dataDir: canonicalDataDir,
      executablePath: executablePath, handshakeSocketPath: listener.path)
    let profile = try XCTUnwrap(resolved.profile, "\(manifest.id): no profile resolved")

    var environment = [
      "FLASH_PLUGIN_ID": manifest.id,
      "FLASH_PLUGIN_VERSION": manifest.version,
      "FLASH_PLUGIN_DATA_DIR": canonicalDataDir.path,
    ]
    if manifest.id == "chromium" {
      let home = canonicalDataDir.appendingPathComponent("fixture-home")
      let browserProfile = home.appendingPathComponent(
        "Library/Application Support/Google/Chrome/Default")
      try FileManager.default.createDirectory(at: browserProfile, withIntermediateDirectories: true)
      let bookmarks = """
        {"roots":{"bookmark_bar":{"children":[
          {"type":"url","name":"Sandbox bookmark","url":"\(Self.browserBookmarkURL)"}
        ]}}}
        """
      try Data(bookmarks.utf8).write(to: browserProfile.appendingPathComponent("Bookmarks"))
      environment["HOME"] = home.path
    }
    let sanitized = PluginProcess.sanitizedPluginEnvironment(
      base: ProcessInfo.processInfo.environment, overrides: environment)
    let driver = SandboxBootDriver(
      allowShortcutListing: manifest.capabilities.contains(.appleEvents)
        && manifest.appleEventsTargets.contains("com.apple.shortcuts.events"))
    let spec = PluginChildConnection.SpawnSpec(
      argv: [PluginSandbox.sandboxExecPath, "-p", profile, executablePath],
      environment: sanitized,
      workingDirectory: root.path,
      label: manifest.id)
    let connection = try PluginChildConnection.spawn(
      spec: spec,
      listener: listener,
      onEvent: { event in driver.handle(event) })
    driver.attach(connection)
    defer { connection.shutdownAndWait() }

    let mountParams = ProtocolV1.PluginMountParams(
      protocolVersion: UInt32(PluginProtocol.version), logLevel: .info, config: nil
    ).encodeBinary()
    driver.send(
      .call(
        id: 1, method: .pluginMount, deadlineMs: 10_000, trace: nil, params: mountParams))
    let reply = driver.waitForReply(id: 1, timeout: 10)
    guard case .ok(let data) = reply,
      let mount = try? ProtocolV1.PluginMountReply.decodeBinary(data)
    else {
      XCTFail("\(manifest.id): plugin.mount failed — \(driver.stderrText())")
      return
    }
    XCTAssertEqual(
      Int(mount.protocolVersion), PluginProtocol.version,
      "\(manifest.id): \(driver.stderrText())")
    try body(driver)

    connection.shutdownWrite()
    XCTAssertTrue(
      driver.waitForExit(timeout: 5),
      "\(manifest.id): did not exit on SHUT_WR — \(driver.stderrText())")
    if let status = driver.exitStatusSnapshot() {
      XCTAssertEqual(status, 0, "\(manifest.id): exit status — \(driver.stderrText())")
    }
  }

  /// The rows a live source answers one `items.query` with, nil when invalid.
  private func searchRows(
    _ driver: SandboxBootDriver, manifest: PluginManifest, source: String, id: UInt64
  ) -> [Candidate]? {
    let params = ProtocolV1.ItemsQueryParams(source: source, query: "").encodeBinary()
    driver.send(
      .call(
        id: id, method: .itemsQuery, deadlineMs: UInt64(PluginProtocol.searchDeadlineMs),
        trace: nil, params: params))
    guard let reply = driver.waitForReply(id: id, timeout: 10) else { return nil }
    return PluginWireCodec.searchRows(
      from: reply, source: source, sourceID: "plugin:\(manifest.id)")
  }

  private func boot(manifest: PluginManifest, root: URL, executablePath: String) throws {
    try launch(manifest: manifest, root: root, executablePath: executablePath) { driver in
      let browserPlugins: Set<String> = ["chromium", "firefox", "safari"]
      if !manifest.pushedSources.isEmpty, !browserPlugins.contains(manifest.id) {
        XCTAssertTrue(
          driver.waitForCatalogState(timeout: 10),
          """
          \(manifest.id): warm sources must publish under the profile — \
          logs: \(driver.logText()) stderr: \(driver.stderrText())
          """)
      }
      for (offset, source) in manifest.sources.filter({ $0.live != nil }).enumerated() {
        XCTAssertNotNil(
          searchRows(driver, manifest: manifest, source: source.name, id: UInt64(100 + offset)),
          """
          \(manifest.id): live source \(source.name) must answer items.query under the profile — \
          logs: \(driver.logText()) stderr: \(driver.stderrText())
          """)
      }
      if manifest.id == "chromium" {
        let bookmarks =
          searchRows(driver, manifest: manifest, source: "chrome.bookmarks", id: 200) ?? []
        XCTAssertTrue(
          bookmarks.contains { $0.url?.absoluteString == Self.browserBookmarkURL },
          "chromium: seeded bookmark must answer items.query under the profile — \(driver.logText())"
        )
      }
    }
  }

  /// The built `flash-sandbox-probe`, beside the test bundle.
  private func sandboxProbe() throws -> URL {
    guard FileManager.default.isExecutableFile(atPath: PluginSandbox.sandboxExecPath) else {
      throw XCTSkip("sandbox-exec unavailable")
    }
    let probe = Self.canonicalURL(
      Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        .appendingPathComponent("flash-sandbox-probe"))
    try XCTSkipUnless(
      FileManager.default.isExecutableFile(atPath: probe.path),
      "flash-sandbox-probe is not built beside the test bundle")
    return probe
  }

  /// One probe run, as `<what>: <outcome>`: under the profile a plugin with
  /// `capabilities` resolves to, or under none when `capabilities` is nil.
  private func runProbe(
    _ probe: URL, _ arguments: [String], capabilities: Set<PluginCapability>?
  ) throws -> [String: String] {
    try runProbe(
      probe, arguments,
      manifest: capabilities.map {
        PluginManifest(
          id: "probe", name: "Probe", version: "1", description: "",
          binary: "flash-sandbox-probe", capabilities: $0)
      })
  }

  /// One probe run under the profile `manifest` resolves to, with the
  /// probe's directory standing for the plugin's root, or under none.
  /// `widening` is a rule appended to that profile: what a profile would
  /// let through if it ever carried it.
  private func runProbe(
    _ probe: URL, _ arguments: [String], manifest: PluginManifest?, widening: String = ""
  ) throws -> [String: String] {
    let process = Process()
    if let manifest {
      let dataDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("flash-sandbox-probe/\(UUID().uuidString)")
      try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dataDir) }
      let profile = try XCTUnwrap(
        PluginSandbox.resolvedSandboxProfile(
          manifest: manifest, settings: [:], root: probe.deletingLastPathComponent(),
          dataDir: Self.canonicalURL(dataDir), executablePath: probe.path
        ).profile)
      process.executableURL = URL(fileURLWithPath: PluginSandbox.sandboxExecPath)
      process.arguments = ["-p", profile + widening, probe.path] + arguments
    } else {
      process.executableURL = probe
      process.arguments = arguments
    }
    process.environment = PluginProcess.sanitizedPluginEnvironment(
      base: ProcessInfo.processInfo.environment, overrides: [:])
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    let output = stdout.fileHandleForReading.readDataToEndOfFile()
    let diagnostics = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    XCTAssertEqual(
      process.terminationStatus, 0,
      "the probe ran — \(String(data: diagnostics, encoding: .utf8) ?? "")")
    var outcomes: [String: String] = [:]
    for line in (String(data: output, encoding: .utf8) ?? "").split(separator: "\n") {
      let words = line.split(separator: " ", maxSplits: 1)
      if words.count == 2 { outcomes[String(words[0])] = String(words[1]) }
    }
    return outcomes
  }

  /// Run `body` with the probe's arguments for a child this test spawns,
  /// which holds one marker in its arguments and one in its environment.
  private func withAHeldProcess<Result>(
    _ body: (_ probe: URL, _ arguments: [String]) throws -> Result
  ) throws -> Result {
    let probe = try sandboxProbe()
    let argument = "flash-probe-argument-\(UUID().uuidString)"
    let secret = "flash-probe-environment-\(UUID().uuidString)"
    let held = Process()
    held.executableURL = probe
    held.arguments = ["hold", argument]
    held.environment = ["FLASH_SANDBOX_PROBE_SECRET": secret]
    let hold = Pipe()
    held.standardInput = hold
    held.standardOutput = FileHandle.nullDevice
    try held.run()
    defer {
      hold.fileHandleForWriting.closeFile()
      held.waitUntilExit()
    }
    return try body(probe, ["process", "\(held.processIdentifier)", argument, secret])
  }

  /// The probe's reads of that child: without a sandbox, and under a
  /// plugin's profile.
  private func readsOfAHeldProcess() throws -> (
    unsandboxed: [String: String], plain: [String: String]
  ) {
    try withAHeldProcess { probe, arguments in
      (
        try runProbe(probe, arguments, capabilities: nil),
        try runProbe(probe, arguments, capabilities: [])
      )
    }
  }

  /// The reads every node and call of the probe makes of another process.
  private static let processReads = [
    "kern.procargs2", "kern.procargs", "kern.proc.pid", "kern.proc.all", "kern.proc.uid",
    "name:kern.procargs2", "name:kern.proc.pid", "proc_pidpath", "csops",
  ]

  /// Under the real profile of every sandboxed bundled plugin, the one
  /// that shows the process table included, a process reads nothing of a
  /// child this test spawned: not its arguments, not its environment, not
  /// its path, through sysctl or through libproc. No manifest opens them.
  func testNoBundledPluginReadsAnotherProcessUnderItsOwnProfile() throws {
    let manifests = try sandboxedManifests()
    XCTAssertFalse(manifests.isEmpty)
    try withAHeldProcess { probe, arguments in
      let unsandboxed = try runProbe(probe, arguments, manifest: nil)
      XCTAssertEqual(unsandboxed["kern.procargs2"], "markers:2/2", "the probe finds both")
      for (_, manifest) in manifests {
        let reads = try runProbe(probe, arguments, manifest: manifest)
        for read in Self.processReads {
          XCTAssertEqual(reads[read], "errno:\(EPERM)", "\(manifest.id): \(read)")
        }
      }
    }
  }

  /// The kernel serves the process list, and a same-user process's
  /// arguments and environment, through `sysctl` as well as through libproc.
  /// With no sandbox the probe finds both markers; under a plugin's profile
  /// every one of those nodes is refused, by MIB and by name, like libproc.
  func testASandboxedPluginReadsNoOtherProcessThroughSysctl() throws {
    let reads = try readsOfAHeldProcess()
    XCTAssertEqual(reads.unsandboxed["kern.procargs2"], "markers:2/2", "the probe finds both")
    XCTAssertEqual(reads.unsandboxed["kern.procargs"], "markers:2/2")
    XCTAssertEqual(reads.unsandboxed["name:kern.procargs2"], "markers:2/2")
    XCTAssertEqual(reads.unsandboxed["proc_pidpath"], "read")
    for node in [
      "kern.procargs2", "kern.procargs", "kern.proc.pid", "kern.proc.all", "kern.proc.uid",
      "name:kern.procargs2", "name:kern.proc.pid", "proc_pidpath",
    ] {
      XCTAssertEqual(reads.plain[node], "errno:\(EPERM)", "\(node) under a plugin's profile")
    }
  }

  /// Why no profile opens `proc_pidinfo` for another process, and why the
  /// process table is the host's to read. macOS serves the `sysctl` nodes
  /// addressed by one pid (`kern.proc.pid`, `kern.procargs`,
  /// `kern.procargs2`) to whoever may `proc_pidinfo` that process, whatever
  /// the profile says of `sysctl-read`: no rule separates them (measured on
  /// macOS 26). A profile carrying that one allow reads a same-user
  /// process's arguments and environment. A failure of the first half means
  /// macOS separated them; the profiles stay as they are either way.
  func testOpeningPidinfoWouldAlsoServeArgumentsAndEnvironment() throws {
    let widened = try withAHeldProcess { probe, arguments in
      try runProbe(
        probe, arguments,
        manifest: PluginManifest(
          id: "probe", name: "Probe", version: "1", description: "",
          binary: "flash-sandbox-probe"),
        widening: "\n(allow process-info-pidinfo (target others))")
    }
    XCTAssertEqual(widened["proc_pidpath"], "read", "the allow opens libproc")
    XCTAssertEqual(widened["kern.procargs2"], "markers:2/2")
    XCTAssertEqual(widened["kern.procargs"], "markers:2/2")
    XCTAssertEqual(widened["name:kern.procargs2"], "markers:2/2")
    XCTAssertEqual(widened["kern.proc.pid"], "read")
    XCTAssertEqual(widened["kern.proc.all"], "errno:\(EPERM)", "the list follows sysctl")
    XCTAssertEqual(widened["kern.proc.uid"], "errno:\(EPERM)")
  }

  /// `csops(2)` serves a process's code signature: its signing identifier,
  /// which names the app, its entitlements and its hash. No profile opens
  /// it for another process.
  func testNoSandboxedPluginReadsAnotherProcessCodeSignature() throws {
    let reads = try readsOfAHeldProcess()
    XCTAssertEqual(reads.unsandboxed["csops"], "read", "the probe reads it")
    XCTAssertEqual(reads.plain["csops"], "errno:\(EPERM)", "under a plugin's profile")
  }

  /// The allow-list serves what the bundled plugins and the system libraries
  /// read: each node answers under a plugin's profile exactly as it does
  /// without one. Trimming the list fails here before a plugin's values go
  /// empty. Numeric names are MIBs: the file-system table (`3.0.…`), then
  /// `getifaddrs`, the interface counters and the two routing tables
  /// (`4.17.…`).
  func testTheSysctlAllowListServesWhatBundledPluginsRead() throws {
    let probe = try sandboxProbe()
    let nodes = [
      "hw.memsize", "hw.ncpu", "hw.pagesize_compat", "kern.hostname", "kern.iossupportversion",
      "kern.memorystatus_level", "kern.osproductversion", "kern.osvariant_status",
      "security.mac.lockdown_mode_state", "vm.loadavg", "vm.swapusage",
      "3.0.1", "3.0.2.0", "3.0.2.1", "3.0.2.2", "3.0.2.30",
      "4.17.0.0.3.0", "4.17.0.0.6.0", "4.17.0.2.7.0", "4.17.0.30.7.0",
    ]
    let withheld = ["kern.bootargs", "kern.procname", "net.inet.tcp.pcblist_n"]
    let unsandboxed = try runProbe(probe, ["sysctl"] + nodes, capabilities: nil)
    XCTAssertEqual(unsandboxed["hw.memsize"], "read")
    XCTAssertEqual(unsandboxed["4.17.0.0.6.0"], "read")
    for capabilities: Set<PluginCapability> in [[], Set(PluginCapability.allCases)] {
      let sandboxed = try runProbe(
        probe, ["sysctl"] + nodes + withheld, capabilities: capabilities)
      for node in nodes {
        XCTAssertEqual(sandboxed[node], unsandboxed[node], "\(node) under a plugin's profile")
      }
      for node in withheld {
        XCTAssertEqual(sandboxed[node], "errno:\(EPERM)", "\(node) stays closed")
      }
    }
  }
}

/// Minimal host side of Protocol v1 for the sandbox boot test: collects
/// decoded frames, answers host RPCs, fires one-shot timer deadlines, and
/// retains stderr for diagnostics.
private final class SandboxBootDriver: @unchecked Sendable {
  private let lock = NSLock()
  private let allowShortcutListing: Bool
  private weak var connection: PluginChildConnection?
  private var frames: [ProtocolV1.Frame] = []
  private var landedTimers: Set<String> = []
  private var stderrLines: [String] = []
  private var exited = false
  private var exitStatus: Int32?
  private let exitSem = DispatchSemaphore(value: 0)

  init(allowShortcutListing: Bool) {
    self.allowShortcutListing = allowShortcutListing
  }

  func attach(_ connection: PluginChildConnection) {
    lock.lock()
    self.connection = connection
    lock.unlock()
  }

  func send(_ frame: ProtocolV1.Frame) {
    lock.lock()
    let conn = connection
    lock.unlock()
    _ = conn?.send(frame)
  }

  func handle(_ event: PluginChildConnection.Event) {
    switch event {
    case .frame(let frame):
      var timersToFire: [String] = []
      var hostCall: (id: UInt64, method: ProtocolV1.MethodTag, params: Data)?
      lock.lock()
      frames.append(frame)
      switch frame {
      case .call(let id, let method, _, _, let params):
        hostCall = (id, method, params)
      case .stateSet(.timers(let registrations)):
        if let decoded = PluginWireCodec.timerRegistrations(from: registrations) {
          for (name, reg) in decoded where reg.kind == .after && landedTimers.insert(name).inserted
          {
            timersToFire.append(name)
          }
        }
      default:
        break
      }
      lock.unlock()
      if let hostCall {
        answer(id: hostCall.id, method: hostCall.method, params: hostCall.params)
      }
      for name in timersToFire {
        send(.event(name: "\(ProtocolV1.HostEvents.pollPrefix)\(name)", payload: .object([:])))
      }
    case .stderrLine(let line):
      lock.lock()
      stderrLines.append(line)
      lock.unlock()
    case .exited(let status):
      lock.lock()
      let first = !exited
      exited = true
      exitStatus = status
      lock.unlock()
      if first { exitSem.signal() }
    case .malformedFrame, .transportError:
      break
    }
  }

  func waitForExit(timeout: TimeInterval) -> Bool {
    let result = exitSem.wait(timeout: .now() + timeout)
    if result == .success {
      exitSem.signal()
      return true
    }
    return false
  }

  func exitStatusSnapshot() -> Int32? {
    lock.lock()
    defer { lock.unlock() }
    return exitStatus
  }

  func stderrText() -> String {
    lock.lock()
    defer { lock.unlock() }
    return stderrLines.joined(separator: "\n")
  }

  func logText() -> String {
    lock.lock()
    defer { lock.unlock() }
    return frames.compactMap { frame -> String? in
      if case .log(_, let msg, _, _) = frame { return msg }
      return nil
    }.joined(separator: " | ")
  }

  private func answer(id: UInt64, method: ProtocolV1.MethodTag, params: Data) {
    if allowShortcutListing, method == .hostAE,
      let ae = try? ProtocolV1.HostAeParams.decodeBinary(params),
      case .shortcutsList = ae
    {
      send(
        .replyOk(id: id, method: method, payload: ProtocolV1.HostAeReply(result: "").encodeBinary())
      )
      return
    }
    send(.replyError(id: id, method: method, message: "not available in the sandbox boot test"))
  }

  func waitForReply(id: UInt64, timeout: TimeInterval) -> ProtocolV1.ReplyOutcome? {
    wait(timeout: timeout) { entries in
      for frame in entries {
        switch frame {
        case .replyOk(let replyID, _, let payload) where replyID == id:
          return .ok(payload)
        case .replyUnhandled(let replyID, _) where replyID == id:
          return .unhandled
        case .replyError(let replyID, _, let message) where replyID == id:
          return .error(message)
        default:
          break
        }
      }
      return nil
    }
  }

  func waitForCatalogState(timeout: TimeInterval) -> Bool {
    wait(timeout: timeout) { entries in
      entries.contains { frame in
        if case .stateSet(.catalog) = frame { return true }
        return false
      } ? true : nil
    } ?? false
  }

  private func wait<T>(
    timeout: TimeInterval,
    _ find: ([ProtocolV1.Frame]) -> T?
  ) -> T? {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
      lock.lock()
      let snapshot = frames
      lock.unlock()
      if let found = find(snapshot) { return found }
      Thread.sleep(forTimeInterval: 0.02)
    } while Date() < deadline
    return nil
  }
}

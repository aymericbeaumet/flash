import FlashCore
import Foundation
import XCTest
import os

@testable import flash

/// End-to-end tests for the Wave 6C `monitors` and `startup` plugins,
/// `host.notify` / `host.alert` / `host.command` / `host.status_eval` RPCs,
/// `MonitorRunsMigration`, and `host.command` security refusals.
final class BundledMonitorsStartupPluginsTests: XCTestCase {
  private var manager: PluginManager!
  private var dataDir: URL!

  override func setUpWithError() throws {
    dataDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-monitors-startup-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    manager = PluginManager(baseDataDir: dataDir)
  }

  override func tearDown() {
    manager?.stop()
    if let dataDir { try? FileManager.default.removeItem(at: dataDir) }
  }

  private func waitUntil(
    _ label: String, timeout: TimeInterval = 5, _ condition: @escaping () -> Bool
  ) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return }
      RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    XCTFail("timed out waiting for: \(label)")
  }

  private func callService(
    _ service: String, _ method: String, body: [String: Any], timeout: TimeInterval = 5
  ) throws -> [String: Any] {
    let payload = try JSONSerialization.data(withJSONObject: body)
    let exp = expectation(description: "\(service).\(method)")
    let box = OSAllocatedUnfairLock<ProtocolV1.ReplyOutcome?>(initialState: nil)
    _ = manager.invokeServiceFromHost(
      service: service, method: method, payload: payload,
      timeoutMs: UInt32(timeout * 1000)
    ) { outcome in
      box.withLock { $0 = outcome }
      exp.fulfill()
    }
    wait(for: [exp], timeout: timeout + 1)
    guard case .ok(let raw)? = box.withLock({ $0 }) else {
      XCTFail("\(service).\(method) failed: \(String(describing: box.withLock { $0 }))")
      return [:]
    }
    let reply = try ProtocolV1.ServiceCallReply.decodeBinary(raw)
    return (try? JSONSerialization.jsonObject(with: reply.payload) as? [String: Any]) ?? [:]
  }

  private func runPluginCommand(
    _ command: String, _ subcommand: String, args: [String] = []
  ) -> PluginCommandResult {
    let exp = expectation(description: "\(command) \(subcommand)")
    let box = OSAllocatedUnfairLock<PluginCommandResult?>(initialState: nil)
    let dispatched = manager.invoke(
      command: command, subcommand: subcommand, args: args
    ) { result in
      box.withLock { $0 = result }
      exp.fulfill()
    }
    XCTAssertTrue(dispatched, "command \(command) \(subcommand) should dispatch")
    wait(for: [exp], timeout: 5)
    return box.withLock { $0 } ?? PluginCommandResult(ok: false, error: "missing result")
  }

  // MARK: - Host RPC security policy & ledger migration

  func testHostCommandRefusesShellQuitReloadConfirmAndRecursiveStartup() {
    let rpc = PluginHostRPC()
    var executed = 0
    rpc.onHostCommand = { _, _, done in
      executed += 1
      done(true, "performed")
    }
    let refusedCases: [[String]] = [
      ["/bin/echo", "hi"],
      ["flash", "resident", "quit"],
      ["flash", "config", "reload"],
      ["flash", "startup", "run"],
      ["flash", "nope", "nope"],
      ["flash", "tab"],
    ]
    let scope = PluginHostRequestScope(isCurrent: { true }, servesUser: { false })
    for argv in refusedCases {
      let exp = expectation(description: argv.joined(separator: " "))
      let box = OSAllocatedUnfairLock<ProtocolV1.ReplyOutcome?>(initialState: nil)
      rpc.handleHostRequest(
        method: .hostCommand,
        params: ProtocolV1.HostCommandParams(argv: argv).encodeBinary(),
        pluginID: "test",
        capabilities: [.hostCommand],
        scope: scope
      ) { outcome in
        box.withLock { $0 = outcome }
        exp.fulfill()
      }
      wait(for: [exp], timeout: 2)
      guard case .error = box.withLock({ $0 }) else {
        XCTFail("expected refusal for \(argv)")
        continue
      }
    }
    XCTAssertEqual(executed, 0, "refused commands must never reach executor")
  }

  func testMonitorRunsMigrationCopiesLegacyLedgerWith0600PermissionsOnce() throws {
    let legacy = dataDir.appendingPathComponent("legacy-monitor-runs.json")
    let dest = dataDir.appendingPathComponent("monitors/monitor-runs.json")
    let content = Data(#"{"last_start_ms":{"disk":1700000000000}}"#.utf8)
    try content.write(to: legacy)

    MonitorRunsMigration.migrateFileIfNeeded(from: legacy, to: dest)
    XCTAssertEqual(try Data(contentsOf: dest), content)
    let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

    // Subsequent call does not overwrite newer plugin-owned data.
    let updated = Data(#"{"last_start_ms":{"disk":1800000000000}}"#.utf8)
    try updated.write(to: dest)
    MonitorRunsMigration.migrateFileIfNeeded(from: legacy, to: dest)
    XCTAssertEqual(try Data(contentsOf: dest), updated)
  }

  // MARK: - Live `monitors` plugin

  func testBundledMonitorsPluginEvaluatesAlertsNotifiesMatchesEventsAndRunsSteps() throws {
    let currentValue = OSAllocatedUnfairLock<String>(initialState: "50%")
    let alerts = OSAllocatedUnfairLock<[StatusAlert]>(initialState: [])
    let notifications = OSAllocatedUnfairLock<[NotifyCommand]>(initialState: [])
    let commands = OSAllocatedUnfairLock<[URLCommand]>(initialState: [])
    let emitted = OSAllocatedUnfairLock<[PluginEvent]>(initialState: [])

    manager.hostRPC.onHostStatusEval = { templates, _, completion in
      let val = currentValue.withLock { $0 }
      completion(templates.map { $0 == "#{flash.sysinfo.disks_percent}%%" ? val : $0 })
    }
    manager.hostRPC.onHostAlert = { alert, _ in
      alerts.withLock { $0.append(alert) }
    }
    manager.hostRPC.onHostNotify = { cmd, _, completion in
      notifications.withLock { $0.append(cmd) }
      completion(nil)
    }
    manager.hostRPC.onHostCommand = { cmd, _, completion in
      commands.withLock { $0.append(cmd) }
      completion(true, "performed")
    }
    manager.onPluginEmittedEvent = { event in
      emitted.withLock { $0.append(event) }
    }

    var config = Config()
    config.plugins.enabled = ["monitors"]
    config.plugins.watchingEnabled = false
    manager.start(config: config)
    waitUntil("monitors manifest registered") {
      self.manager.pluginStatuses().contains { $0.id == "monitors" }
    }

    let marker = dataDir.appendingPathComponent("event-fired.txt")
    let cfgBody: [String: Any] = [
      "monitors": [
        [
          "id": "disk",
          "origin": "default",
          "kind": "value",
          "enabled": true,
          "value": "#{flash.sysinfo.disks_percent}%%",
          "message": "Startup disk almost full",
          "detail": "",
          "warning": 90.0,
          "error": 97.0,
          "direction": "above",
          "interval_s": 60.0,
          "event": [],
          "app": NSNull(),
          "usb": NSNull(),
          "idle_s": 300,
          "at": [],
          "days": [],
          "run": [["flash", "alert", "dismiss"]],
          "timeout_s": 30,
          "cooldown_s": 0,
          "alert": true,
          "notify": true,
        ],
        [
          "id": "dock_usb",
          "origin": "config",
          "kind": "event",
          "enabled": true,
          "value": "",
          "message": "Dock connected",
          "detail": "",
          "warning": NSNull(),
          "error": NSNull(),
          "direction": "above",
          "interval_s": 60.0,
          "event": ["core:usb.attached"],
          "app": NSNull(),
          "usb": ["name": "caldigit"],
          "idle_s": 300,
          "at": [],
          "days": [],
          "run": [
            [
              "/bin/sh", "-c",
              "printf '%s|%s' \"$FLASH_MONITOR\" \"$FLASH_EVENT_NAME\" > '\(marker.path)'",
            ]
          ],
          "timeout_s": 30,
          "cooldown_s": 0,
          "alert": true,
          "notify": false,
        ],
      ],
      "login_env": ["PATH": "/usr/bin:/bin"],
    ]

    let configured = try callService("monitors.v1", "configure", body: cfgBody)
    XCTAssertEqual(configured["ok"] as? Bool, true)
    XCTAssertEqual(alerts.withLock { $0 }.count, 0, "50% is below warning 90%")

    // Rise above warning -> alerts, notifies, emits monitors:triggered, runs flash command.
    currentValue.withLock { $0 = "93%" }
    _ = try callService("monitors.v1", "evaluate", body: [:])
    waitUntil("disk rise alert, notification, trigger, and run") {
      alerts.withLock {
        $0.contains { $0.title == "Startup disk almost full" && $0.value == "93%" }
      }
        && !notifications.withLock { $0 }.isEmpty
        && commands.withLock { $0 }.contains(.dismissAlert)
        && emitted.withLock { $0.contains { $0.name == "monitors:triggered" } }
    }

    // Fire matching USB event -> runs executable with FLASH_MONITOR and FLASH_EVENT_NAME.
    let evReply = try callService(
      "monitors.v1", "event",
      body: [
        "name": "core:usb.attached",
        "payload": ["vendor_id": 0x2188, "product_id": 1, "name": "CalDigit TS4"],
      ])
    XCTAssertEqual(evReply["matched"] as? [String], ["dock_usb"])
    waitUntil("dock_usb executable finished and wrote marker") {
      FileManager.default.fileExists(atPath: marker.path)
    }
    XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "dock_usb|CalDigit TS4")

    // Verify private 0600 monitor-runs.json ledger was written.
    let ledger = dataDir.appendingPathComponent("monitors/monitor-runs.json")
    waitUntil("monitor-runs.json persisted") {
      FileManager.default.fileExists(atPath: ledger.path)
    }
    let attrs = try FileManager.default.attributesOfItem(atPath: ledger.path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
  }

  // MARK: - Live `startup` plugin

  func testBundledStartupPluginRunsOnceAtLaunchAndOnStartupRunCommand() throws {
    let hostCommands = OSAllocatedUnfairLock<[URLCommand]>(initialState: [])
    manager.hostRPC.onHostCommand = { cmd, _, completion in
      hostCommands.withLock { $0.append(cmd) }
      completion(true, "performed")
    }

    var config = Config()
    config.plugins.enabled = ["startup"]
    config.plugins.watchingEnabled = false
    manager.start(config: config)
    waitUntil("startup manifest registered") {
      self.manager.pluginStatuses().contains { $0.id == "startup" }
    }

    let marker = dataDir.appendingPathComponent("startup-ran.txt")
    let cfg: [String: Any] = [
      "run": [
        ["/bin/sh", "-c", "printf 'boot\n' >> '\(marker.path)'"],
        ["/bin/sh", "-c", "echo bad-step >&2; exit 2"],
        ["flash", "alert", "dismiss"],
      ],
      "timeout_s": 30,
      "login_env": ["PATH": "/usr/bin:/bin"],
    ]

    let firstLaunch = try callService("startup.v1", "run_at_launch", body: cfg)
    XCTAssertEqual(firstLaunch["started"] as? Bool, true)
    XCTAssertEqual(firstLaunch["ok"] as? Bool, false, "one step failed so ok is false")
    let reportText = try XCTUnwrap(firstLaunch["text"] as? String)
    XCTAssertTrue(reportText.contains("Ran 3 startup commands; 1 failed."), reportText)
    XCTAssertTrue(reportText.contains("exited 2"), reportText)
    XCTAssertTrue(reportText.contains("bad-step"), reportText)
    XCTAssertEqual(hostCommands.withLock { $0 }, [.dismissAlert], "continued past failing step")

    // Second run_at_launch is skipped.
    let secondLaunch = try callService("startup.v1", "run_at_launch", body: cfg)
    XCTAssertEqual(secondLaunch["started"] as? Bool, false)

    // `flash startup run` re-runs the configured list and succeeds when all steps pass.
    _ = try callService(
      "startup.v1", "configure",
      body: [
        "run": [
          ["/usr/bin/true"],
          ["flash", "alert", "dismiss"],
        ],
        "timeout_s": 30,
        "login_env": ["PATH": "/usr/bin:/bin"],
      ])
    let manual = runPluginCommand("startup", "run")
    XCTAssertTrue(manual.ok, "startup run failed: \(manual.error ?? "")")
    XCTAssertEqual(
      manual.message,
      "Ran 2 startup commands; all succeeded.\nok      /usr/bin/true\nok      flash alert dismiss")
  }
}

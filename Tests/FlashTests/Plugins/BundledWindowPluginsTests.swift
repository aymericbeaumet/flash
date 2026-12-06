import ApplicationServices
import FlashCore
import Foundation
import XCTest
import os

@testable import flash

/// End-to-end tests for the Wave 6A Seatbelt-sandboxed windowing plugins
/// (`tiling`, `scratchpad`, `marks`), `HostWindows` crash-safe unpark guard,
/// `host.windows` / `host.navigate` RPCs, and `PluginDetectSpec.optIn`.
final class BundledWindowPluginsTests: XCTestCase {
  private var manager: PluginManager!
  private var dataDir: URL!

  override func setUpWithError() throws {
    dataDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-window-plugins-\(UUID().uuidString)")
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

  private func callService(
    _ service: String, _ method: String, body: [String: Any]
  ) throws -> [String: Any] {
    let payload = try JSONSerialization.data(withJSONObject: body)
    let exp = expectation(description: "\(service).\(method)")
    let box = OSAllocatedUnfairLock<ProtocolV1.ReplyOutcome?>(initialState: nil)
    manager.invokeServiceFromHost(
      service: service, method: method, payload: payload, timeoutMs: 5_000
    ) { outcome in
      box.withLock { $0 = outcome }
      exp.fulfill()
    }
    wait(for: [exp], timeout: 5)
    guard case .ok(let raw)? = box.withLock({ $0 }) else {
      XCTFail("\(service).\(method) failed: \(String(describing: box.withLock { $0 }))")
      return [:]
    }
    let reply = try ProtocolV1.ServiceCallReply.decodeBinary(raw)
    return (try? JSONSerialization.jsonObject(with: reply.payload) as? [String: Any]) ?? [:]
  }

  // MARK: - HostWindows crash-safety & opt_in audit

  func testHostWindowsUnparksOnPluginStopAndShutdown() {
    let hostWindows = HostWindows()
    let k1 = WindowLayoutManager.WindowKey(pid: 1001, window: AXUIElementCreateApplication(1001))
    let k2 = WindowLayoutManager.WindowKey(pid: 1002, window: AXUIElementCreateApplication(1002))
    let id1 = hostWindows.windowID(for: k1)
    let id2 = hostWindows.windowID(for: k2)
    XCTAssertNotEqual(id1, id2)
    XCTAssertEqual(hostWindows.windowKey(for: id1), k1)

    let unparked = OSAllocatedUnfairLock<[HostWindows.ParkedWindow]>(initialState: [])
    hostWindows.onUnparkWindows = { items in
      unparked.withLock { $0.append(contentsOf: items) }
    }

    hostWindows.setManaged(pluginID: "tiling", active: true, windowIDs: [id1, id2])
    XCTAssertTrue(hostWindows.isOwnerActive)
    XCTAssertTrue(hostWindows.isManaged(k1))

    let frame1 = CGRect(x: 0, y: 0, width: 720, height: 900)
    let frame2 = CGRect(x: 720, y: 0, width: 720, height: 900)
    hostWindows.recordParked(pluginID: "tiling", key: k1, restoreFrame: frame1)
    hostWindows.recordParked(pluginID: "tiling", key: k2, restoreFrame: frame2)
    // Subsequent park keeps the original pre-park restoreFrame.
    hostWindows.recordParked(
      pluginID: "tiling", key: k1, restoreFrame: CGRect(x: 1439, y: 1, width: 720, height: 900))
    XCTAssertTrue(hostWindows.isParked(k1))
    XCTAssertEqual(hostWindows.parkedCount(for: "tiling"), 2)

    hostWindows.clearParked(pluginID: "tiling", key: k2)
    XCTAssertFalse(hostWindows.isParked(k2))

    hostWindows.pluginStopped(pluginID: "tiling")
    XCTAssertFalse(hostWindows.isOwnerActive)
    XCTAssertFalse(hostWindows.isManaged(k1))
    XCTAssertFalse(hostWindows.isParked(k1))
    let restored = unparked.withLock { $0 }
    XCTAssertEqual(restored.count, 1)
    XCTAssertEqual(restored.first?.key, k1)
    XCTAssertEqual(restored.first?.restoreFrame, frame1)

    let syncUnparked = OSAllocatedUnfairLock<Int>(initialState: 0)
    hostWindows.onUnparkWindowsSync = { items in
      syncUnparked.withLock { $0 += items.count }
    }
    hostWindows.recordParked(pluginID: "tiling", key: k2, restoreFrame: frame2)
    hostWindows.shutdown()
    XCTAssertEqual(syncUnparked.withLock { $0 }, 1)
    XCTAssertEqual(hostWindows.parkedCount(for: "tiling"), 0)
  }

  func testOptInDetectSpecIsNeverAutoRecommendedByAudit() throws {
    let encoded = try JSONEncoder().encode(PluginDetectSpec.optIn)
    XCTAssertEqual(String(data: encoded, encoding: .utf8), "\"opt_in\"")
    let decoded = try JSONDecoder().decode(PluginDetectSpec.self, from: encoded)
    XCTAssertEqual(decoded, .optIn)

    let probe = SystemPluginAuditor.Probe(
      hasBundle: { _ in true }, hasCLI: { _ in true }, fileExists: { _ in true })
    let result = SystemPluginAuditor.evaluate(.optIn, probe: probe)
    XCTAssertFalse(result.detected)

    let manifests = SystemPluginAuditor.bundledManifests()
    let report = SystemPluginAuditor.audit(manifests: manifests, enabledIDs: nil, probe: probe)
    XCTAssertFalse(report.recommendedIDs.contains("tiling"))
    XCTAssertTrue(report.recommendedIDs.contains("scratchpad"))
    XCTAssertTrue(report.recommendedIDs.contains("marks"))
    XCTAssertEqual(report.entries.first { $0.id == "tiling" }?.enabled, false)
    XCTAssertEqual(report.entries.first { $0.id == "tiling" }?.runtimeState, "disabled")
  }

  func testOptInTilingPluginStaysDisabledWhenPluginsEnabledIsOmitted() throws {
    let tilingRoot = TestPaths.repoRoot.appendingPathComponent("Plugins/tiling")
    let tilingManifest = try PluginManifest.load(from: tilingRoot)
    XCTAssertEqual(tilingManifest.detect, PluginDetectSpec.optIn)

    let defaultConfig = Config()
    XCTAssertNil(defaultConfig.plugins.enabled)
    XCTAssertFalse(defaultConfig.plugins.isPluginEnabled(tilingManifest, origin: .official))

    var optInConfig = Config()
    optInConfig.plugins.enabled = ["tiling"]
    XCTAssertTrue(optInConfig.plugins.isPluginEnabled(tilingManifest, origin: .official))

    // Verify PluginManager with default config (`enabled == nil`) never loads or spawns `tiling`.
    var managerConfig = Config()
    managerConfig.plugins.watchingEnabled = false
    manager.start(config: managerConfig)
    waitUntil("default non-opt-in manifests registered") {
      self.manager.pluginStatuses().contains { $0.id == "defaults" }
    }
    XCTAssertNil(
      manager.pluginStatuses().first { $0.id == "tiling" },
      "opt-in tiling plugin must never load or move windows unless explicitly enabled")
    XCTAssertFalse(manager.hostRPC.hostWindows.isOwnerActive)
  }

  // MARK: - Live Seatbelt-sandboxed `marks` plugin

  func testBundledMarksPluginSetJumpPersistAndNavigateUnderSandbox() throws {
    let raised = OSAllocatedUnfairLock<[(UInt64, Bool)]>(initialState: [])
    let navigated = OSAllocatedUnfairLock<[String]>(initialState: [])

    let sampleWindow = ProtocolV1.HostWindowEntry(
      windowID: 42,
      pid: 9001,
      bundleID: "com.mitchellh.ghostty",
      appName: "Ghostty",
      title: "work — tmux",
      windowNumber: 777,
      frame: ProtocolV1.Rect(x: 0, y: 0, width: 1200, height: 800),
      role: "AXWindow",
      subrole: "AXStandardWindow",
      minimized: false,
      onActiveSpace: true)

    manager.hostRPC.onHostWindowsRequest = { _, params, _, reply in
      switch params {
      case .focused:
        let focused = ProtocolV1.HostWindowsFocusedReply(
          pid: 9001,
          bundleID: "com.mitchellh.ghostty",
          windowID: 42,
          windowNumber: 777,
          windowTitle: "work — tmux",
          tabURL: nil,
          tmuxTarget: "tmux://work:1")
        reply(.ok(focused.encodeBinary()))
      case .list:
        let list = ProtocolV1.HostWindowsListReply(windows: [sampleWindow], focusedWindowID: 42)
        reply(.ok(list.encodeBinary()))
      case .raise(let wid, let switcher):
        raised.withLock { $0.append((wid, switcher ?? false)) }
        reply(.ok(ProtocolV1.OkReply(ok: true).encodeBinary()))
      default:
        reply(.error("unexpected host.windows op"))
      }
    }
    manager.hostRPC.onHostNavigate = { url, _, completion in
      navigated.withLock { $0.append(url.absoluteString) }
      completion(true)
    }

    var config = Config()
    config.plugins.enabled = ["marks"]
    config.plugins.watchingEnabled = false
    manager.start(config: config)
    waitUntil("marks manifest registered") {
      self.manager.pluginStatuses().contains { $0.id == "marks" }
    }

    let setRes = runPluginCommand("mark", "set", args: ["--letter=a"])
    XCTAssertTrue(setRes.ok, "mark set failed: \(setRes.error ?? "")")

    let marksFile = dataDir.appendingPathComponent("marks/marks.json")
    XCTAssertTrue(FileManager.default.fileExists(atPath: marksFile.path))
    let attrs = try FileManager.default.attributesOfItem(atPath: marksFile.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
    XCTAssertEqual(perms, 0o600)

    let jumpRes = runPluginCommand("mark", "jump", args: ["--letter=a"])
    XCTAssertTrue(jumpRes.ok, "mark jump failed: \(jumpRes.error ?? "")")
    XCTAssertEqual(raised.withLock { $0.first?.0 }, 42)
    XCTAssertEqual(navigated.withLock { $0 }, ["tmux://work:1"])
  }

  // MARK: - Live Seatbelt-sandboxed `scratchpad` plugin

  func testBundledScratchpadPluginTogglesCenteredPlacementUnderSandbox() throws {
    let placements = OSAllocatedUnfairLock<[(pid: Int32, rect: ProtocolV1.Rect, screen: String)]>(
      initialState: [])

    let screen = ProtocolV1.HostWindowScreen(
      identity: "display-main",
      frame: ProtocolV1.Rect(x: 0, y: 0, width: 1440, height: 900),
      usableFrame: ProtocolV1.Rect(x: 0, y: 0, width: 1440, height: 875),
      isMain: true,
      isActive: true)

    manager.hostRPC.onHostWindowsRequest = { _, params, _, reply in
      switch params {
      case .screens:
        reply(.ok(ProtocolV1.HostWindowsScreensReply(screens: [screen]).encodeBinary()))
      case .placeAppWindow(let pid, let frame, let screenID):
        placements.withLock { $0.append((pid, frame, screenID)) }
        let win = ProtocolV1.HostWindowEntry(
          windowID: 99,
          pid: pid,
          bundleID: "com.apple.finder",
          appName: "Finder",
          title: "Finder",
          windowNumber: 12,
          frame: frame,
          role: "AXWindow",
          subrole: "AXStandardWindow",
          minimized: false,
          onActiveSpace: true)
        reply(.ok(ProtocolV1.HostWindowsPlaceReply(placed: true, window: win).encodeBinary()))
      default:
        reply(.error("unexpected host.windows op"))
      }
    }

    var config = Config()
    config.plugins.enabled = ["scratchpad"]
    config.plugins.watchingEnabled = false
    manager.start(config: config)
    waitUntil("scratchpad manifest registered") {
      self.manager.pluginStatuses().contains { $0.id == "scratchpad" }
    }

    let res = runPluginCommand(
      "scratchpad", "toggle", args: ["--app=Finder", "--width=80%", "--height=60%"])
    XCTAssertTrue(res.ok, "scratchpad toggle failed: \(res.error ?? "")")
    let recorded = placements.withLock { $0 }
    // On headless CI without Finder running, scratchpad may hide or fail to launch;
    // when Finder is running on macOS, it places Finder centered at 80% x 60%.
    if let first = recorded.first {
      XCTAssertEqual(first.screen, "display-main")
      XCTAssertEqual(first.rect.width, 1152, accuracy: 1)
      XCTAssertEqual(first.rect.height, 525, accuracy: 1)
    }
  }

  // MARK: - Live Seatbelt-sandboxed `tiling` plugin + crash-safe unpark

  func testBundledTilingPluginTilesSwitchesWorkspacesRoutesServicesAndUnparksOnUnload() throws {
    let screen = ProtocolV1.HostWindowScreen(
      identity: "display-1",
      frame: ProtocolV1.Rect(x: 0, y: 0, width: 1440, height: 900),
      usableFrame: ProtocolV1.Rect(x: 0, y: 0, width: 1440, height: 900),
      isMain: true,
      isActive: true)

    let key1 = WindowLayoutManager.WindowKey(pid: 2001, window: AXUIElementCreateApplication(2001))
    let key2 = WindowLayoutManager.WindowKey(pid: 2002, window: AXUIElementCreateApplication(2002))
    let hostWindows = manager.hostRPC.hostWindows
    let wid1 = hostWindows.windowID(for: key1)
    let wid2 = hostWindows.windowID(for: key2)

    let win1 = ProtocolV1.HostWindowEntry(
      windowID: wid1, pid: 2001, bundleID: "com.example.One", appName: "One", title: "One",
      windowNumber: 101, frame: ProtocolV1.Rect(x: 0, y: 0, width: 600, height: 600),
      role: "AXWindow", subrole: "AXStandardWindow", minimized: false, onActiveSpace: true)
    let win2 = ProtocolV1.HostWindowEntry(
      windowID: wid2, pid: 2002, bundleID: "com.example.Two", appName: "Two", title: "Two",
      windowNumber: 102, frame: ProtocolV1.Rect(x: 100, y: 0, width: 600, height: 600),
      role: "AXWindow", subrole: "AXStandardWindow", minimized: false, onActiveSpace: true)

    let batches = OSAllocatedUnfairLock<[[ProtocolV1.HostWindowBatchOp]]>(initialState: [])
    let unparked = OSAllocatedUnfairLock<[HostWindows.ParkedWindow]>(initialState: [])
    let emitted = OSAllocatedUnfairLock<[String]>(initialState: [])

    hostWindows.onUnparkWindows = { items in
      unparked.withLock { $0.append(contentsOf: items) }
    }
    manager.onPluginEmittedEvent = { event in
      emitted.withLock { $0.append(event.name) }
    }
    manager.hostRPC.onHostWindowsRequest = { pluginID, params, _, reply in
      switch params {
      case .screens:
        reply(.ok(ProtocolV1.HostWindowsScreensReply(screens: [screen]).encodeBinary()))
      case .list:
        reply(
          .ok(
            ProtocolV1.HostWindowsListReply(windows: [win1, win2], focusedWindowID: wid1)
              .encodeBinary()))
      case .windowRules:
        reply(.ok(ProtocolV1.HostWindowsRulesReply(rules: []).encodeBinary()))
      case .setManaged(let active, let ids):
        hostWindows.setManaged(pluginID: pluginID, active: active, windowIDs: ids)
        reply(.ok(ProtocolV1.OkReply(ok: true).encodeBinary()))
      case .applyBatch(let ops):
        batches.withLock { $0.append(ops) }
        for op in ops {
          guard let key = hostWindows.windowKey(for: op.windowID) else { continue }
          if op.park {
            hostWindows.recordParked(
              pluginID: pluginID, key: key,
              restoreFrame: CGRect(x: 0, y: 0, width: 720, height: 900))
          } else {
            hostWindows.clearParked(pluginID: pluginID, key: key)
          }
        }
        reply(.ok(ProtocolV1.OkReply(ok: true).encodeBinary()))
      case .raise:
        reply(.ok(ProtocolV1.OkReply(ok: true).encodeBinary()))
      default:
        reply(.error("unexpected host.windows op"))
      }
    }

    var config = Config()
    config.plugins.enabled = ["tiling"]
    config.plugins.watchingEnabled = false
    config.plugins.settings["tiling"] = [
      "workspaces": .stringArray(["1", "2"]),
      "persist": .bool(true),
    ]
    manager.start(config: config)

    waitUntil("tiling running and initial layout applied") {
      self.manager.pluginStatuses().first { $0.id == "tiling" }?.state == "running"
        && hostWindows.isOwnerActive
        && hostWindows.isManaged(key1)
        && hostWindows.isManaged(key2)
    }

    // Both windows should have received half-screen tile frames.
    let initialOps = batches.withLock { $0.flatMap { $0 } }
    let moveOps = initialOps.filter { !$0.park }
    XCTAssertTrue(moveOps.contains { $0.windowID == wid1 && $0.frame?.width == 720 })
    XCTAssertTrue(moveOps.contains { $0.windowID == wid2 && $0.frame?.width == 720 })

    // Verify `tiling.v1` `route_window_move` and `focus_directional`.
    let routeReply = try callService(
      "tiling.v1", "route_window_move", body: ["window_id": wid1, "position": "maximized"])
    XCTAssertEqual(routeReply["handled"] as? Bool, true)

    let focusReply = try callService(
      "tiling.v1", "focus_directional", body: ["window_id": wid1, "direction": "right"])
    XCTAssertEqual(focusReply["handled"] as? Bool, true)

    // Switch to workspace "2" -> workspace "1" windows get parked and event emits.
    let switchRes = runPluginCommand("workspace", "switch", args: ["--name=2"])
    XCTAssertTrue(switchRes.ok, "workspace switch failed: \(switchRes.error ?? "")")
    XCTAssertEqual(hostWindows.parkedCount(for: "tiling"), 2)
    waitUntil("tiling:workspace.changed emitted") {
      emitted.withLock { $0.contains("tiling:workspace.changed") }
    }

    let listRes = runPluginCommand("workspace", "list")
    XCTAssertTrue(listRes.ok)
    XCTAssertTrue(listRes.message?.contains("2") == true)

    // Unloading `tiling` must unconditionally unpark both parked windows!
    XCTAssertTrue(manager.unloadPlugin(id: "tiling"))
    waitUntil("parked windows unparked on unload") {
      unparked.withLock { $0.count } == 2 && !hostWindows.isOwnerActive
    }
  }
}

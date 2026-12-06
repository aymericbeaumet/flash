import AppKit
import FlashCore
import Foundation
import XCTest
import os

@testable import flash

/// End-to-end tests for the Seatbelt-sandboxed `clipboard` plugin, core
/// `RegisterFlashlightSource`, `ClipboardHistoryMigration`, `host.clipboard`,
/// `perform(.rowAction("toggle_pin"))`, and `clipboard.history.v1`.
final class BundledClipboardPluginTests: XCTestCase {
  private var manager: PluginManager!
  private var dataDir: URL!

  private struct RecordedWrite: Equatable, Sendable {
    let id: String
    let kind: String
    let text: String
    let plain: Bool
    let paste: Bool
    let targetPID: pid_t?
  }

  private let recordedWrites = OSAllocatedUnfairLock<[RecordedWrite]>(initialState: [])
  private let recordedAlerts = OSAllocatedUnfairLock<[StatusAlert]>(initialState: [])
  private let emittedEvents = OSAllocatedUnfairLock<[String]>(initialState: [])

  private func makeConfig(historySize: Int = 1_000) -> Config {
    var config = Config()
    config.plugins.enabled = ["clipboard"]
    config.plugins.watchingEnabled = false
    config.plugins.settings["clipboard"] = ["history_size": .int(historySize)]
    return config
  }

  override func setUpWithError() throws {
    dataDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-clipboard-plugin-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    recordedWrites.withLock { $0.removeAll() }
    recordedAlerts.withLock { $0.removeAll() }
    emittedEvents.withLock { $0.removeAll() }
    manager = PluginManager(baseDataDir: dataDir)
    manager.hostRPC.onHostClipboardWrite = { [weak self] _, params, _, completion in
      guard let self else {
        completion(false)
        return
      }
      if case .write(let id, let kind, let text, _, _, _, let plain, let paste, let targetPID) =
        params
      {
        self.recordedWrites.withLock {
          $0.append(
            RecordedWrite(
              id: id, kind: kind, text: text, plain: plain, paste: paste, targetPID: targetPID))
        }
        completion(true)
      } else {
        completion(false)
      }
    }
    manager.onRowActionAlert = { [weak self] alert in
      self?.recordedAlerts.withLock { $0.append(alert) }
    }
    manager.onPluginEmittedEvent = { [weak self] event in
      self?.emittedEvents.withLock { $0.append(event.name) }
    }
  }

  override func tearDown() {
    manager?.stop()
    if let dataDir { try? FileManager.default.removeItem(at: dataDir) }
  }

  private func startClipboard(historySize: Int = 1_000) {
    manager.start(config: makeConfig(historySize: historySize))
    waitUntilTrue("clipboard plugin running") {
      self.manager.pluginStatuses().first { $0.id == "clipboard" }?.state == "running"
    }
  }

  private func callService(_ method: String, body: [String: Any]) throws -> Data {
    let payload = try JSONSerialization.data(withJSONObject: body)
    let exp = expectation(description: "service \(method)")
    let box = OSAllocatedUnfairLock<ProtocolV1.ReplyOutcome?>(initialState: nil)
    manager.invokeServiceFromHost(
      service: "clipboard.history.v1", method: method, payload: payload, timeoutMs: 5_000
    ) { outcome in
      box.withLock { $0 = outcome }
      exp.fulfill()
    }
    wait(for: [exp], timeout: 6)
    let outcome = try XCTUnwrap(box.withLock { $0 })
    guard case .ok(let raw) = outcome else {
      XCTFail("service \(method) failed: \(outcome)")
      throw NSError(domain: "BundledClipboardPluginTests", code: 1)
    }
    return try ProtocolV1.ServiceCallReply.decodeBinary(raw).payload
  }

  func testRecordPaginateTogglePinRestoreAndDeleteThroughSandboxedPlugin() throws {
    startClipboard(historySize: 3)
    XCTAssertTrue(
      manager.hasListener(for: .clipboardChanged), "clipboard must listen to core:clipboard.changed"
    )

    let id1 = String(repeating: "a", count: 32)
    let id2 = String(repeating: "b", count: 32)
    let id3 = String(repeating: "c", count: 32)
    for (id, text) in [(id1, "first line\nmore text"), (id2, "second copy"), (id3, "third copy")] {
      manager.emit(
        PluginEvent(
          .clipboardChanged,
          payload: ["op": "record", "id": id, "kind": "text", "text": text]))
    }

    waitUntilTrue("three rows published to catalog") {
      self.manager.catalogStore.rows(for: "clipboard").count == 3
    }

    // Verify pushed rows have default_pool=false, preserveOrder, toggle_pin metadata, and !clip bang.
    let source = try XCTUnwrap(manager.sources.first { $0.identifier == "plugin:clipboard" })
    XCTAssertEqual(source.candidateSourceDescriptors.map(\.defaultPool), [false, false])
    XCTAssertTrue(
      source.candidateSourceDescriptors.allSatisfy { $0.rowActions.contains(.togglePin) })
    XCTAssertEqual(manager.bangCandidateScope(token: "clip"), .type("clipboard"))

    // Pagination returns newest-first order.
    let page1 = try JSONDecoder().decode(
      ClipboardHistoryPage.self, from: try callService("page", body: ["offset": 0]))
    XCTAssertEqual(page1.total, 3)
    XCTAssertEqual(page1.entries.map(\.id), [id3, id2, id1])
    XCTAssertNil(page1.nextOffset)

    // Pin id1 via `performRowAction(.togglePin)` -> moves id1 to pinned & emits history.changed.
    let rows = manager.catalogStore.rows(for: "clipboard")
    let row1 = try XCTUnwrap(rows.first { $0.sourcePayload == id1 })
    let env = FlashSourceEnvironment(runningApplications: [])
    let actionResult = source.performRowAction(.togglePin, on: row1, in: env)
    guard case .handled(let followPayload, let followSource) = actionResult else {
      return XCTFail("expected .handled, got \(actionResult)")
    }
    XCTAssertEqual(followPayload, id1)
    XCTAssertEqual(followSource, "clipboard.pinned")

    waitUntilTrue("id1 promoted to clipboard.pinned") {
      self.manager.catalogStore.rows(for: "clipboard").first(where: { $0.sourcePayload == id1 })?
        .source == "clipboard.pinned"
    }
    XCTAssertTrue(emittedEvents.withLock { $0.contains("clipboard:history.changed") })

    // Pinned id1 ranks first in page output.
    let pinnedPage = try JSONDecoder().decode(
      ClipboardHistoryPage.self, from: try callService("page", body: ["offset": 0]))
    XCTAssertEqual(pinnedPage.entries.first?.id, id1)
    XCTAssertEqual(pinnedPage.entries.first?.pinned, true)

    // Capacity is 3 -> pinning 2 entries succeeds (leaves 1 unpinned slot); pinning 3rd triggers full alert!
    let pin2 = try XCTUnwrap(
      JSONSerialization.jsonObject(
        with: try callService("pin", body: ["id": id2, "pinned": true])) as? [String: Any])
    XCTAssertEqual(pin2["status"] as? String, "changed")

    let row3 = try XCTUnwrap(
      manager.catalogStore.rows(for: "clipboard").first { $0.sourcePayload == id3 })
    _ = source.performRowAction(.togglePin, on: row3, in: env)
    waitUntilTrue("full pin alert delivered") {
      !self.recordedAlerts.withLock(\.isEmpty)
    }

    // Restore id2 via `clipboard.history.v1` `restore` -> invokes `host.clipboard write` under servesUser!
    let restoreJSON = try XCTUnwrap(
      JSONSerialization.jsonObject(
        with: try callService("restore", body: ["id": id2, "paste": true, "plain": true]))
        as? [String: Any])
    XCTAssertEqual(restoreJSON["ok"] as? Bool, true)
    XCTAssertEqual(
      recordedWrites.withLock { $0.last },
      RecordedWrite(
        id: id2, kind: "text", text: "second copy", plain: true, paste: true, targetPID: nil))

    // Resolve candidate with Option variant -> copy-only (`paste: false`).
    let resolveExp = expectation(description: "resolve option copy")
    source.resolveCandidate(
      row1,
      request: CandidateResolutionRequest(variant: .option, targetPID: 999),
      in: env
    ) { _ in resolveExp.fulfill() }
    wait(for: [resolveExp], timeout: 5)
    XCTAssertEqual(
      recordedWrites.withLock { $0.last },
      RecordedWrite(
        id: id1, kind: "text", text: "first line\nmore text", plain: false, paste: false,
        targetPID: 999))

    // Delete id2 via `clipboard.history.v1`.
    let delJSON = try XCTUnwrap(
      JSONSerialization.jsonObject(with: try callService("delete", body: ["id": id2]))
        as? [String: Any])
    XCTAssertEqual(delJSON["ok"] as? Bool, true)
    let afterDelete = try JSONDecoder().decode(
      ClipboardHistoryPage.self, from: try callService("page", body: ["offset": 0]))
    XCTAssertEqual(afterDelete.total, 2)
    XCTAssertFalse(afterDelete.entries.contains { $0.id == id2 })
  }

  func testClipboardHistoryMigrationCopiesCoreHistoryAndImagesWithPrivatePermissions() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-clip-migrate-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    let coreDir = temp.appendingPathComponent("core-clipboard", isDirectory: true)
    let coreImages = coreDir.appendingPathComponent("images", isDirectory: true)
    let pluginDir = temp.appendingPathComponent("plugin-clipboard", isDirectory: true)
    try FileManager.default.createDirectory(at: coreImages, withIntermediateDirectories: true)
    let id = String(repeating: "f", count: 32)
    let sampleHistory = Data(
      "[{\"id\":\"\(id)\",\"kind\":\"text\",\"text\":\"migrated\",\"files\":[]}]".utf8)
    try sampleHistory.write(to: coreDir.appendingPathComponent("history.json"))
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: coreImages.appendingPathComponent("\(id).png"))

    ClipboardHistoryMigration.migrateIfNeeded(into: pluginDir, from: [coreDir])

    let migratedHistory = try Data(contentsOf: pluginDir.appendingPathComponent("history.json"))
    XCTAssertEqual(migratedHistory, sampleHistory)
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: pluginDir.appendingPathComponent("images/\(id).png").path))
    let perms =
      try FileManager.default.attributesOfItem(
        atPath: pluginDir.appendingPathComponent("history.json").path)[.posixPermissions] as? Int
    XCTAssertEqual(perms, 0o600)
  }

  func testRegisterFlashlightSourceListsRegistersAndDelivers() {
    let entries = [
      RegisterStore.Entry(name: "a", text: "alpha\nbeta", kind: "named", truncated: false)
    ]
    var delivered: (String?, ClipboardRowDelivery, pid_t?)?
    let source = RegisterFlashlightSource(
      registers: { entries },
      deliver: { row, delivery, pid in
        delivered = (row.sourcePayload, delivery, pid)
      })
    let rows = source.rows()
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows[0].title, "\"a alpha")
    XCTAssertEqual(rows[0].source, RegisterFlashlightSource.registersLabel)
    XCTAssertEqual(rows[0].kind, RegisterFlashlightSource.registerKind)

    let exp = expectation(description: "resolve register")
    source.resolveCandidate(
      rows[0],
      request: CandidateResolutionRequest(variant: .shift, targetPID: 42),
      in: FlashSourceEnvironment(runningApplications: [])
    ) { resolution in
      XCTAssertTrue(resolution.didResolve)
      XCTAssertNil(resolution.targetPID)
      exp.fulfill()
    }
    wait(for: [exp], timeout: 2)
    XCTAssertEqual(delivered?.0, "a")
    XCTAssertEqual(delivered?.1, .pastePlain)
    XCTAssertEqual(delivered?.2, 42)
  }
}

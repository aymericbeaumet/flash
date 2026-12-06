import FlashCore
import Foundation
import XCTest

@testable import flash

extension PluginWireCodec.DecodedPublish {
  /// A publish as the store receives it, every row costing `bytesPerRow` on
  /// the wire.
  static func rows(
    _ rows: [Candidate], source: String? = nil, bytesPerRow: Int = 10
  ) -> PluginWireCodec.DecodedPublish {
    PluginWireCodec.DecodedPublish(
      source: source, rows: rows, rowBytes: Array(repeating: bytesPerRow, count: rows.count))
  }
}

/// Protocol v1 catalog `state_set` (`StateSetPayload.catalog`), O(k) delta
/// `state_patch` upserts/removals, quota enforcement, and CAS drop-vs-publish
/// resurrection prevention.
final class PluginCatalogPublishTests: XCTestCase {
  private func item(_ id: String, source: String, title: String) -> ProtocolV1.Item {
    ProtocolV1.Item(id: id, source: source, title: title)
  }

  private func candidate(_ title: String, source: String, id: String? = nil) -> Candidate {
    var meta: [String: String] = [CandidateMetadataKey.source: source]
    if let id { meta[CandidateMetadataKey.itemID] = id }
    return Candidate(title: title, metadata: meta)
  }

  // MARK: - Protocol v1 state_set & state_patch decoding

  func testCatalogStateSetDecodesAndEnforcesSourceAndQuotas() throws {
    let items = [
      item("1", source: "s", title: "Alpha"),
      item("2", source: "s", title: "Beta"),
    ]
    let encoded = ProtocolV1.StateSetPayload.catalog(source: "s", items: items).encodeBinary()
    guard
      case .catalog(let decodedSource, let decodedItems) =
        try ProtocolV1.StateSetPayload.decodeBinary(encoded)
    else {
      XCTFail("expected catalog state payload")
      return
    }
    let decoded = try XCTUnwrap(
      PluginWireCodec.catalogState(
        source: decodedSource, items: decodedItems, sourceID: "plugin:p",
        allowedSources: ["s", "t"]))
    XCTAssertEqual(decoded.source, "s")
    XCTAssertEqual(decoded.rows.map(\.title), ["Alpha", "Beta"])
    XCTAssertEqual(
      decoded.rows.map { $0.metadata[CandidateMetadataKey.itemID] }, ["1", "2"])

    // Undeclared source or mismatched item source rejects whole.
    XCTAssertNil(
      PluginWireCodec.catalogState(
        source: "u", items: items, sourceID: "plugin:p", allowedSources: ["s"]))
    let mixed = [
      item("1", source: "s", title: "Alpha"),
      item("2", source: "t", title: "WrongSource"),
    ]
    XCTAssertNil(
      PluginWireCodec.catalogState(
        source: "s", items: mixed, sourceID: "plugin:p", allowedSources: ["s", "t"]))

    // Over row quota rejects whole.
    let tooMany = (0..<(PluginProtocol.maxCatalogRows + 1)).map {
      item("\($0)", source: "s", title: "R\($0)")
    }
    XCTAssertNil(
      PluginWireCodec.catalogState(
        source: "s", items: tooMany, sourceID: "plugin:p", allowedSources: ["s"]))
  }

  func testCatalogPatchAppliesIncrementalUpsertAndRemoveByID() throws {
    let store = PluginCatalogStore()
    let initial = try XCTUnwrap(
      PluginWireCodec.catalogState(
        source: "tabs",
        items: [
          item("t1", source: "tabs", title: "First"),
          item("t2", source: "tabs", title: "Second"),
          item("t3", source: "tabs", title: "Third"),
        ],
        sourceID: "plugin:browsers",
        allowedSources: ["tabs"]))
    XCTAssertEqual(store.publish(pluginID: "browsers", initial), .stored)
    XCTAssertEqual(store.rows(for: "browsers").map(\.title), ["First", "Second", "Third"])

    // Delta patch: update t2 in-place, add t4, remove t1.
    let patch = try XCTUnwrap(
      PluginWireCodec.catalogPatch(
        source: "tabs",
        upsert: [
          item("t2", source: "tabs", title: "Second (Edited)"),
          item("t4", source: "tabs", title: "Fourth"),
        ],
        remove: ["t1"],
        sourceID: "plugin:browsers",
        allowedSources: ["tabs"]))
    XCTAssertEqual(store.patch(pluginID: "browsers", patch), .stored)
    XCTAssertEqual(
      store.rows(for: "browsers").map(\.title),
      ["Second (Edited)", "Third", "Fourth"])

    // Repeating identical upsert + nonexistent remove is a no-op (.unchanged).
    let noop = try XCTUnwrap(
      PluginWireCodec.catalogPatch(
        source: "tabs",
        upsert: [item("t2", source: "tabs", title: "Second (Edited)")],
        remove: ["missing"],
        sourceID: "plugin:browsers",
        allowedSources: ["tabs"]))
    let genBefore = store.entry(for: "browsers")?.generation
    XCTAssertEqual(store.patch(pluginID: "browsers", noop), .unchanged)
    XCTAssertEqual(store.entry(for: "browsers")?.generation, genBefore)

    // Removing all remaining items empties the source cleanly.
    let clearAll = try XCTUnwrap(
      PluginWireCodec.catalogPatch(
        source: "tabs",
        upsert: [],
        remove: ["t2", "t3", "t4"],
        sourceID: "plugin:browsers",
        allowedSources: ["tabs"]))
    XCTAssertEqual(store.patch(pluginID: "browsers", clearAll), .stored)
    XCTAssertTrue(store.rows(for: "browsers").isEmpty)
  }

  func testCatalogPatchRejectsOverQuotaAndExceedingMaxOps() throws {
    let overOps = (0..<(PluginProtocol.maxPatchOps + 1)).map { "\($0)" }
    XCTAssertNil(
      PluginWireCodec.catalogPatch(
        source: "s", upsert: [], remove: overOps, sourceID: "plugin:p", allowedSources: ["s"]))

    let store = PluginCatalogStore()
    let rows = (0..<PluginProtocol.maxCatalogRows).map {
      candidate("Row \($0)", source: "a", id: "id-\($0)")
    }
    XCTAssertEqual(store.publish(pluginID: "p", .rows(rows, source: "a")), .stored)
    // One more row via patch exceeds maxCatalogRows -> .overQuota, store untouched.
    XCTAssertEqual(
      store.patch(
        pluginID: "p", source: "a", upsert: [candidate("Overflow", source: "a", id: "overflow")],
        remove: []),
      .overQuota)
    XCTAssertEqual(store.rows(for: "p").count, PluginProtocol.maxCatalogRows)
    // Replacing an existing id at the row limit succeeds!
    XCTAssertEqual(
      store.patch(
        pluginID: "p", source: "a", upsert: [candidate("Updated 0", source: "a", id: "id-0")],
        remove: []),
      .stored)
    XCTAssertEqual(store.rows(for: "p").first?.title, "Updated 0")
  }

  /// Regression test for the CAS resurrection race: a `drop(pluginID:)` that
  /// lands while `publish` or `patch` is preparing rows off-lock must abort
  /// the commit rather than resurrecting rows for a dropped plugin.
  func testConcurrentDropPreventsPublishAndPatchResurrection() {
    let store = PluginCatalogStore()
    XCTAssertEqual(
      store.publish(pluginID: "p", .rows([candidate("Old", source: "a", id: "1")], source: "a")),
      .stored)

    var droppedOnce = false
    store.beforeCommitHook = {
      guard !droppedOnce else { return }
      droppedOnce = true
      store.drop(pluginID: "p")
    }
    XCTAssertEqual(
      store.publish(pluginID: "p", .rows([candidate("New", source: "a", id: "2")], source: "a")),
      .dropped)
    XCTAssertTrue(store.rows(for: "p").isEmpty, "dropped plugin must not be resurrected by publish")

    // Same invariant for `patch`.
    store.beforeCommitHook = nil
    XCTAssertEqual(
      store.publish(pluginID: "p", .rows([candidate("Fresh", source: "a", id: "3")], source: "a")),
      .stored)
    droppedOnce = false
    store.beforeCommitHook = {
      guard !droppedOnce else { return }
      droppedOnce = true
      store.drop(pluginID: "p")
    }
    XCTAssertEqual(
      store.patch(
        pluginID: "p", source: "a", upsert: [candidate("Patched", source: "a", id: "4")],
        remove: []),
      .dropped)
    XCTAssertTrue(store.rows(for: "p").isEmpty, "dropped plugin must not be resurrected by patch")
  }

  // MARK: - Per-source merge & quotas

  func testASourcePublishReplacesThatSourceAlone() {
    let store = PluginCatalogStore()
    let a1 = candidate("A1", source: "a")
    let b1 = candidate("B1", source: "b")
    let b2 = candidate("B2", source: "b")
    let c1 = candidate("C1", source: "c")
    XCTAssertEqual(store.publish(pluginID: "p", .rows([a1, b1])), .stored)
    XCTAssertEqual(store.publish(pluginID: "p", .rows([b2], source: "b")), .stored)
    XCTAssertEqual(store.rows(for: "p").map(\.title), ["A1", "B2"])
    XCTAssertEqual(store.entry(for: "p")?.generation, 2)
    XCTAssertEqual(store.publish(pluginID: "p", .rows([b2], source: "b")), .unchanged)
    XCTAssertEqual(store.entry(for: "p")?.generation, 2)
    XCTAssertEqual(store.publish(pluginID: "p", .rows([c1], source: "c")), .stored)
    XCTAssertEqual(store.rows(for: "p").map(\.title), ["A1", "B2", "C1"])
    XCTAssertEqual(store.publish(pluginID: "p", .rows([], source: "a")), .stored)
    XCTAssertEqual(store.rows(for: "p").map(\.title), ["B2", "C1"])
    XCTAssertEqual(store.publish(pluginID: "p", .rows([], source: "a")), .unchanged)
    XCTAssertEqual(store.publish(pluginID: "p", .rows([c1, a1, b1])), .stored)
    XCTAssertEqual(store.rows(for: "p").map(\.title), ["C1", "A1", "B1"])
    XCTAssertEqual(store.publish(pluginID: "q", .rows([b1], source: "b")), .stored)
    XCTAssertEqual(store.rows(for: "q").map(\.title), ["B1"])
  }

  func testQuotasBoundTheWholeCatalogAfterAMerge() {
    let store = PluginCatalogStore()
    let rows = { (count: Int, source: String) -> [Candidate] in
      (0..<count).map { self.candidate("\(source)\($0)", source: source) }
    }
    let rowLimit = PluginProtocol.maxCatalogRows
    XCTAssertEqual(store.publish(pluginID: "p", .rows(rows(6_000, "a"), source: "a")), .stored)
    XCTAssertEqual(
      store.publish(pluginID: "p", .rows(rows(rowLimit - 6_000, "b"), source: "b")), .stored)
    XCTAssertEqual(store.rows(for: "p").count, rowLimit)
    XCTAssertEqual(
      store.publish(pluginID: "p", .rows(rows(rowLimit - 6_000 + 1, "b"), source: "b")),
      .overQuota)
    XCTAssertEqual(store.rows(for: "p").count, rowLimit)

    let byteStore = PluginCatalogStore()
    let spans = PluginProtocol.maxCatalogBytes - 5
    let perRow = spans / 4
    let a = PluginWireCodec.DecodedPublish(
      source: "a", rows: rows(2, "a"), rowBytes: [perRow, perRow])
    XCTAssertEqual(byteStore.publish(pluginID: "p", a), .stored)
    let b = PluginWireCodec.DecodedPublish(
      source: "b", rows: rows(2, "b"), rowBytes: [perRow, perRow + spans % 4])
    XCTAssertEqual(byteStore.publish(pluginID: "p", b), .stored)
    XCTAssertEqual(byteStore.entry(for: "p")?.encodedBytes, PluginProtocol.maxCatalogBytes)
    let over = PluginWireCodec.DecodedPublish(
      source: "b", rows: [candidate("b0", source: "b"), candidate("b1+", source: "b")],
      rowBytes: [perRow, perRow + spans % 4 + 1])
    XCTAssertEqual(byteStore.publish(pluginID: "p", over), .overQuota)
    XCTAssertEqual(byteStore.entry(for: "p")?.encodedBytes, PluginProtocol.maxCatalogBytes)
  }
}

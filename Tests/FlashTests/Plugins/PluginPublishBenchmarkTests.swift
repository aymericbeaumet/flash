import FlashCore
import Foundation
import XCTest

@testable import flash

/// Report-only benchmark of a Protocol v1 browsers-sized catalog (`state.set`
/// binary vs O(k) delta `state.patch`). Asserts correctness rather than wall
/// time.
final class PluginPublishBenchmarkTests: XCTestCase {
  static let rowCount = 3_187

  static func syntheticItems(count: Int = rowCount) -> [ProtocolV1.Item] {
    (0..<count).map { index in
      ProtocolV1.Item(
        id: "tab-\(index)",
        source: "firefox.history",
        title: "Row \(index): documentation, issue #\(index)",
        subtitle: "history",
        url: "https://example.com/docs/section-\(index % 97)/page-\(index)?ref=flash",
        metadata: [
          "kind": "history",
          "bundle_id": "org.mozilla.firefox",
          "pid": "4242",
        ])
    }
  }

  private func median(_ samples: [Double]) -> Double {
    let sorted = samples.sorted()
    return sorted[sorted.count / 2]
  }

  private func timed(_ body: () -> Void) -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    body()
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
  }

  func testCatalogStateSetAndDeltaPatchBenchmarks() throws {
    let items = Self.syntheticItems()
    let frame = ProtocolV1.Frame.stateSet(.catalog(source: "firefox.history", items: items))
    let socketFrame = try PluginWireCodec.encodeFrame(frame)
    let wireBytes = socketFrame.wireData()
    let store = PluginCatalogStore()

    var decodeSamples: [Double] = []
    var patchSamples: [Double] = []
    var lastDecoded: PluginWireCodec.DecodedPublish?

    for i in 0..<5 {
      decodeSamples.append(
        timed {
          if let decodedFrame = try? PluginWireCodec.decodeFrame(socketFrame),
            case .stateSet(.catalog(let source, let decodedItems)) = decodedFrame
          {
            lastDecoded = PluginWireCodec.catalogState(
              source: source, items: decodedItems, sourceID: "plugin:bench",
              allowedSources: ["firefox.history"])
          }
        })
      let publish = try XCTUnwrap(lastDecoded)
      if i == 0 {
        XCTAssertEqual(store.publish(pluginID: "bench", publish), .stored)
      }
      let delta = try XCTUnwrap(
        PluginWireCodec.catalogPatch(
          source: "firefox.history",
          upsert: [
            ProtocolV1.Item(
              id: "tab-0", source: "firefox.history", title: "Updated tab \(i)",
              url: "https://example.com/updated/\(i)")
          ],
          remove: [],
          sourceID: "plugin:bench",
          allowedSources: ["firefox.history"]))
      patchSamples.append(timed { _ = store.patch(pluginID: "bench", delta) })
    }

    XCTAssertEqual(store.rows(for: "bench").count, Self.rowCount)
    XCTAssertEqual(store.rows(for: "bench").first?.title, "Updated tab 4")
    FlashLog.info(
      String(
        format: "[bench] v1 wire_bytes=%d decode_ms=%.2f delta_patch_ms=%.3f",
        wireBytes.count, median(decodeSamples), median(patchSamples)))
  }
}

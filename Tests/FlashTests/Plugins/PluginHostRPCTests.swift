import Foundation
import XCTest

@testable import flash

final class PluginHostRPCTests: XCTestCase {
  func testNativePIDBoundariesRejectInvalidValuesAndMalformedBytesBeforeSideEffects() throws {
    let rpc = PluginHostRPC()
    rpc.onSyntheticKeysRequested = { _, _, _, _ in XCTFail("invalid PID reached input synthesis") }

    let chord = ProtocolV1.KeyChord(keyCode: 0, modifiers: [.command])
    let nonPositivePIDs: [Int32] = [0, -1, Int32.min]

    var cases: [(label: String, method: ProtocolV1.MethodTag, params: Data)] = []
    for badPID in nonPositivePIDs {
      cases.append(
        (
          "activate(\(badPID))", .hostApp,
          ProtocolV1.HostAppParams.activate(pid: badPID, allWindows: nil, restoreMinimized: nil)
            .encodeBinary()
        ))
      cases.append(
        (
          "postKeys(\(badPID))", .hostApp,
          ProtocolV1.HostAppParams.postKeys(pid: badPID, keys: [chord], intervalMs: nil)
            .encodeBinary()
        ))
      cases.append(
        (
          "ax.snapshot.windows(\(badPID))", .hostAX,
          ProtocolV1.HostAxParams.snapshot(
            root: .windows, pid: badPID, follow: nil, collect: nil, pruneRoles: nil, maxNodes: nil
          ).encodeBinary()
        ))
      cases.append(
        (
          "ax.snapshot.menuBar(\(badPID))", .hostAX,
          ProtocolV1.HostAxParams.snapshot(
            root: .menuBar, pid: badPID, follow: nil, collect: nil, pruneRoles: nil, maxNodes: nil
          ).encodeBinary()
        ))
      cases.append(
        (
          "processTable.tree(\(badPID))", .hostProcessTable,
          ProtocolV1.HostProcessTableParams.tree(root: badPID).encodeBinary()
        ))
    }

    // Binary wire corruption: truncated i32, oversized 8-byte i64 overflow trailing bytes, and invalid tags.
    var activateWith64BitOverflow = ProtocolV1.BinaryWriter()
    activateWith64BitOverflow.writeU8(0)  // HostAppParams.activate
    activateWith64BitOverflow.writeI64(2_147_483_648)
    cases.append(("activate(truncated)", .hostApp, Data([0, 0x01, 0x00])))
    cases.append(("activate(i64-trailing)", .hostApp, activateWith64BitOverflow.finish()))

    var postKeysTrailing = ProtocolV1.HostAppParams.postKeys(
      pid: 123, keys: [chord], intervalMs: nil
    ).encodeBinary()
    postKeysTrailing.append(0x00)
    cases.append(("postKeys(truncated)", .hostApp, Data([2, 0x01, 0x00])))
    cases.append(("postKeys(trailing)", .hostApp, postKeysTrailing))

    var axSnapshotTrailing = ProtocolV1.HostAxParams.snapshot(
      root: .windows, pid: 123, follow: nil, collect: nil, pruneRoles: nil, maxNodes: nil
    ).encodeBinary()
    axSnapshotTrailing.append(0x00)
    cases.append(("ax.snapshot(truncated-pid)", .hostAX, Data([0, 0, 1, 0x01])))
    cases.append(("ax.snapshot(invalid-option-tag)", .hostAX, Data([0, 0, 2])))
    cases.append(("ax.snapshot(trailing)", .hostAX, axSnapshotTrailing))

    for testCase in cases {
      let replied = expectation(
        description: "\(testCase.method.wireName) rejects \(testCase.label)")
      rpc.handleHostRequest(
        method: testCase.method, params: testCase.params, pluginID: "test",
        capabilities: [.appControl, .accessibility, .processTable],
        scope: PluginHostRequestScope(isCurrent: { true })
      ) { outcome in
        guard case .error = outcome else {
          XCTFail("\(testCase.method.wireName) accepted \(testCase.label): \(outcome)")
          replied.fulfill()
          return
        }
        replied.fulfill()
      }
      wait(for: [replied], timeout: 1)
    }
  }
}

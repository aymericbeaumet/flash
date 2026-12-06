import CryptoKit
import Foundation

/// Pure digest & reload-classification helpers for per-plugin blue-green
/// dynamic reload.
///
/// Computing SHA-256 over the plugin binary and `manifest.json` avoids spurious
/// reloads when parent-directory metadata changes without altering bytes, and
/// lets `PluginProcess` distinguish an in-place `.binaryOnly` blue-green swap
/// from a `.manifestChanged` reconciliation that must re-check `NamespaceLedger`.
enum PluginReloadCoordinator {
  enum ChangeKind: Equatable, Sendable {
    case none
    case binaryOnly
    case manifestChanged
  }

  enum ReloadOutcome: Equatable, Sendable {
    case swapped(snapshotBytes: Int, drainedCalls: Int)
    case restarted
    case rolledBack(reason: String)
    case skipped(reason: String)

    var succeeded: Bool {
      switch self {
      case .swapped, .restarted: return true
      case .rolledBack, .skipped: return false
      }
    }
  }

  struct PluginFilesDigest: Equatable, Sendable {
    var manifestSHA256: String?
    var binarySHA256: String?

    static func capture(manifestURL: URL, binaryURL: URL?) -> PluginFilesDigest {
      PluginFilesDigest(
        manifestSHA256: sha256Hex(of: manifestURL),
        binarySHA256: binaryURL.flatMap(sha256Hex(of:)))
    }
  }

  /// Streams a file in fixed chunks and returns its lowercase SHA-256 hex
  /// digest, or `nil` when the file is absent or unreadable.
  static func sha256Hex(of url: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    var hasher = SHA256()
    while true {
      let chunk: Data
      do {
        guard let read = try handle.read(upToCount: 65_536), !read.isEmpty else { break }
        chunk = read
      } catch {
        return nil
      }
      hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// Compares a newly captured digest against the previous baseline.
  static func classifyChange(
    previous: PluginFilesDigest?,
    current: PluginFilesDigest
  ) -> ChangeKind {
    guard let previous else { return .none }
    if previous.manifestSHA256 != current.manifestSHA256 {
      return .manifestChanged
    }
    if previous.binarySHA256 != current.binarySHA256 {
      return .binaryOnly
    }
    return .none
  }

  /// Validates a snapshot returned by `plugin.snapshot` against the Protocol v1
  /// 256 KiB budget. Returns `nil` when empty or over budget (with a warning).
  static func validateSnapshot(_ state: Data?, pluginID: String) -> Data? {
    guard let state, !state.isEmpty else { return nil }
    guard state.count <= PluginProtocol.maxSnapshotBytes else {
      FlashLog.warn(
        "[plugin] snapshot rejected: \(state.count) bytes exceeds \(PluginProtocol.maxSnapshotBytes)",
        fields: ["id": pluginID, "bytes": "\(state.count)"])
      return nil
    }
    return state
  }
}

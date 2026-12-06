import Darwin
import FlashCore
import Foundation

/// Compact binary-plist index cache for parsed, validated `PluginManifest`
/// descriptors (`~/Library/Application Support/Flash/manifests.cache`).
///
/// On startup across dozens or hundreds of installed plugins, each plugin's
/// `manifest.json` (or embedded `FLSHMETA` standalone binary when `manifest.json`
/// is absent) is stat'd once (`mtime`, `ctime`, `size`, `inode`). Unchanged
/// entries are served straight from the binary cache with zero JSON parsing;
/// any added, removed, or modified manifest invalidates its entry immediately
/// and updates the cache atomically.
final class ManifestIndexCache: @unchecked Sendable {
  private static let magic: [UInt8] = [0x46, 0x4C, 0x4D, 0x43]  // "FLMC"
  private static let formatVersion: UInt32 = 1

  struct FileFingerprint: Codable, Equatable, Sendable {
    var mtimeSec: Int64
    var mtimeNsec: Int64
    var ctimeSec: Int64
    var ctimeNsec: Int64
    var size: Int64
    var inode: UInt64

    static func capture(atPath path: String) -> FileFingerprint? {
      var st = stat()
      guard stat(path, &st) == 0 else { return nil }
      return FileFingerprint(
        mtimeSec: Int64(st.st_mtimespec.tv_sec),
        mtimeNsec: Int64(st.st_mtimespec.tv_nsec),
        ctimeSec: Int64(st.st_ctimespec.tv_sec),
        ctimeNsec: Int64(st.st_ctimespec.tv_nsec),
        size: Int64(st.st_size),
        inode: UInt64(st.st_ino))
    }
  }

  private struct CachedEntry: Codable, Equatable {
    var fingerprint: FileFingerprint
    var manifest: PluginManifest
  }

  private struct CacheEnvelope: Codable {
    var entries: [String: CachedEntry]
  }

  struct LoadBatch {
    var results: [(root: URL, result: Result<PluginManifest, Error>)]
    var cacheHits: Int
    var cacheMisses: Int
  }

  let cacheURL: URL
  private let lock = NSLock()
  private var loadedFromDisk = false
  private var entries: [String: CachedEntry] = [:]

  init(cacheURL: URL = ManifestIndexCache.defaultCacheURL()) {
    self.cacheURL = cacheURL
  }

  static func defaultCacheURL() -> URL {
    guard NSClassFromString("XCTestCase") == nil else { return testCacheURL }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Flash/manifests.cache")
  }

  private static let testCacheURL = FileManager.default.temporaryDirectory
    .appendingPathComponent(
      "flash-manifests-cache-\(ProcessInfo.processInfo.processIdentifier).cache")

  /// Load and validate all manifests for `roots`, serving unchanged entries from
  /// the binary cache with zero JSON parsing. When `pruneMissing` is true, cache
  /// entries for roots no longer present are evicted.
  func loadAll(roots: [URL], pruneMissing: Bool = true) -> LoadBatch {
    lock.lock()
    ensureLoadedLocked()
    var snapshot = entries
    lock.unlock()

    var results: [(root: URL, result: Result<PluginManifest, Error>)] = []
    results.reserveCapacity(roots.count)
    var activeKeys = Set<String>()
    activeKeys.reserveCapacity(roots.count)
    var hits = 0
    var misses = 0
    var dirty = false

    for root in roots {
      let canonicalRoot = root.resolvingSymlinksInPath()
      let key = canonicalRoot.path
      activeKeys.insert(key)
      let manifestPath = canonicalRoot.appendingPathComponent("manifest.json").path
      guard let fingerprint = FileFingerprint.capture(atPath: manifestPath) else {
        misses += 1
        if snapshot.removeValue(forKey: key) != nil { dirty = true }
        do {
          let manifest = try PluginManifest.load(from: root)
          results.append((root, .success(manifest)))
        } catch {
          results.append((root, .failure(error)))
        }
        continue
      }

      if let cached = snapshot[key], cached.fingerprint == fingerprint {
        hits += 1
        results.append((root, .success(cached.manifest)))
        continue
      }

      misses += 1
      do {
        let manifest = try PluginManifest.load(from: root)
        snapshot[key] = CachedEntry(fingerprint: fingerprint, manifest: manifest)
        dirty = true
        results.append((root, .success(manifest)))
      } catch {
        if snapshot.removeValue(forKey: key) != nil { dirty = true }
        results.append((root, .failure(error)))
      }
    }

    if pruneMissing {
      let stale = snapshot.keys.filter { !activeKeys.contains($0) }
      if !stale.isEmpty {
        for key in stale { snapshot.removeValue(forKey: key) }
        dirty = true
      }
    }

    if dirty {
      lock.lock()
      entries = snapshot
      lock.unlock()
      persistToDisk(snapshot)
    }

    return LoadBatch(results: results, cacheHits: hits, cacheMisses: misses)
  }

  /// Load a single plugin manifest through the index cache without pruning
  /// sibling entries.
  func load(from root: URL) throws -> PluginManifest {
    let batch = loadAll(roots: [root], pruneMissing: false)
    guard let first = batch.results.first else {
      return try PluginManifest.load(from: root)
    }
    return try first.result.get()
  }

  /// Discover plugin subdirectories under `baseDirectories` and load all
  /// manifests through the cache.
  func discoverAndLoad(in baseDirectories: [URL]) -> LoadBatch {
    let roots = PluginRepository.manifestRoots(in: baseDirectories)
    return loadAll(roots: roots, pruneMissing: true)
  }

  /// Drop in-memory entries (forcing a fresh disk read on the next call).
  func clearMemory() {
    lock.lock()
    loadedFromDisk = false
    entries.removeAll()
    lock.unlock()
  }

  // MARK: - Binary PropertyList persistence (zero Unsafe*)

  private func ensureLoadedLocked() {
    guard !loadedFromDisk else { return }
    loadedFromDisk = true
    guard let data = try? Data(contentsOf: cacheURL) else { return }
    guard let decoded = Self.decodeBinary(data) else { return }
    entries = decoded.entries
  }

  private func persistToDisk(_ snapshot: [String: CachedEntry]) {
    guard let data = Self.encodeBinary(CacheEnvelope(entries: snapshot)) else { return }
    let parent = cacheURL.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    try? data.write(to: cacheURL, options: .atomic)
  }

  private static func encodeBinary(_ envelope: CacheEnvelope) -> Data? {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    guard let payload = try? encoder.encode(envelope) else { return nil }
    var data = Data(capacity: 8 + payload.count)
    data.append(contentsOf: magic)
    data.append(UInt8(truncatingIfNeeded: formatVersion >> 24))
    data.append(UInt8(truncatingIfNeeded: formatVersion >> 16))
    data.append(UInt8(truncatingIfNeeded: formatVersion >> 8))
    data.append(UInt8(truncatingIfNeeded: formatVersion))
    data.append(payload)
    return data
  }

  private static func decodeBinary(_ data: Data) -> CacheEnvelope? {
    guard data.count > 8 else { return nil }
    guard data[0] == magic[0], data[1] == magic[1], data[2] == magic[2], data[3] == magic[3]
    else { return nil }
    let version: UInt32 =
      (UInt32(data[4]) << 24) | (UInt32(data[5]) << 16) | (UInt32(data[6]) << 8) | UInt32(data[7])
    guard version == formatVersion else { return nil }
    let payload = data.subdata(in: 8..<data.count)
    return try? PropertyListDecoder().decode(CacheEnvelope.self, from: payload)
  }
}

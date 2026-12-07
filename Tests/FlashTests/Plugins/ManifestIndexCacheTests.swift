import Foundation
import XCTest

@testable import flash

final class ManifestIndexCacheTests: XCTestCase {
  private func writeSyntheticManifest(
    in pluginsDir: URL,
    index: Int,
    version: String = "1.0.0",
    description: String? = nil
  ) throws -> URL {
    let id = String(format: "plugin%03d", index)
    let dir = pluginsDir.appendingPathComponent(id)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let desc = description ?? "Synthetic plugin \(index)"
    let json = """
      {
        "id": "\(id)",
        "name": "Plugin \(index)",
        "version": "\(version)",
        "description": "\(desc)",
        "binary": "flash-plugin-\(id)",
        "status": ["state"],
        "listen": ["core:focus.changed"],
        "commands": [
          {
            "command": "\(id)",
            "subcommand": "ping",
            "description": "Ping \(id)"
          }
        ],
        "settings": {
          "interval": {
            "type": "integer",
            "description": "Poll interval seconds",
            "default": 30,
            "min": 1,
            "max": 3600
          }
        }
      }
      """
    try json.write(
      to: dir.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    return dir
  }

  func testHundredSyntheticManifestsLoadFastFromCacheAndInvalidateOnChange() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-manifest-cache-\(UUID().uuidString)")
    let pluginsDir = temp.appendingPathComponent("Plugins")
    let cacheURL = temp.appendingPathComponent("manifests.cache")
    try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }

    var roots: [URL] = []
    for i in 0..<100 {
      roots.append(try writeSyntheticManifest(in: pluginsDir, index: i))
    }

    // 1. Cold build: populates the binary index cache.
    let writer = ManifestIndexCache(cacheURL: cacheURL)
    let coldBatch = writer.loadAll(roots: roots)
    XCTAssertEqual(coldBatch.results.count, 100)
    XCTAssertEqual(coldBatch.cacheHits, 0)
    XCTAssertEqual(coldBatch.cacheMisses, 100)
    let expectedManifests = try coldBatch.results.map { try $0.result.get() }
    XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

    // 2. Fresh instance cold-reading binary cache from disk: zero JSON parsing, < 10 ms!
    let reader = ManifestIndexCache(cacheURL: cacheURL)
    let startNs = DispatchTime.now().uptimeNanoseconds
    let warmBatch = reader.loadAll(roots: roots)
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0

    XCTAssertEqual(warmBatch.results.count, 100)
    XCTAssertEqual(warmBatch.cacheHits, 100, "all 100 manifests must come from binary cache")
    XCTAssertEqual(warmBatch.cacheMisses, 0, "zero JSON re-parsing when manifests are unchanged")
    let budgetMs = ProcessInfo.processInfo.environment["CI"] != nil ? 100.0 : 10.0
    XCTAssertLessThan(
      elapsedMs, budgetMs,
      String(format: "100 cached manifests took %.2f ms (must be < %.0f ms)", elapsedMs, budgetMs))
    let cachedManifests = try warmBatch.results.map { try $0.result.get() }
    XCTAssertEqual(
      cachedManifests, expectedManifests, "binary index cache round-trip must preserve every field")

    // 3. Modify one manifest: immediate invalidation on file change!
    _ = try writeSyntheticManifest(
      in: pluginsDir, index: 42, version: "2.0.0", description: "Updated plugin 42")
    let updatedReader = ManifestIndexCache(cacheURL: cacheURL)
    let modBatch = updatedReader.loadAll(roots: roots)
    XCTAssertEqual(modBatch.cacheHits, 99)
    XCTAssertEqual(modBatch.cacheMisses, 1)
    let updated42 = try modBatch.results[42].result.get()
    XCTAssertEqual(updated42.version, "2.0.0")
    XCTAssertEqual(updated42.description, "Updated plugin 42")

    // 4. Add a 101st plugin manifest -> immediately discovered and cached.
    let addedRoot = try writeSyntheticManifest(in: pluginsDir, index: 100)
    roots.append(addedRoot)
    let addBatch = updatedReader.discoverAndLoad(in: [pluginsDir])
    XCTAssertEqual(addBatch.results.count, 101)
    XCTAssertEqual(addBatch.cacheHits, 100)
    XCTAssertEqual(addBatch.cacheMisses, 1)

    // 5. Remove a plugin directory -> pruned cleanly from cache.
    try FileManager.default.removeItem(at: addedRoot)
    let prunedBatch = updatedReader.discoverAndLoad(in: [pluginsDir])
    XCTAssertEqual(prunedBatch.results.count, 100)
    XCTAssertEqual(prunedBatch.cacheHits, 100)
    XCTAssertEqual(prunedBatch.cacheMisses, 0)

    // 6. Corrupt cache bytes recover cleanly by rebuilding from JSON.
    try Data([0x00, 0xFF, 0x12, 0x34]).write(to: cacheURL, options: .atomic)
    let recovered = ManifestIndexCache(cacheURL: cacheURL)
    let recBatch = recovered.loadAll(roots: Array(roots.prefix(5)))
    XCTAssertEqual(recBatch.cacheHits, 0)
    XCTAssertEqual(recBatch.cacheMisses, 5)
    XCTAssertEqual(try recBatch.results.map { try $0.result.get().id }.count, 5)
  }

  func testOfficialManifestsRoundTripThroughManifestIndexCacheAndDeclareStandaloneBinaries() throws
  {
    let roots = PluginRepository.officialPluginRoots()
    try XCTSkipIf(roots.isEmpty, "official plugins not discovered")

    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-official-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let cacheURL = temp.appendingPathComponent("official.cache")

    let first = ManifestIndexCache(cacheURL: cacheURL).loadAll(roots: roots)
    let second = ManifestIndexCache(cacheURL: cacheURL).loadAll(roots: roots)
    XCTAssertEqual(first.cacheMisses, roots.count)
    XCTAssertEqual(second.cacheHits, roots.count)
    XCTAssertEqual(second.cacheMisses, 0)

    let firstManifests = try first.results.map { try $0.result.get() }
    let secondManifests = try second.results.map { try $0.result.get() }
    XCTAssertEqual(secondManifests, firstManifests)

    let runtimeIDs = Set(secondManifests.filter { $0.binary != nil }.map(\.id))
    let unsandboxedIDs = Set(
      secondManifests.filter { $0.binary != nil && $0.sandboxSpec == nil }.map(\.id))
    XCTAssertEqual(
      runtimeIDs,
      [
        "answers", "antigravity", "caffeinate", "calendar", "chromium", "claude", "clipboard",
        "codex", "contacts", "feed", "firefox", "grok", "kitty", "marks", "media", "menus",
        "monitors", "notes", "ollama", "polisher", "processes", "reminders", "safari",
        "scratchpad", "screenshot", "searchproviders", "shortcuts", "snippets", "startup",
        "sysinfo", "system", "telemetry", "tiling", "tmux", "webai", "wezterm",
      ])
    XCTAssertEqual(
      unsandboxedIDs,
      [
        "antigravity", "claude", "codex", "grok", "kitty", "monitors", "screenshot", "startup",
        "tmux", "wezterm",
      ])
  }
}

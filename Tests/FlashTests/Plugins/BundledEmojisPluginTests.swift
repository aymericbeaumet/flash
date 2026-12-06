import FlashCore
import Foundation
import XCTest

@testable import flash

/// The built `emojis` plugin, spawned under its sandbox profile by a real
/// `PluginManager`: verifies that its published catalog crosses the wire,
/// passes command-bar rendering checks, and surfaces expected emojis cleanly
/// across semantic emotions, synonyms, multi-word concepts, emoticons, typos,
/// and frecency.
final class BundledEmojisPluginTests: XCTestCase {
  private var manager: PluginManager!
  private var dataDir: URL!
  private var pool: [Candidate] = []
  private var queryAliases = QueryAliasTable([:])

  private static func config() throws -> (Config, QueryAliasTable) {
    var config = Config()
    config.plugins.enabled = ["emojis"]
    config.plugins.watchingEnabled = false
    let manifest = try PluginManifest.load(
      from: PluginRepository.officialPluginRoots().first { $0.lastPathComponent == "emojis" }!)
    return (config, manifest.queryAliases)
  }

  override func setUpWithError() throws {
    let (config, aliases) = try Self.config()
    queryAliases = aliases
    dataDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-emojis-plugin-\(UUID().uuidString)")
    manager = PluginManager(baseDataDir: dataDir)
    manager.start(config: config)
    waitUntilTrue("emojis published") {
      !self.manager.catalogStore.rows(for: "emojis").isEmpty
    }
    let raw = manager.catalogStore.rows(for: "emojis")
    let renderable = raw.filter { AppDelegate.candidateCanRenderInCommandBar($0) }
    pool = CandidateFinder.prepare(renderable)
  }

  override func tearDown() {
    manager?.stop()
    manager = nil
    if let dataDir { try? FileManager.default.removeItem(at: dataDir) }
    dataDir = nil
  }

  private func glyph(of candidate: Candidate) -> String {
    if case .insertText(let text) = candidate.effect { return text }
    return ""
  }

  private func topGlyphs(
    for query: String, limit: Int = 10, boosts: [String: Int] = [:]
  ) -> [String] {
    let expanded = queryAliases.expand(query)
    let normalized = NormalModeDispatcher.normalizedSearchText(expanded)
    let fuzzy = NormalModeDispatcher.fuzzyScorer(normalizedQuery: normalized)
    var scored = CandidateFinder.scoreMatches(
      pool: pool, normalizedQuery: normalized, fuzzyScore: fuzzy, allowParallel: true)
    if !boosts.isEmpty {
      for index in scored.indices {
        let key = scored[index].candidate.frecencyKey
        if !key.isEmpty, let boost = boosts[key] {
          scored[index].score += boost
        }
      }
    }
    return CandidateFinder.sortedMatches(scored, limit: limit).map { glyph(of: $0.candidate) }
  }

  func testSemanticQueriesSurfaceExpectedEmojis() {
    // Heart and love: ❤️ is unambiguously #1, never buried under compound hearts.
    XCTAssertEqual(topGlyphs(for: "heart").first, "❤️")
    XCTAssertEqual(topGlyphs(for: "<3").first, "❤️")
    XCTAssertEqual(topGlyphs(for: "red heart").first, "❤️")
    XCTAssertEqual(topGlyphs(for: "broken heart").first, "💔")
    XCTAssertEqual(topGlyphs(for: "heart on fire").first, "❤️‍🔥")
    XCTAssertEqual(topGlyphs(for: "love").first, "❤️")
    let loveTop = Set(topGlyphs(for: "love"))
    XCTAssertTrue(loveTop.contains("😍"))
    XCTAssertTrue(loveTop.contains("🥰"))
    XCTAssertTrue(loveTop.contains("🫶"))

    // Emotions and synonyms surface rich, relevant sets without noise.
    let happyTop = topGlyphs(for: "happy")
    XCTAssertTrue(happyTop.prefix(3).contains("😄"))
    XCTAssertTrue(happyTop.prefix(3).contains("😀"))
    XCTAssertFalse(happyTop.contains("😠"), "`unhappy` must never pollute `happy`")
    XCTAssertFalse(happyTop.contains("😢"), "`unhappy` must never pollute `happy`")

    let sadTop = Set(topGlyphs(for: "sad"))
    XCTAssertTrue(sadTop.isSuperset(of: ["😢", "😭", "😔", "😞", "💔"]))

    let angryTop = Set(topGlyphs(for: "angry"))
    XCTAssertTrue(angryTop.isSuperset(of: ["😠", "😡", "🤬"]))

    XCTAssertEqual(topGlyphs(for: "good").first, "👍")
    XCTAssertFalse(topGlyphs(for: "good").prefix(5).contains("🙅"))
    XCTAssertTrue(Set(topGlyphs(for: "fast").prefix(3)).isSuperset(of: ["⚡", "💨"]))
    XCTAssertFalse(topGlyphs(for: "fast").prefix(5).contains("🥓"))
    XCTAssertTrue(Set(topGlyphs(for: "yes").prefix(2)) == ["✅", "👍"])

    // Everyday concepts, multi-word expressions, slang, and work terms.
    XCTAssertEqual(topGlyphs(for: "thank you").first, "🙏")
    XCTAssertEqual(topGlyphs(for: "dead").first, "💀")
    XCTAssertEqual(topGlyphs(for: "mind blown").first, "🤯")
    XCTAssertEqual(topGlyphs(for: "red flag").first, "🚩")
    XCTAssertEqual(topGlyphs(for: "green flag").first, "🟢")
    XCTAssertEqual(topGlyphs(for: "awkward").first, "😬")
    XCTAssertEqual(topGlyphs(for: "embarrassed").first, "😳")
    XCTAssertEqual(topGlyphs(for: "star").first, "⭐")
    XCTAssertEqual(topGlyphs(for: "france").first, "🇫🇷")
    XCTAssertEqual(topGlyphs(for: "sad cat").first, "😿")
    XCTAssertTrue(Set(topGlyphs(for: "happy cry")).isSuperset(of: ["😂", "🥹"]))
    XCTAssertTrue(Set(topGlyphs(for: "lgtm")).isSuperset(of: ["✅", "👍"]))
    XCTAssertTrue(Set(topGlyphs(for: "grateful")).isSuperset(of: ["🙏", "🥹", "🫶"]))
    XCTAssertTrue(Set(topGlyphs(for: "burnout")).isSuperset(of: ["🪫", "😮‍💨", "🫠"]))
    XCTAssertTrue(Set(topGlyphs(for: "wtf")).isSuperset(of: ["⁉️", "🤯", "🤬"]))
    XCTAssertTrue(Set(topGlyphs(for: "chef kiss")).isSuperset(of: ["🤌", "👌"]))
    XCTAssertTrue(Set(topGlyphs(for: "time").prefix(6)).isSuperset(of: ["⏰", "⏳", "⌛"]))
    XCTAssertFalse(topGlyphs(for: "time").prefix(6).contains("🕗"))
    XCTAssertTrue(Set(topGlyphs(for: "party").prefix(2)) == ["🎉", "🥳"])
    XCTAssertTrue(topGlyphs(for: "party", limit: 30).contains("🍹"))

    // In a mixed bare-flashlight pool, semantic keywords on emojis never
    // outrank an app or tab matching the query as a title word (`code` → VS Code).
    let vsCode = CandidateFinder.prepare(
      Candidate(
        kind: .app, sourceID: "core.apps", source: "core.apps",
        title: "Visual Studio Code", subtitle: "app",
        bundleIdentifier: "com.microsoft.VSCode", isLocation: true))
    let normalizedCode = NormalModeDispatcher.normalizedSearchText("code")
    let mixed = CandidateFinder.scoreMatches(
      pool: pool + [vsCode], normalizedQuery: normalizedCode,
      fuzzyScore: NormalModeDispatcher.fuzzyScorer(normalizedQuery: normalizedCode),
      allowParallel: true)
    XCTAssertEqual(
      CandidateFinder.sortedMatches(mixed, limit: 10).first?.candidate.title,
      "Visual Studio Code")

    // Typo tolerance recovers misspelled semantic keywords.
    XCTAssertTrue(topGlyphs(for: "embarased").contains("😳"))
  }

  func testEmojiFrecencyPromotesChosenEmojiWithinItsMatchTier() {
    // Boosting 💜 raises it above other colored hearts without outranking ❤️'s `.exact` hit.
    let boosted = topGlyphs(for: "heart", limit: 20, boosts: [FrecencyKey.emoji("💜"): 500])
    XCTAssertEqual(boosted.first, "❤️")
    let purpleIndex = boosted.firstIndex(of: "💜")
    let blueIndex = boosted.firstIndex(of: "💙")
    XCTAssertNotNil(purpleIndex)
    XCTAssertNotNil(blueIndex)
    if let purpleIndex, let blueIndex {
      XCTAssertLessThan(purpleIndex, blueIndex)
    }
  }

  func testScoringFullEmojiCatalogStaysWithinInteractiveBudget() {
    let queries = ["h", "he", "hea", "hear", "heart", "happy", "sad", "embarrassed", "sad cat"]
    let started = CFAbsoluteTimeGetCurrent()
    for query in queries {
      XCTAssertFalse(topGlyphs(for: query, limit: 30).isEmpty, query)
    }
    let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
    let avgMs = elapsedMs / Double(queries.count)
    print(
      String(
        format: "emojis catalog (%d rows): %d queries in %.1f ms (avg %.2f ms/keystroke)",
        pool.count, queries.count, elapsedMs, avgMs))
    // Generous CI ceiling while catching any accidental O(N*M) blowup.
    XCTAssertLessThan(avgMs, 40.0)
  }

  private func waitUntilTrue(
    _ label: String, timeout: TimeInterval = 5, _ predicate: () -> Bool
  ) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if predicate() { return }
      RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    XCTFail("timed out waiting for: \(label)")
  }
}

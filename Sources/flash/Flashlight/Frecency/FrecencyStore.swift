import Foundation

/// Flat-file frecency: one row per stable item key (`app.bundle:…`,
/// `url:…`, `command:…`). Persisted as JSON at
/// `~/Library/Application Support/Flash/frecency.json` so the boost
/// survives restarts. Reads are O(1) (in-memory dict, refreshed
/// async); writes coalesce on a background queue. Decay is
/// exponential with a configurable half-life; the integer boost the
/// ranker adds caps at `maxBoost` so a heavily-used item can't
/// out-rank a stronger match-quality tier in `CandidateFinder`.
final class FrecencyStore {
  struct Entry: Codable {
    var score: Double
    var lastAt: TimeInterval
    var openCount: Int
  }

  struct Configuration {
    /// Half-life of the decayed score in days. Recency dominates
    /// frequency; older opens fade out without the user having to
    /// curate the list. 14d matches the prior GRDB store.
    var halfLifeDays: Double = 14.0
    /// Cap on the integer boost added to the live ranker's score.
    /// The per-field tiers in `CandidateFinder.fieldScoreNormalized` are
    /// equal (+5000), string-prefix (+2500…3000), word-prefix (+1200…1500),
    /// substring (+380…800), and fuzzy (+1…500). At 600 the boost stays below
    /// the equal→prefix (2000) and prefix→word-prefix (1000) gaps, so a
    /// frecent item never jumps into a higher exact/prefix tier. It *can*
    /// reorder across the lower word-prefix / substring / fuzzy tiers — those
    /// gaps are ≤400 and substring/fuzzy already overlap — which is intended:
    /// a heavily-used substring/fuzzy hit may outrank a fresh weaker match in
    /// the same field.
    var maxBoost: Int = 600
    /// Multiplier on `log(1 + decayedScore)` before the cap. Tuned
    /// so ~6 opens within the half-life saturates the boost.
    var coefficient: Double = 220.0
    /// Boost-snapshot cap. Once the persisted dict grows past this
    /// we trim the cheapest entries on load — frecency only matters
    /// for the user's hot set; the long tail rounds to zero.
    var maxEntries: Int = 4096

    /// Per-second decay rate derived from `halfLifeDays`.
    var lambda: Double {
      let seconds = halfLifeDays * 86_400.0
      return seconds > 0 ? log(2.0) / seconds : 0
    }
  }

  private let configuration: Configuration
  private let fileURL: URL
  private let queue = DispatchQueue(label: "flash.frecency.io", qos: .utility)
  private let lock = NSLock()
  private var entries: [String: Entry]
  /// Decayed integer-boost snapshot consumed by the live ranker.
  /// Re-derived after every write so each `recordOpen` immediately
  /// reflects in subsequent `boost(forKey:)` reads, without paying
  /// the `exp()` cost per keystroke.
  private var boostSnapshot: [String: Int]
  /// Pending in-memory deltas that the next flush will commit.
  /// `recordOpen` updates `entries` and the single touched key in
  /// `boostSnapshot` in O(1) inside the lock, then schedules one coalesced
  /// async flush on `queue`.
  private var dirty = false
  private var flushScheduled = false
  private var mutationVersion: UInt64 = 0
  private var lastFullDeriveAt: TimeInterval
  /// How often a background flush refreshes the whole `boostSnapshot` to let
  /// untouched entries decay over long-running sessions.
  private static let fullDeriveIntervalSeconds: TimeInterval = 300

  init?(configuration: Configuration = Configuration(), fileURL: URL? = nil) {
    self.configuration = configuration
    if let fileURL {
      self.fileURL = fileURL
    } else {
      let appSupport =
        FileManager.default.urls(
          for: .applicationSupportDirectory, in: .userDomainMask
        ).first
        ?? URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support")
      self.fileURL =
        appSupport
        .appendingPathComponent("Flash")
        .appendingPathComponent("frecency.json")
    }
    do {
      try FileManager.default.createDirectory(
        at: self.fileURL.deletingLastPathComponent(),
        withIntermediateDirectories: true)
    } catch {
      FlashLog.warn(
        "[frecency] cannot create directory: \(error)",
        fields: ["path": self.fileURL.deletingLastPathComponent().path])
      return nil
    }
    let now = Date().timeIntervalSince1970
    self.entries = FrecencyStore.loadEntries(from: self.fileURL)
    self.boostSnapshot = FrecencyStore.deriveBoosts(
      entries: self.entries, configuration: configuration, now: now)
    self.lastFullDeriveAt = now
    FlashLog.debug(
      "[frecency] loaded",
      fields: ["path": self.fileURL.path, "rows": "\(self.entries.count)"])
  }

  /// Record one open of `itemKey`. Updates the in-memory entry + that key's
  /// boost in O(1) inside the lock so subsequent reads see it immediately;
  /// trimming, periodic full decay refreshes, and disk writes run off-lock on
  /// the background queue.
  func recordOpen(itemKey: String) {
    guard !itemKey.isEmpty else { return }
    let now = Date().timeIntervalSince1970
    let lambda = configuration.lambda
    var shouldSchedule = false
    lock.lock()
    let updatedScore: Double
    if var existing = entries[itemKey] {
      let dt = max(0, now - existing.lastAt)
      let decayed = dt > 0 && lambda > 0 ? existing.score * exp(-lambda * dt) : existing.score
      existing.score = decayed + 1.0
      existing.lastAt = now
      existing.openCount += 1
      entries[itemKey] = existing
      updatedScore = existing.score
    } else {
      entries[itemKey] = Entry(score: 1.0, lastAt: now, openCount: 1)
      updatedScore = 1.0
    }
    let boost = Self.boost(forDecayedScore: updatedScore, configuration: configuration)
    if boost > 0 {
      boostSnapshot[itemKey] = boost
    } else {
      boostSnapshot.removeValue(forKey: itemKey)
    }
    mutationVersion &+= 1
    dirty = true
    if !flushScheduled {
      flushScheduled = true
      shouldSchedule = true
    }
    lock.unlock()
    if shouldSchedule {
      scheduleFlush()
    }
  }

  /// The whole boost table, copied under the lock once: the live ranker
  /// reads it for every scored row of a keystroke.
  func boosts() -> [String: Int] {
    lock.lock()
    defer { lock.unlock() }
    return boostSnapshot
  }

  /// O(1) lookup. Returns 0 when the key isn't tracked. Called from
  /// the live ranker — never blocks on the queue.
  func boost(forKey key: String) -> Int {
    lock.lock()
    defer { lock.unlock() }
    return boostSnapshot[key] ?? 0
  }

  /// `true` when the boost snapshot has no entries — every `boost(forKey:)`
  /// would return 0. The live ranker checks this once per keystroke to
  /// skip the per-candidate `FrecencyMapper.itemKey` allocation that
  /// would otherwise run on the full scored set for no effect.
  var isEmpty: Bool {
    lock.lock()
    defer { lock.unlock() }
    return boostSnapshot.isEmpty
  }

  /// Block until any pending write has hit disk. Tests + shutdown.
  func drain() {
    let group = DispatchGroup()
    group.enter()
    queue.async { group.leave() }
    group.wait()
  }

  // MARK: - Private

  private func scheduleFlush() {
    queue.async { [weak self] in
      self?.flushIfNeeded()
    }
  }

  private func flushIfNeeded() {
    let now = Date().timeIntervalSince1970
    lock.lock()
    flushScheduled = false
    guard dirty else {
      lock.unlock()
      return
    }
    let snapshot = entries
    let snapshotVersion = mutationVersion
    let needsTrim = snapshot.count > configuration.maxEntries
    let needsRefresh = !needsTrim && (now - lastFullDeriveAt) >= Self.fullDeriveIntervalSeconds
    dirty = false
    lock.unlock()

    // Heavy trimming, boost recomputation, and disk I/O all run outside `lock`
    // so main-thread `boosts()` / `recordOpen()` reads never stall.
    var toPersist = snapshot
    if needsTrim {
      let lambda = configuration.lambda
      let scored = snapshot.map { (key, entry) -> (String, Entry, Double) in
        let dt = max(0, now - entry.lastAt)
        let decayed = dt > 0 && lambda > 0 ? entry.score * exp(-lambda * dt) : entry.score
        return (key, entry, decayed)
      }
      let trimmed =
        scored
        .sorted { $0.2 > $1.2 }
        .prefix(configuration.maxEntries)
      var nextEntries: [String: Entry] = [:]
      nextEntries.reserveCapacity(trimmed.count)
      var nextBoosts: [String: Int] = [:]
      nextBoosts.reserveCapacity(trimmed.count)
      for (key, entry, decayed) in trimmed {
        nextEntries[key] = entry
        let boost = Self.boost(forDecayedScore: decayed, configuration: configuration)
        if boost > 0 { nextBoosts[key] = boost }
      }
      lock.lock()
      if mutationVersion == snapshotVersion {
        entries = nextEntries
        boostSnapshot = nextBoosts
        lastFullDeriveAt = now
        toPersist = nextEntries
      } else {
        // Keep any keys recorded while trimming ran outside the lock.
        for (key, entry) in entries where snapshot[key]?.lastAt != entry.lastAt {
          nextEntries[key] = entry
          if let currentBoost = boostSnapshot[key] {
            nextBoosts[key] = currentBoost
          }
        }
        entries = nextEntries
        boostSnapshot = nextBoosts
        lastFullDeriveAt = now
        toPersist = nextEntries
      }
      lock.unlock()
    } else if needsRefresh {
      let nextBoosts = Self.deriveBoosts(
        entries: snapshot, configuration: configuration, now: now)
      lock.lock()
      if mutationVersion == snapshotVersion {
        boostSnapshot = nextBoosts
        lastFullDeriveAt = now
      }
      lock.unlock()
    }
    persist(toPersist)
  }

  private func persist(_ snapshot: [String: Entry]) {
    do {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let data = try encoder.encode(snapshot)
      // Readers see the prior state or the new one, never half of it.
      try PrivateFile.write(data, to: fileURL)
    } catch {
      FlashLog.error(
        "[frecency] persist failed: \(error)",
        fields: ["path": fileURL.path])
    }
  }

  private static func loadEntries(from url: URL) -> [String: Entry] {
    do {
      let data = try Data(contentsOf: url)
      return try JSONDecoder().decode([String: Entry].self, from: data)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return [:]
    } catch {
      FlashLog.warn(
        "[frecency] load failed: \(error)",
        fields: ["path": url.path])
      return [:]
    }
  }

  @inline(__always)
  private static func boost(forDecayedScore decayed: Double, configuration: Configuration) -> Int {
    guard decayed > 0 else { return 0 }
    let raw = configuration.coefficient * log(1.0 + decayed)
    if raw >= Double(configuration.maxBoost) { return configuration.maxBoost }
    return max(0, Int(raw))
  }

  private static func deriveBoosts(
    entries: [String: Entry],
    configuration: Configuration,
    now: TimeInterval
  ) -> [String: Int] {
    guard !entries.isEmpty else { return [:] }
    let lambda = configuration.lambda
    let coefficient = configuration.coefficient
    let maxBoost = configuration.maxBoost
    let maxBoostDouble = Double(maxBoost)
    var out: [String: Int] = [:]
    out.reserveCapacity(entries.count)
    for (key, entry) in entries {
      let dt = max(0, now - entry.lastAt)
      let decayed = dt > 0 && lambda > 0 ? entry.score * exp(-lambda * dt) : entry.score
      if decayed <= 0 { continue }
      let raw = coefficient * log(1.0 + decayed)
      let boost = raw >= maxBoostDouble ? maxBoost : Int(raw)
      if boost > 0 { out[key] = boost }
    }
    return out
  }
}

/// Stable item-key derivation. Mirrors the prior GRDB store's
/// `FrecencyKey` so persisted entries from past sessions decode under
/// the same identifiers.
enum FrecencyKey {
  static func app(bundleID: String) -> String { "app.bundle:\(bundleID)" }
  static func appPath(_ path: String) -> String { "app.path:\(path)" }
  static func url(_ canonical: String) -> String { "url:\(canonical)" }
  /// Command-line completion entries (`:flashlight`, `:help`, …) so
  /// the empty `:` prompt surfaces frequently-typed commands.
  static func command(label: String) -> String {
    "command:\(label.lowercased())"
  }
  /// Emoji picks (`emoji:❤️`) so frequently inserted emojis rise within
  /// their match tier.
  static func emoji(_ glyph: String) -> String {
    "emoji:\(glyph)"
  }
}

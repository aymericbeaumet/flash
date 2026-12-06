import FlashCore
import Foundation

/// The `!` completion list's prepared rows with their trigger words packed into
/// one contiguous UTF-8 byte slab and sorted once per bang catalog.
///
/// Keystrokes binary-search the contiguous byte slab (zero per-key heap arrays)
/// to gather the exact and prefix tiers, which `CandidateFinder.sortedMatches`
/// ranks above every other bang. When the prefix tier fills the display window,
/// it is already final; otherwise the caller completes the list off the main
/// thread (reusing incremental narrowing across consecutive bang keystrokes).
struct BangCompletionIndex: @unchecked Sendable {
  /// Prepared rows, in catalog order.
  let rows: [Candidate]
  /// Contiguous UTF-8 bytes of every normalized trigger and alias token,
  /// avoiding ~15k separate `[UInt8]` heap allocations per catalog build.
  private let keyBytes: ContiguousArray<UInt8>
  private let keyOffsets: ContiguousArray<Int32>
  private let keyLengths: ContiguousArray<Int32>
  private let keyRows: ContiguousArray<Int32>
  /// Lowercased tokens a confirmed `!token` can name: what the bang list
  /// would dispatch.
  let tokens: Set<String>
  /// The list a bare `!` shows: every row unscored, in display order.
  let unscored: [CandidateMatch]

  init(candidates: [Candidate], precedence: CandidateFinder.PrecedenceTable, limit: Int) {
    let rows = CandidateFinder.prepare(candidates)
    var entries: [(key: String, row: Int)] = []
    entries.reserveCapacity(rows.count)
    var tokens = Set<String>()
    tokens.reserveCapacity(rows.count)
    var totalBytes = 0
    for (index, row) in rows.enumerated() {
      let fields = row.normalizedScoringFields
      if !fields.title.isEmpty {
        entries.append((fields.title, index))
        totalBytes += fields.title.utf8.count
      }
      for alias in fields.aliases where !alias.isEmpty {
        entries.append((alias, index))
        totalBytes += alias.utf8.count
      }
      if let payload = row.sourcePayload, !payload.isEmpty {
        tokens.insert(payload.lowercased())
      }
    }
    entries.sort { lhs, rhs in
      let cmp = lhs.key.utf8.lexicographicallyPrecedes(rhs.key.utf8)
      if cmp { return true }
      if rhs.key.utf8.lexicographicallyPrecedes(lhs.key.utf8) { return false }
      return lhs.row < rhs.row
    }
    var keyBytes = ContiguousArray<UInt8>()
    keyBytes.reserveCapacity(totalBytes)
    var keyOffsets = ContiguousArray<Int32>()
    keyOffsets.reserveCapacity(entries.count)
    var keyLengths = ContiguousArray<Int32>()
    keyLengths.reserveCapacity(entries.count)
    var keyRows = ContiguousArray<Int32>()
    keyRows.reserveCapacity(entries.count)
    for entry in entries {
      let offset = Int32(keyBytes.count)
      let utf8 = entry.key.utf8
      keyBytes.append(contentsOf: utf8)
      keyOffsets.append(offset)
      keyLengths.append(Int32(utf8.count))
      keyRows.append(Int32(entry.row))
    }
    self.rows = rows
    self.keyBytes = keyBytes
    self.keyOffsets = keyOffsets
    self.keyLengths = keyLengths
    self.keyRows = keyRows
    self.tokens = tokens
    self.unscored = CandidateFinder.sortedEmptyMatches(
      pool: rows, precedence: precedence, limit: limit)
  }

  /// Compare slab entry `index` lexicographically against `prefix`.
  /// Returns true iff `entry < prefix`.
  private func keyPrecedesPrefix(entryIndex: Int, prefix: UnsafeBufferPointer<UInt8>) -> Bool {
    let start = Int(keyOffsets[entryIndex])
    let len = Int(keyLengths[entryIndex])
    let minLen = min(len, prefix.count)
    return keyBytes.withUnsafeBufferPointer { slab in
      for i in 0..<minLen {
        let a = slab[start + i]
        let b = prefix[i]
        if a != b { return a < b }
      }
      return len < prefix.count
    }
  }

  /// True iff slab entry `index` begins with `prefix`.
  private func keyStartsWithPrefix(entryIndex: Int, prefix: UnsafeBufferPointer<UInt8>) -> Bool {
    let len = Int(keyLengths[entryIndex])
    guard len >= prefix.count else { return false }
    let start = Int(keyOffsets[entryIndex])
    return keyBytes.withUnsafeBufferPointer { slab in
      for i in 0..<prefix.count {
        if slab[start + i] != prefix[i] { return false }
      }
      return true
    }
  }

  /// The rows whose trigger or alias starts with `normalizedToken`, each once,
  /// in catalog order.
  func prefixRows(_ normalizedToken: String) -> [Int] {
    let prefixBytes = Array(normalizedToken.utf8)
    guard !prefixBytes.isEmpty else { return [] }
    let count = keyOffsets.count
    guard count > 0 else { return [] }
    let range: Range<Int> = prefixBytes.withUnsafeBufferPointer { prefix in
      var low = 0
      var high = count
      while low < high {
        let middle = (low + high) >> 1
        if keyPrecedesPrefix(entryIndex: middle, prefix: prefix) {
          low = middle + 1
        } else {
          high = middle
        }
      }
      var end = low
      while end < count, keyStartsWithPrefix(entryIndex: end, prefix: prefix) {
        end += 1
      }
      return low..<end
    }
    guard !range.isEmpty else { return [] }
    var seen = Set<Int>()
    seen.reserveCapacity(range.count)
    var found: [Int] = []
    found.reserveCapacity(range.count)
    for index in range {
      let row = Int(keyRows[index])
      if seen.insert(row).inserted {
        found.append(row)
      }
    }
    return found.sorted()
  }

  /// What a typed token lists without scoring every bang: the prefix-tier
  /// rows, ranked, and whether they are the whole displayed list (`final`).
  /// When they are not, a lower-tier row could still reach the list, so the
  /// caller scores the full `rows` to complete it.
  func matches(
    normalizedToken: String, precedence: CandidateFinder.PrecedenceTable, limit: Int
  ) -> (matches: [CandidateMatch], final: Bool) {
    guard !normalizedToken.isEmpty else { return (unscored, true) }
    let prefixBytes = Array(normalizedToken.utf8)
    let count = keyOffsets.count
    guard !prefixBytes.isEmpty, count > 0 else { return ([], false) }
    let range: Range<Int> = prefixBytes.withUnsafeBufferPointer { prefix in
      var low = 0
      var high = count
      while low < high {
        let middle = (low + high) >> 1
        if keyPrecedesPrefix(entryIndex: middle, prefix: prefix) {
          low = middle + 1
        } else {
          high = middle
        }
      }
      var end = low
      while end < count, keyStartsWithPrefix(entryIndex: end, prefix: prefix) {
        end += 1
      }
      return low..<end
    }
    guard !range.isEmpty else { return ([], false) }
    var seen = Set<Int>()
    seen.reserveCapacity(min(range.count, 128))
    var scored: [CandidateMatch] = []
    scored.reserveCapacity(min(range.count, 128))
    for i in range {
      let rowIndex = Int(keyRows[i])
      guard seen.insert(rowIndex).inserted else { continue }
      let row = rows[rowIndex]
      guard let match = Self.prefixScore(normalizedToken, row.normalizedScoringFields) else {
        continue
      }
      scored.append(CandidateMatch(candidate: row, score: match.score, tier: match.tier))
    }
    return (
      CandidateFinder.sortedMatches(scored, precedence: precedence, limit: limit),
      scored.count >= limit
    )
  }

  /// A prefix row's score as `CandidateFinder.evaluate` computes it: the best
  /// of its trigger's and aliases' exact or prefix hits. A bang scores no
  /// source or display text, its secondary fields top out at 9,000 and the
  /// fuzzy ladder at a few hundred, so neither reaches a prefix hit (12,500
  /// and up) for any token a bang list is typed with.
  static func prefixScore(_ token: String, _ fields: NormalizedScoringFields)
    -> (score: Int, tier: CandidateFinder.MatchTier)?
  {
    var best: (score: Int, tier: CandidateFinder.MatchTier)?
    func consider(_ name: String, base: Int) {
      let hit: (score: Int, tier: CandidateFinder.MatchTier)
      if name == token {
        hit = (base + 5_000, .exact)
      } else if name.hasPrefix(token) {
        hit = (base + 3_000 - min(500, name.count - token.count), .prefix)
      } else {
        return
      }
      if let current = best {
        best = (max(current.score, hit.score), max(current.tier, hit.tier))
      } else {
        best = hit
      }
    }
    consider(fields.title, base: 10_000)
    for alias in fields.aliases { consider(alias, base: 11_000) }
    return best
  }
}

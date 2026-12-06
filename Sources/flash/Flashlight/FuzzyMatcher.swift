import Foundation

/// Fuzzy match scoring + highlight extraction for the `:flashlight` candidate
/// finder. The interpreter normalises strings once before
/// the scoring pass so per-candidate work is just the score+LCS math.
///
/// Split out of NormalMode.swift; same public surface, no behaviour
/// change.
extension NormalModeDispatcher {
  static func fuzzyScore(query rawQuery: String, candidate rawCandidate: String) -> Int? {
    let query = normalizedSearchText(rawQuery)
    let candidate = normalizedSearchText(rawCandidate)
    return fuzzyScore(normalizedQuery: query, normalizedCandidate: candidate)
  }

  static func fuzzyScore(normalizedQuery query: String, normalizedCandidate candidate: String)
    -> Int?
  {
    fuzzyScore(prepared: PreparedFuzzyQuery(normalized: query), normalizedCandidate: candidate)
  }

  /// One normalized query's derived forms, built once per keystroke: the
  /// scorer runs up to eight times per candidate over thousands of rows.
  struct PreparedFuzzyQuery: Sendable {
    let normalized: String
    /// Whitespace removed, as characters: the typo ladder's left side.
    let compact: [Character]
    let compactCount: Int
    let maxEdits: Int
    /// True when every UTF-8 byte is ASCII without CR (`\r` can pair with `\n`
    /// into a single `Character`), so byte offsets and counts match `Character`
    /// 1:1 and the scorer can stay on contiguous UTF-8 bytes without allocating.
    let isASCII: Bool
    let normalizedUTF8: [UInt8]
    let compactUTF8: [UInt8]
    /// a–z0–9 presence bitmask of `compactUTF8` for sound per-field typo pruning.
    let mask: UInt64

    init(normalized: String) {
      self.normalized = normalized
      let isASCII = normalized.utf8.allSatisfy { $0 < 128 && $0 != 13 }
      self.isASCII = isASCII
      if isASCII {
        let bytes = Array(normalized.utf8)
        var compactBytes: [UInt8] = []
        compactBytes.reserveCapacity(bytes.count)
        var compactChars: [Character] = []
        compactChars.reserveCapacity(bytes.count)
        var mask: UInt64 = 0
        for byte in bytes {
          if byte == 32 || byte == 9 || byte == 10 || byte == 11 || byte == 12 {
            continue
          }
          compactBytes.append(byte)
          compactChars.append(Character(UnicodeScalar(byte)))
          if byte >= 97, byte <= 122 {
            mask |= 1 << UInt64(byte - 97)
          } else if byte >= 48, byte <= 57 {
            mask |= 1 << UInt64(byte - 48 + 26)
          }
        }
        self.normalizedUTF8 = bytes
        self.compactUTF8 = compactBytes
        self.compact = compactChars
        self.compactCount = compactBytes.count
        self.maxEdits = NormalModeDispatcher.allowedTypoCount(compactBytes.count)
        self.mask = mask
      } else {
        let compact = Array(normalized.filter { !$0.isWhitespace })
        self.normalizedUTF8 = []
        self.compactUTF8 = []
        self.compact = compact
        self.compactCount = compact.count
        self.maxEdits = NormalModeDispatcher.allowedTypoCount(compact.count)
        self.mask = 0
      }
    }
  }

  /// A scorer closure over one prepared query, for `scoreMatches`. The query
  /// argument every call passes is the prepared one; any other falls back to
  /// a fresh preparation so the contract holds for every caller.
  static func fuzzyScorer(normalizedQuery: String) -> (String, String) -> Int? {
    let prepared = PreparedFuzzyQuery(normalized: normalizedQuery)
    return { query, candidate in
      if query == prepared.normalized {
        return fuzzyScore(prepared: prepared, normalizedCandidate: candidate)
      }
      return fuzzyScore(
        prepared: PreparedFuzzyQuery(normalized: query), normalizedCandidate: candidate)
    }
  }

  static func fuzzyScore(prepared: PreparedFuzzyQuery, normalizedCandidate candidate: String)
    -> Int?
  {
    let query = prepared.normalized
    if query.isEmpty { return 0 }
    guard !candidate.isEmpty else { return nil }

    if prepared.isASCII,
      let fastResult = candidate.utf8.withContiguousStorageIfAvailable({ bytes -> Int?? in
        guard bytes.allSatisfy({ $0 < 128 && $0 != 13 }) else { return nil }
        return fuzzyScoreASCII(prepared: prepared, candidate: bytes)
      }),
      let resolved = fastResult
    {
      return resolved
    }

    var best: Int?
    if let exact = exactContainmentScore(query: query, candidate: candidate) {
      best = max(best ?? exact, exact)
    }
    if let ordered = orderedMatchScore(query: prepared.compact, candidate: candidate) {
      best = max(best ?? ordered, ordered)
    }
    // `typoScore` is bounded above by 105; once an exact or ordered hit meets
    // or exceeds that ceiling, edit distance cannot improve `best`.
    if let current = best, current >= 105 { return current }

    let segments = searchSegments(candidate: candidate)
    for segment in segments {
      guard let score = typoScore(query: prepared, segment: Array(segment)) else { continue }
      best = max(best ?? score, score)
    }
    if segments.count > 1 || (segments.count == 1 && segments[0].count != candidate.count) {
      let compactCandidate = Array(candidate.filter { !$0.isWhitespace })
      if let score = typoScore(query: prepared, segment: compactCandidate) {
        best = max(best ?? score, score)
      }
    }
    return best
  }

  /// Pre-normalize a highlight query once per frame so highlighting `K` visible
  /// rows avoids repeating query normalization `K` times.
  static func preparedHighlightQuery(_ rawQuery: String) -> [UnicodeScalar] {
    var scalars: [UnicodeScalar] = []
    scalars.reserveCapacity(rawQuery.utf8.count)
    for scalar in rawQuery.unicodeScalars {
      let lower = Self.lowercasedScalar(scalar)
      if isSearchableScalar(lower) {
        scalars.append(lower)
      }
    }
    return scalars
  }

  @inline(__always)
  private static func lowercasedScalar(_ scalar: UnicodeScalar) -> UnicodeScalar {
    let v = scalar.value
    if v >= 65 && v <= 90 {
      return UnicodeScalar(v + 32)!
    }
    if v < 128 {
      return scalar
    }
    return String(scalar).lowercased().unicodeScalars.first ?? scalar
  }

  static func fuzzyHighlightRanges(query rawQuery: String, candidate rawCandidate: String)
    -> [Range<Int>]
  {
    fuzzyHighlightRanges(
      preparedQuery: preparedHighlightQuery(rawQuery), candidate: rawCandidate)
  }

  static func fuzzyHighlightRanges(
    preparedQuery query: [UnicodeScalar],
    candidate rawCandidate: String
  ) -> [Range<Int>] {
    guard !query.isEmpty, !rawCandidate.isEmpty else { return [] }

    var offsets: [Int] = []
    var scalars: [UnicodeScalar] = []
    offsets.reserveCapacity(min(rawCandidate.utf8.count, 128))
    scalars.reserveCapacity(min(rawCandidate.utf8.count, 128))

    var charOffset = 0
    for ch in rawCandidate {
      if let first = ch.unicodeScalars.first {
        let lower = Self.lowercasedScalar(first)
        if isSearchableScalar(lower) {
          offsets.append(charOffset)
          scalars.append(lower)
        }
      }
      charOffset += 1
    }
    guard !scalars.isEmpty else { return [] }

    // 1. Contiguous compact substring match (O(|C| * |Q|) with zero allocations).
    let qCount = query.count
    let cCount = scalars.count
    if qCount <= cCount {
      let firstQ = query[0]
      let lastStart = cCount - qCount
      var start = 0
      while start <= lastStart {
        if scalars[start] == firstQ {
          var matched = true
          var j = 1
          while j < qCount {
            if scalars[start + j] != query[j] {
              matched = false
              break
            }
            j += 1
          }
          if matched {
            return mergeMonotonicOffsets(offsets[start..<(start + qCount)])
          }
        }
        start += 1
      }
    }

    // 2. Ordered subsequence match (O(|C|), zero allocations beyond matched offsets).
    var ordered: [Int] = []
    ordered.reserveCapacity(qCount)
    var qi = 0
    for ci in 0..<cCount where qi < qCount {
      if scalars[ci] == query[qi] {
        ordered.append(offsets[ci])
        qi += 1
      }
    }
    if qi == qCount {
      return mergeMonotonicOffsets(ordered)
    }

    // 3. Rare typo/alias LCS fallback using a flat 1D buffer (bounded to keep
    // per-row highlight cost strictly O(1) even on very long titles).
    return mergeMonotonicOffsets(
      lcsHighlightOffsets(query: query, scalars: scalars, offsets: offsets))
  }

  static func normalizedSearchText(_ value: String) -> String {
    var out = ""
    var previousWasSpace = false
    for scalar in value.lowercased().unicodeScalars {
      if isSearchableScalar(scalar) {
        out.unicodeScalars.append(scalar)
        previousWasSpace = false
      } else if !previousWasSpace {
        out.append(" ")
        previousWasSpace = true
      }
    }
    return out.trimmed
  }

  private static func lcsHighlightOffsets(
    query: [UnicodeScalar],
    scalars: [UnicodeScalar],
    offsets: [Int]
  ) -> [Int] {
    let qCount = min(query.count, 32)
    let cCount = min(scalars.count, 128)
    guard qCount > 0, cCount > 0 else { return [] }

    let cols = cCount + 1
    var table = ContiguousArray<Int32>(repeating: 0, count: (qCount + 1) * cols)
    for qi in stride(from: qCount - 1, through: 0, by: -1) {
      let rowBase = qi * cols
      let nextRowBase = (qi + 1) * cols
      let qScalar = query[qi]
      for ci in stride(from: cCount - 1, through: 0, by: -1) {
        if qScalar == scalars[ci] {
          table[rowBase + ci] = table[nextRowBase + ci + 1] + 1
        } else {
          table[rowBase + ci] = max(table[nextRowBase + ci], table[rowBase + ci + 1])
        }
      }
    }

    var matched: [Int] = []
    matched.reserveCapacity(qCount)
    var qi = 0
    var ci = 0
    while qi < qCount, ci < cCount {
      if query[qi] == scalars[ci] {
        matched.append(offsets[ci])
        qi += 1
        ci += 1
      } else if table[(qi + 1) * cols + ci] >= table[qi * cols + ci + 1] {
        qi += 1
      } else {
        ci += 1
      }
    }
    return matched
  }

  private static func mergeMonotonicOffsets<C: Collection>(_ offsets: C) -> [Range<Int>]
  where C.Element == Int {
    guard var start = offsets.first else { return [] }
    var previous = start
    var ranges: [Range<Int>] = []
    for offset in offsets.dropFirst() {
      if offset == previous + 1 {
        previous = offset
      } else {
        ranges.append(start..<previous + 1)
        start = offset
        previous = offset
      }
    }
    ranges.append(start..<previous + 1)
    return ranges
  }

  private static func exactContainmentScore(query: String, candidate: String) -> Int? {
    guard let range = candidate.range(of: query) else { return nil }
    let offset = candidate.distance(from: candidate.startIndex, to: range.lowerBound)
    return 220 - min(80, offset * 3) - max(0, candidate.count - query.count) / 6
  }

  private static func orderedMatchScore(query: [Character], candidate: String) -> Int? {
    let candidate = Array(candidate)
    guard !query.isEmpty else { return 0 }
    var queryIndex = 0
    var score = 0
    var previousMatchIndex: Int?
    for (candidateIndex, ch) in candidate.enumerated() {
      guard queryIndex < query.count else { break }
      guard ch == query[queryIndex] else { continue }
      score += 10
      if candidateIndex == 0 {
        score += 8
      } else {
        let previous = candidate[candidateIndex - 1]
        if previous == " " || previous == "-" || previous == "_" || previous == "."
          || previous == "#"
        {
          score += 6
        }
      }
      if let previousMatchIndex {
        score +=
          candidateIndex == previousMatchIndex + 1
          ? 8 : -min(6, candidateIndex - previousMatchIndex - 1)
      }
      previousMatchIndex = candidateIndex
      queryIndex += 1
    }
    guard queryIndex == query.count else { return nil }
    return 140 + score - max(0, candidate.count - query.count) / 4
  }

  private static func isSearchableScalar(_ scalar: UnicodeScalar) -> Bool {
    CharacterSet.alphanumerics.contains(scalar) || scalar.value == 35
  }

  private static func searchSegments(candidate: String) -> [Substring] {
    candidate.split(whereSeparator: { $0.isWhitespace })
  }

  private static func typoScore(query: PreparedFuzzyQuery, segment: [Character]) -> Int? {
    let queryCount = query.compactCount
    guard queryCount > 0, !segment.isEmpty else { return nil }
    let maxEdits = query.maxEdits
    guard queryCount <= segment.count + maxEdits else { return nil }
    let prefixLength = min(segment.count, queryCount + maxEdits)
    guard
      let distance = boundedEditDistance(
        query.compact, segment, rhsCount: prefixLength, maxDistance: maxEdits)
    else { return nil }
    return 105 - distance * 24 - abs(prefixLength - queryCount) * 3
      - max(0, segment.count - queryCount) / 4
  }

  static func allowedTypoCount(_ length: Int) -> Int {
    if length <= 2 { return 0 }
    if length <= 5 { return 1 }
    return 2
  }

  /// Levenshtein distance between `a` and the first `rhsCount` characters of
  /// `b`, nil once it must exceed `maxDistance`.
  private static func boundedEditDistance(
    _ a: [Character],
    _ b: [Character],
    rhsCount: Int,
    maxDistance: Int
  ) -> Int? {
    let bCount = min(rhsCount, b.count)
    if abs(a.count - bCount) > maxDistance { return nil }
    if a.isEmpty { return bCount <= maxDistance ? bCount : nil }
    if bCount == 0 { return a.count <= maxDistance ? a.count : nil }
    var previous = Array(0...bCount)
    var current = Array(repeating: 0, count: bCount + 1)
    for i in 1...a.count {
      current[0] = i
      var rowMin = current[0]
      for j in 1...bCount {
        let substitution = previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
        let insertion = current[j - 1] + 1
        let deletion = previous[j] + 1
        current[j] = min(substitution, insertion, deletion)
        rowMin = min(rowMin, current[j])
      }
      if rowMin > maxDistance { return nil }
      swap(&previous, &current)
    }
    return previous[bCount] <= maxDistance ? previous[bCount] : nil
  }

  /// ASCII whitespace plus sentinel `0xFE` (used by `ScoringByteSlab` to
  /// represent non-ASCII whitespace grapheme clusters such as `U+0020+U+FE0F`
  /// while keeping exact 1:1 `Character` parity for ASCII queries).
  @inline(__always)
  private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
    byte == 32 || byte == 9 || byte == 10 || byte == 11 || byte == 12 || byte == 0xFE
  }

  /// Zero-ARC pointer view of `PreparedFuzzyQuery` for inner scoring loops and
  /// parallel `concurrentPerform` chunks (avoids cross-core atomic refcount
  /// contention on `normalizedUTF8` and `compactUTF8`).
  struct PreparedASCIIQueryView {
    let normalized: UnsafeBufferPointer<UInt8>
    let compact: UnsafeBufferPointer<UInt8>
    let maxEdits: Int
    let mask: UInt64
  }

  /// Zero-allocation ASCII fuzzy scorer. Callers that already hold the
  /// candidate's precomputed a–z0–9 presence mask (`knownMask`) or already
  /// proved exact substring containment false (`skipExactContainment`) skip
  /// redundant scans and go straight to the remaining stages.
  static func fuzzyScoreASCII(
    prepared: PreparedFuzzyQuery,
    candidate: UnsafeBufferPointer<UInt8>,
    knownMask: UInt64? = nil,
    skipExactContainment: Bool = false
  ) -> Int? {
    prepared.normalizedUTF8.withUnsafeBufferPointer { nBuf in
      prepared.compactUTF8.withUnsafeBufferPointer { cBuf in
        fuzzyScoreASCII(
          query: PreparedASCIIQueryView(
            normalized: nBuf, compact: cBuf, maxEdits: prepared.maxEdits, mask: prepared.mask),
          candidate: candidate,
          knownMask: knownMask,
          skipExactContainment: skipExactContainment)
      }
    }
  }

  static func fuzzyScoreASCII(
    query: PreparedASCIIQueryView,
    candidate: UnsafeBufferPointer<UInt8>,
    knownMask: UInt64? = nil,
    skipExactContainment: Bool = false
  ) -> Int? {
    if query.normalized.isEmpty { return 0 }
    guard candidate.count > 0 else { return nil }

    let queryCount = query.compact.count
    let maxEdits = query.maxEdits
    var best: Int?

    if let knownMask {
      let missing = (query.mask & ~knownMask).nonzeroBitCount
      if missing > maxEdits { return nil }
      if missing == 0 {
        if !skipExactContainment,
          let exact = exactContainmentScoreASCII(
            query: query.normalized, candidate: candidate)
        {
          best = exact
        }
        if let ordered = orderedMatchScoreASCII(
          query: query.compact, candidate: candidate)
        {
          best = max(best ?? ordered, ordered)
        }
        if let current = best, current >= 105 { return current }
        guard queryCount > 0 else { return best }
        if maxEdits == 0, best == nil { return nil }
      }
      // When `1 <= missing <= maxEdits`, both exact containment and ordered
      // subsequence are impossible; jump directly to the typo ladder below.
    } else {
      if !skipExactContainment,
        let exact = exactContainmentScoreASCII(
          query: query.normalized, candidate: candidate)
      {
        best = exact
      }
      // Single pass computes ordered subsequence score AND the candidate's
      // a–z0–9 presence mask for sound typo-ladder pruning.
      let (ordered, candidateMask) = orderedMatchScoreAndMaskASCII(
        query: query.compact, candidate: candidate)
      if let ordered {
        best = max(best ?? ordered, ordered)
      }
      if let current = best, current >= 105 { return current }
      guard queryCount > 0 else { return best }
      if (query.mask & ~candidateMask).nonzeroBitCount > maxEdits {
        return best
      }
      if maxEdits == 0, best == nil { return nil }
    }

    let queryMask = query.mask
    let prefixCap = queryCount + maxEdits
    let rowWidth = prefixCap + 1
    return withUnsafeTemporaryAllocation(of: Int.self, capacity: rowWidth * 2) { dp in
      let prevBase = dp.baseAddress!
      let currBase = prevBase.advanced(by: rowWidth)
      let cCount = candidate.count
      let cBase = candidate.baseAddress!
      var hasWhitespace = false
      var segmentCount = 0
      var nonWhitespaceLen = 0
      var compactPrefixMask: UInt64 = 0
      var index = 0
      while index < cCount {
        while index < cCount, isASCIIWhitespace(cBase[index]) {
          hasWhitespace = true
          index += 1
        }
        let start = index
        var segPrefixMask: UInt64 = 0
        let segPrefixEnd = start + prefixCap
        while index < cCount {
          let b = cBase[index]
          if isASCIIWhitespace(b) { break }
          var bit: UInt64 = 0
          if b >= 97, b <= 122 {
            bit = 1 << UInt64(b - 97)
          } else if b >= 48, b <= 57 {
            bit = 1 << UInt64(b - 48 + 26)
          }
          if index < segPrefixEnd {
            segPrefixMask |= bit
          }
          if nonWhitespaceLen < prefixCap {
            compactPrefixMask |= bit
          }
          nonWhitespaceLen += 1
          index += 1
        }
        let segLen = index - start
        if segLen > 0 {
          segmentCount += 1
          if queryCount <= segLen + maxEdits,
            (queryMask & ~segPrefixMask).nonzeroBitCount <= maxEdits,
            let score = typoScoreASCII(
              query: query.compact, maxEdits: maxEdits,
              segment: cBase.advanced(by: start), segLen: segLen,
              prefixLength: min(segLen, prefixCap),
              prev: prevBase, curr: currBase)
          {
            best = max(best ?? score, score)
          }
        }
      }
      if hasWhitespace, segmentCount > 1, queryCount <= nonWhitespaceLen + maxEdits,
        (queryMask & ~compactPrefixMask).nonzeroBitCount <= maxEdits
      {
        let compactCopyLen = min(nonWhitespaceLen, prefixCap)
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: compactCopyLen) { compactBuf in
          var copied = 0
          var i = 0
          while i < cCount, copied < compactCopyLen {
            let b = cBase[i]
            if !isASCIIWhitespace(b) {
              compactBuf[copied] = b
              copied += 1
            }
            i += 1
          }
          if copied > 0,
            let score = typoScoreASCII(
              query: query.compact, maxEdits: maxEdits,
              segment: compactBuf.baseAddress!, segLen: nonWhitespaceLen,
              prefixLength: copied,
              prev: prevBase, curr: currBase)
          {
            best = max(best ?? score, score)
          }
        }
      }
      return best
    }
  }

  /// Ordered subsequence scorer when the candidate's presence mask is already
  /// known: skips bitmask accumulation and exits as soon as the final query
  /// byte matches.
  private static func orderedMatchScoreASCII(
    query: UnsafeBufferPointer<UInt8>,
    candidate: UnsafeBufferPointer<UInt8>
  ) -> Int? {
    let qCount = query.count
    if qCount == 0 { return 0 }
    let cCount = candidate.count
    guard qCount <= cCount else { return nil }
    let cBase = candidate.baseAddress!
    let qBase = query.baseAddress!
    var queryIndex = 0
    var score = 0
    var previousMatchIndex = -1
    var target = qBase[0]
    for candidateIndex in 0..<cCount {
      let byte = cBase[candidateIndex]
      guard byte == target else { continue }
      score += 10
      if candidateIndex == 0 {
        score += 8
      } else {
        let previous = cBase[candidateIndex - 1]
        if previous == 32 || previous == 45 || previous == 95 || previous == 46
          || previous == 35
        {
          score += 6
        }
      }
      if previousMatchIndex >= 0 {
        score +=
          candidateIndex == previousMatchIndex + 1
          ? 8 : -min(6, candidateIndex - previousMatchIndex - 1)
      }
      previousMatchIndex = candidateIndex
      queryIndex += 1
      if queryIndex == qCount {
        return 140 + score - max(0, cCount - qCount) / 4
      }
      target = qBase[queryIndex]
    }
    return nil
  }

  private static func exactContainmentScoreASCII(
    query: UnsafeBufferPointer<UInt8>,
    candidate: UnsafeBufferPointer<UInt8>
  ) -> Int? {
    let qCount = query.count
    let cCount = candidate.count
    guard qCount > 0, qCount <= cCount else { return nil }
    let qBase = query.baseAddress!
    let first = qBase[0]
    let limit = cCount - qCount
    let cBase = candidate.baseAddress!
    var offset = 0
    while offset <= limit {
      if cBase[offset] == first {
        var matched = true
        var j = 1
        while j < qCount {
          if cBase[offset + j] != qBase[j] {
            matched = false
            break
          }
          j += 1
        }
        if matched {
          return 220 - min(80, offset * 3) - max(0, cCount - qCount) / 6
        }
      }
      offset += 1
    }
    return nil
  }

  private static func orderedMatchScoreAndMaskASCII(
    query: UnsafeBufferPointer<UInt8>,
    candidate: UnsafeBufferPointer<UInt8>
  ) -> (score: Int?, mask: UInt64) {
    let qCount = query.count
    let cCount = candidate.count
    var mask: UInt64 = 0
    if qCount == 0 {
      return (0, 0)
    }
    let qBase = query.baseAddress!
    var queryIndex = 0
    var score = 0
    var previousMatchIndex = -1
    var target = qBase[0]
    let cBase = candidate.baseAddress!
    for candidateIndex in 0..<cCount {
      let byte = cBase[candidateIndex]
      if byte >= 97, byte <= 122 {
        mask |= 1 << UInt64(byte - 97)
      } else if byte >= 48, byte <= 57 {
        mask |= 1 << UInt64(byte - 48 + 26)
      }
      guard queryIndex < qCount, byte == target else { continue }
      score += 10
      if candidateIndex == 0 {
        score += 8
      } else {
        let previous = cBase[candidateIndex - 1]
        if previous == 32 || previous == 45 || previous == 95 || previous == 46
          || previous == 35
        {
          score += 6
        }
      }
      if previousMatchIndex >= 0 {
        score +=
          candidateIndex == previousMatchIndex + 1
          ? 8 : -min(6, candidateIndex - previousMatchIndex - 1)
      }
      previousMatchIndex = candidateIndex
      queryIndex += 1
      if queryIndex < qCount {
        target = qBase[queryIndex]
      }
    }
    guard queryIndex == qCount else { return (nil, mask) }
    return (140 + score - max(0, cCount - qCount) / 4, mask)
  }

  private static func typoScoreASCII(
    query: UnsafeBufferPointer<UInt8>,
    maxEdits: Int,
    segment: UnsafePointer<UInt8>,
    segLen: Int,
    prefixLength: Int,
    prev: UnsafeMutablePointer<Int>,
    curr: UnsafeMutablePointer<Int>
  ) -> Int? {
    let queryCount = query.count
    guard queryCount > 0, segLen > 0, queryCount <= segLen + maxEdits else { return nil }
    guard
      let distance = boundedEditDistanceASCII(
        query, segment, rhsCount: prefixLength, maxDistance: maxEdits, prev: prev, curr: curr)
    else { return nil }
    return 105 - distance * 24 - abs(prefixLength - queryCount) * 3
      - max(0, segLen - queryCount) / 4
  }

  private static func boundedEditDistanceASCII(
    _ a: UnsafeBufferPointer<UInt8>,
    _ b: UnsafePointer<UInt8>,
    rhsCount: Int,
    maxDistance: Int,
    prev: UnsafeMutablePointer<Int>,
    curr: UnsafeMutablePointer<Int>
  ) -> Int? {
    let aCount = a.count
    let bCount = rhsCount
    if abs(aCount - bCount) > maxDistance { return nil }
    if aCount == 0 { return bCount <= maxDistance ? bCount : nil }
    if bCount == 0 { return aCount <= maxDistance ? aCount : nil }
    let aBase = a.baseAddress!
    if maxDistance == 0 {
      for i in 0..<aCount {
        if aBase[i] != b[i] { return nil }
      }
      return 0
    }
    var p = prev
    var c = curr
    for j in 0...bCount { p[j] = j }
    for i in 1...aCount {
      let aByte = aBase[i - 1]
      c[0] = i
      var rowMin = i
      for j in 1...bCount {
        let substitution = p[j - 1] + (aByte == b[j - 1] ? 0 : 1)
        let insertion = c[j - 1] + 1
        let deletion = p[j] + 1
        let value = min(substitution, min(insertion, deletion))
        c[j] = value
        if value < rowMin { rowMin = value }
      }
      if rowMin > maxDistance { return nil }
      let tmp = p
      p = c
      c = tmp
    }
    let result = p[bCount]
    return result <= maxDistance ? result : nil
  }
}

import CoreGraphics
import FlashCore
import Foundation
import os

struct AssignedHint {
  let target: JumpTarget
  /// Canonical, lowercase label — what the alphabet produced.
  let label: String
  /// Pre-uppercased copy used by every render and every per-keystroke
  /// prefix match. Computed once at assign time, never per-frame.
  let display: String

  init(target: JumpTarget, label: String) {
    self.target = target
    self.label = label
    self.display = label.uppercased()
  }
}

/// Compact, self-contained alphabet description threaded into `HintAssigner`.
/// Carries exact ANSI physical key geometry when available so transition tables
/// and cache fingerprints account for finger, column, reach and priority edits.
struct HintAlphabet: Equatable, Sendable {
  let chars: [Character]
  let keyGeometry: [Character: Alphabet.KeyGeometry]
  let leftHand: Set<Character>
  let keyScores: [Character: Int]
  let keyRows: [Character: Int]
  let keyColumns: [Character: Int]

  init(_ resolved: Alphabet.Resolved) {
    self.chars = resolved.chars
    self.keyGeometry = resolved.keyGeometry
    self.leftHand = resolved.leftHand
    self.keyScores = resolved.keyScores
    self.keyRows = resolved.keyRows
    self.keyColumns = resolved.keyColumns
  }

  init(
    chars: [Character],
    keyGeometry: [Character: Alphabet.KeyGeometry] = [:],
    leftHand: Set<Character> = [],
    keyScores: [Character: Int] = [:],
    keyRows: [Character: Int] = [:],
    keyColumns: [Character: Int] = [:]
  ) {
    self.chars = chars
    self.keyGeometry = keyGeometry
    self.leftHand = leftHand
    self.keyScores = keyScores
    self.keyRows = keyRows
    self.keyColumns = keyColumns
  }
}

enum HintAssigner {
  /// Per-keystroke overhead added to every key press. At 175, the worst
  /// single-char key (bottom pinky, 175 + 305 = 480) stays strictly cheaper
  /// than the best two-char pair (home index alternation, 350 + 200 - 35 = 515),
  /// keeping single-key hints ahead of two-key hints without ad-hoc overrides.
  static let strokeOverhead = 175

  // MARK: - Assignment Entry Points

  /// Label `targets` with the prefix-free set for their count. `order` says
  /// which target gets the easiest label: the first in reading order, the one
  /// nearest the visual centre weighted by salience, or, with zones, the first
  /// key of every label names the keyboard-shaped zone of `region` the target
  /// sits in. Nearby multi-character hints run a bounded spatial-dispersion
  /// pass so adjacent controls avoid transposition traps and prefix clusters.
  static func assign(
    targets: [JumpTarget],
    alphabet: HintAlphabet,
    minLength: Int = 1,
    order: Config.LabelOrder = .reading,
    region: CGRect? = nil,
    preserving previous: [AssignedHint] = []
  ) -> [AssignedHint] {
    let labels = alignedLabels(
      targets: targets, alphabet: alphabet, minLength: minLength, order: order, region: region)
    guard !previous.isEmpty else {
      var out: [AssignedHint] = []
      out.reserveCapacity(targets.count)
      for (t, l) in zip(targets, labels) {
        out.append(AssignedHint(target: t, label: l))
      }
      return out
    }
    return relabel(targets: targets, labels: labels, previous: previous)
  }

  static func assign(
    targets: [JumpTarget],
    alphabet: [Character],
    keyGeometry: [Character: Alphabet.KeyGeometry] = [:],
    leftHand: Set<Character> = [],
    keyScores: [Character: Int] = [:],
    keyRows: [Character: Int] = [:],
    keyColumns: [Character: Int] = [:],
    minLength: Int = 1,
    order: Config.LabelOrder = .reading,
    region: CGRect? = nil,
    preserving previous: [AssignedHint] = []
  ) -> [AssignedHint] {
    assign(
      targets: targets,
      alphabet: HintAlphabet(
        chars: alphabet, keyGeometry: keyGeometry, leftHand: leftHand,
        keyScores: keyScores, keyRows: keyRows, keyColumns: keyColumns),
      minLength: minLength,
      order: order,
      region: region,
      preserving: previous)
  }

  /// Append disjoint, prefix-free labels for `additional` targets while
  /// leaving `existing` hints untouched whenever the current label space has
  /// room. Falls back to full `assign` only when the alphabet is tight and
  /// requires reclaiming prefixes or increasing label length.
  static func assignAppending(
    existing: [AssignedHint],
    additional: [JumpTarget],
    alphabet: HintAlphabet,
    minLength: Int = 1,
    order: Config.LabelOrder = .reading,
    region: CGRect? = nil
  ) -> [AssignedHint] {
    guard !additional.isEmpty else { return existing }
    guard !existing.isEmpty else {
      return assign(
        targets: additional, alphabet: alphabet, minLength: minLength, order: order, region: region)
    }
    let k = alphabet.chars.count
    guard k >= 2 else {
      return assign(
        targets: existing.map(\.target) + additional, alphabet: alphabet, minLength: minLength,
        order: order, region: region)
    }

    let table = transitionTable(for: alphabet)
    var trie = PrefixTrie(alphabetSize: k)
    var usedSingle = [Bool](repeating: false, count: k)
    var maxLen = 0
    var canUseTrie = true
    for hint in existing {
      let label = hint.label
      var indices: [Int] = []
      indices.reserveCapacity(label.count)
      for ch in label {
        guard let idx = table.charIndex[ch] else {
          canUseTrie = false
          break
        }
        indices.append(idx)
      }
      if !canUseTrie || indices.isEmpty { break }
      if indices.count > maxLen { maxLen = indices.count }
      if indices.count == 1 { usedSingle[indices[0]] = true }
      trie.insert(indices)
    }

    if canUseTrie {
      let minLen = max(1, minLength)
      if maxLen <= 1, minLen == 1 {
        let freeCount = usedSingle.reduce(0) { $0 + ($1 ? 0 : 1) }
        if freeCount >= additional.count {
          var out = existing
          out.reserveCapacity(existing.count + additional.count)
          var extraIndex = 0
          for i in 0..<k where !usedSingle[i] {
            out.append(AssignedHint(target: additional[extraIndex], label: String(table.chars[i])))
            extraIndex += 1
            if extraIndex == additional.count { break }
          }
          return out
        }
      }

      let targetLen = max(minLen, maxLen)
      if targetLen >= 2 {
        let extra = bestFirstFixedLength(
          count: additional.count,
          length: targetLen,
          table: table,
          prefixIndex: -1,
          excluding: trie)
        if extra.labels.count == additional.count {
          var out = existing
          out.reserveCapacity(existing.count + additional.count)
          for (target, label) in zip(additional, extra.labels) {
            out.append(AssignedHint(target: target, label: label))
          }
          return out
        }
      }
    }

    return assign(
      targets: existing.map(\.target) + additional, alphabet: alphabet, minLength: minLength,
      order: order, region: region)
  }

  static func assignAppending(
    existing: [AssignedHint],
    additional: [JumpTarget],
    alphabet: [Character],
    keyGeometry: [Character: Alphabet.KeyGeometry] = [:],
    leftHand: Set<Character> = [],
    keyScores: [Character: Int] = [:],
    keyRows: [Character: Int] = [:],
    keyColumns: [Character: Int] = [:],
    minLength: Int = 1,
    order: Config.LabelOrder = .reading,
    region: CGRect? = nil
  ) -> [AssignedHint] {
    assignAppending(
      existing: existing,
      additional: additional,
      alphabet: HintAlphabet(
        chars: alphabet, keyGeometry: keyGeometry, leftHand: leftHand,
        keyScores: keyScores, keyRows: keyRows, keyColumns: keyColumns),
      minLength: minLength,
      order: order,
      region: region)
  }

  /// One label per target, in target order, laid out by `order`.
  static func alignedLabels(
    targets: [JumpTarget],
    alphabet: HintAlphabet,
    minLength: Int = 1,
    order: Config.LabelOrder,
    region: CGRect? = nil
  ) -> [String] {
    guard !targets.isEmpty else { return [] }
    let fingerprint = AlphabetFingerprint(alphabet)
    let disperse = hasDistinctSpatialFrames(targets)
    switch order {
    case .reading:
      let generated = generateLabelsWithCosts(
        count: targets.count, fingerprint: fingerprint, alphabet: alphabet,
        minLength: minLength, prefixKey: nil)
      guard disperse else { return generated.labels }
      var aligned = [String](repeating: "", count: targets.count)
      var grid = SpatialGrid()
      disperseLabels(
        orderIndices: Array(targets.indices),
        labels: generated.labels,
        costs: generated.costs,
        targets: targets,
        isZones: false,
        grid: &grid,
        aligned: &aligned)
      return aligned

    case .center:
      let generated = generateLabelsWithCosts(
        count: targets.count, fingerprint: fingerprint, alphabet: alphabet,
        minLength: minLength, prefixKey: nil)
      let ranks = HintLabelOrdering.centerRanks(targets: targets, region: region)
      var aligned = [String](repeating: "", count: targets.count)
      if disperse {
        var grid = SpatialGrid()
        disperseLabels(
          orderIndices: ranks,
          labels: generated.labels,
          costs: generated.costs,
          targets: targets,
          isZones: false,
          grid: &grid,
          aligned: &aligned)
      } else {
        for (position, index) in ranks.enumerated() where position < generated.labels.count {
          aligned[index] = generated.labels[position]
        }
      }
      return aligned

    case .zones:
      let rows = HintLabelOrdering.zoneRows(
        alphabet: alphabet.chars, keyRows: alphabet.keyRows, keyColumns: alphabet.keyColumns)
      let zones = HintLabelOrdering.zones(frames: targets.map(\.frame), rows: rows, region: region)
      var aligned = [String](repeating: "", count: targets.count)
      var members: [Character: [Int]] = [:]
      var zoneOrder: [Character] = []
      for (index, zone) in zones.enumerated() {
        if members[zone] == nil { zoneOrder.append(zone) }
        members[zone, default: []].append(index)
      }
      var grid = SpatialGrid()
      let innerMinLength = max(1, minLength - 1)
      for zone in zoneOrder {
        let indexes = members[zone] ?? []
        let inner = generateLabelsWithCosts(
          count: indexes.count, fingerprint: fingerprint, alphabet: alphabet,
          minLength: innerMinLength, prefixKey: zone)
        let prefix = String(zone)
        var fullLabels: [String] = []
        fullLabels.reserveCapacity(inner.labels.count)
        for suffix in inner.labels {
          fullLabels.append(prefix + suffix)
        }
        if disperse {
          disperseLabels(
            orderIndices: indexes,
            labels: fullLabels,
            costs: inner.costs,
            targets: targets,
            isZones: true,
            grid: &grid,
            aligned: &aligned)
        } else {
          for (position, index) in indexes.enumerated() where position < fullLabels.count {
            aligned[index] = fullLabels[position]
          }
        }
      }
      return aligned
    }
  }

  // MARK: - Label Generation

  /// Generate `count` prefix-free labels ordered from easiest to hardest using
  /// an ANSI ergonomic cost model and depth-capped cost-weighted prefix tree.
  ///
  /// When `prefixKey` is supplied (used by `.zones`), the first character of
  /// each generated suffix pays the physical transition from `prefixKey` (and
  /// the second pays the trigram penalty from `prefixKey`), avoiding same-key
  /// repeats like `ff`/`tt` in favour of opposite-hand home keys.
  static func generateLabels(
    count: Int,
    alphabet: HintAlphabet,
    minLength: Int = 1,
    prefixKey: Character? = nil
  ) -> [String] {
    guard count > 0 else { return [] }
    let fingerprint = AlphabetFingerprint(alphabet)
    return generateLabelsWithCosts(
      count: count, fingerprint: fingerprint, alphabet: alphabet,
      minLength: minLength, prefixKey: prefixKey
    ).labels
  }

  static func generateLabels(
    count: Int,
    alphabet: [Character],
    keyGeometry: [Character: Alphabet.KeyGeometry] = [:],
    leftHand: Set<Character> = [],
    keyScores: [Character: Int] = [:],
    keyRows: [Character: Int] = [:],
    minLength: Int = 1,
    prefixKey: Character? = nil
  ) -> [String] {
    generateLabels(
      count: count,
      alphabet: HintAlphabet(
        chars: alphabet, keyGeometry: keyGeometry, leftHand: leftHand,
        keyScores: keyScores, keyRows: keyRows),
      minLength: minLength,
      prefixKey: prefixKey)
  }

  /// Ergonomic typing cost of `label` under `alphabet` (lower is easier).
  static func labelCost(_ label: String, alphabet: HintAlphabet) -> Int {
    let chars = Array(label)
    guard !chars.isEmpty else { return 0 }
    let table = transitionTable(for: alphabet)
    var indices: [Int] = []
    indices.reserveCapacity(chars.count)
    for ch in chars {
      if let idx = table.charIndex[ch] {
        indices.append(idx)
      } else {
        // Key outside the subset: score directly from geometry if present.
        return directLabelCost(chars, alphabet: alphabet)
      }
    }
    var cost = 0
    for pos in 0..<indices.count {
      let cur = indices[pos]
      cost += strokeOverhead + table.efforts[cur]
      if pos >= 1 {
        cost += table.transition(indices[pos - 1], cur)
      }
      if pos >= 2 {
        cost += table.trigramCost(indices[pos - 2], indices[pos - 1], cur)
      }
    }
    return cost
  }

  static func labelCost(_ label: String, resolved: Alphabet.Resolved) -> Int {
    labelCost(label, alphabet: HintAlphabet(resolved))
  }

  private static func directLabelCost(_ chars: [Character], alphabet: HintAlphabet) -> Int {
    var extendedChars = alphabet.chars
    var seen = Set(extendedChars)
    for ch in chars where seen.insert(ch).inserted {
      extendedChars.append(ch)
    }
    let extended = HintAlphabet(
      chars: extendedChars,
      keyGeometry: alphabet.keyGeometry,
      leftHand: alphabet.leftHand,
      keyScores: alphabet.keyScores,
      keyRows: alphabet.keyRows,
      keyColumns: alphabet.keyColumns)
    let table = TransitionTable(alphabet: extended)
    var indices: [Int] = []
    indices.reserveCapacity(chars.count)
    for ch in chars {
      guard let idx = table.charIndex[ch] else { return 0 }
      indices.append(idx)
    }
    var cost = 0
    for pos in 0..<indices.count {
      let cur = indices[pos]
      cost += strokeOverhead + table.efforts[cur]
      if pos >= 1 {
        cost += table.transition(indices[pos - 1], cur)
      }
      if pos >= 2 {
        cost += table.trigramCost(indices[pos - 2], indices[pos - 1], cur)
      }
    }
    return cost
  }

  // MARK: - Relabeling (--multi)

  /// What makes a target the same control across two walks: walk ids are
  /// ordinals, so match on what it is and where it sits.
  private struct Identity: Hashable {
    let providerID: String
    let pid: pid_t?
    let role: String?
    let label: String?
    let url: String?
    let contextID: String?
    let frame: [Int]

    init(_ target: JumpTarget) {
      providerID = target.providerID
      pid = target.pid
      role = target.role
      label = target.accessibilityLabel
      url = target.url
      contextID = target.contextID
      let frame = target.frame
      self.frame = [frame.minX, frame.minY, frame.width, frame.height].map {
        $0.isFinite ? Int($0.rounded()) : 0
      }
    }
  }

  /// `labels[i]` is the label target `i` would get on a fresh assignment.
  private static func relabel(
    targets: [JumpTarget], labels: [String], previous: [AssignedHint]
  ) -> [AssignedHint] {
    let available = Set(labels)
    var previousLabels: [Identity: [String]] = [:]
    for hint in previous {
      previousLabels[Identity(hint.target), default: []].append(hint.label)
    }
    var taken = Set<String>()
    var kept = [String?](repeating: nil, count: targets.count)
    for (index, target) in targets.enumerated() {
      let identity = Identity(target)
      guard var queue = previousLabels[identity], !queue.isEmpty else { continue }
      let label = queue.removeFirst()
      previousLabels[identity] = queue
      if available.contains(label), taken.insert(label).inserted {
        kept[index] = label
      }
    }
    // A new target keeps the label its position earns when nobody kept it.
    for index in targets.indices where kept[index] == nil && index < labels.count {
      if taken.insert(labels[index]).inserted { kept[index] = labels[index] }
    }
    var cursor = 0
    var out: [AssignedHint] = []
    out.reserveCapacity(targets.count)
    for (index, target) in targets.enumerated() {
      if let label = kept[index] {
        out.append(AssignedHint(target: target, label: label))
        continue
      }
      while cursor < labels.count, taken.contains(labels[cursor]) { cursor += 1 }
      guard cursor < labels.count else { break }
      taken.insert(labels[cursor])
      out.append(AssignedHint(target: target, label: labels[cursor]))
    }
    return out
  }

  // MARK: - Cached Generation Pipeline

  private struct GeneratedLabels: Sendable {
    let labels: [String]
    let costs: [Int]
  }

  private struct LabelsKey: Hashable, Sendable {
    let fingerprint: AlphabetFingerprint
    let minLength: Int
    let count: Int
    let prefixIndex: Int
  }

  private static func transitionTable(
    for alphabet: HintAlphabet, fingerprint: AlphabetFingerprint? = nil
  ) -> TransitionTable {
    let fp = fingerprint ?? AlphabetFingerprint(alphabet)
    if let cached = caches.withLock({ $0.tableCache.value(for: fp) }) {
      return cached
    }
    let table = TransitionTable(alphabet: alphabet)
    caches.withLock { $0.tableCache.set(fp, value: table) }
    return table
  }

  private static func generateLabelsWithCosts(
    count: Int,
    fingerprint: AlphabetFingerprint,
    alphabet: HintAlphabet,
    minLength: Int,
    prefixKey: Character?
  ) -> GeneratedLabels {
    guard count > 0 else { return GeneratedLabels(labels: [], costs: []) }
    let table = transitionTable(for: alphabet, fingerprint: fingerprint)
    let prefixIndex = prefixKey.flatMap { table.charIndex[$0] } ?? -1
    let key = LabelsKey(
      fingerprint: fingerprint,
      minLength: max(1, minLength),
      count: count,
      prefixIndex: prefixIndex)
    if let cached = caches.withLock({ $0.labelsCache.value(for: key) }) {
      return cached
    }
    let computed = computeLabels(
      count: count, table: table, minLength: max(1, minLength), prefixIndex: prefixIndex)
    caches.withLock { $0.labelsCache.set(key, value: computed) }
    return computed
  }

  private static func computeLabels(
    count: Int,
    table: TransitionTable,
    minLength: Int,
    prefixIndex: Int
  ) -> GeneratedLabels {
    let k = table.k
    guard k >= 2 else {
      let ch = String(table.chars.first ?? "a")
      return GeneratedLabels(
        labels: [String](repeating: ch, count: count),
        costs: [Int](repeating: strokeOverhead + 100, count: count))
    }

    // Regime 1: fits in single-key labels.
    if minLength == 1 && count <= k {
      if prefixIndex < 0 {
        var labels: [String] = []
        var costs: [Int] = []
        labels.reserveCapacity(count)
        costs.reserveCapacity(count)
        for i in 0..<count {
          labels.append(String(table.chars[i]))
          costs.append(table.singleCosts[i])
        }
        return GeneratedLabels(labels: labels, costs: costs)
      }
      var order = Array(0..<k)
      var costsByIdx = [Int](repeating: 0, count: k)
      for i in 0..<k {
        costsByIdx[i] = table.singleCosts[i] + table.transition(prefixIndex, i)
      }
      order.sort { a, b in
        if costsByIdx[a] != costsByIdx[b] { return costsByIdx[a] < costsByIdx[b] }
        return a < b
      }
      var labels: [String] = []
      var costs: [Int] = []
      labels.reserveCapacity(count)
      costs.reserveCapacity(count)
      for idx in order.prefix(count) {
        labels.append(String(table.chars[idx]))
        costs.append(costsByIdx[idx])
      }
      return GeneratedLabels(labels: labels, costs: costs)
    }

    // Regime 2: mixed 1- and 2-char prefix-free tree via weighted prefix expansion.
    let kSquared = k * k
    if minLength == 1 && count < kSquared {
      return weightedMixedTree(count: count, table: table, prefixIndex: prefixIndex)
    }
    if minLength == 1 && count == kSquared {
      return bestFirstFixedLength(
        count: count, length: 2, table: table, prefixIndex: prefixIndex, excluding: nil)
    }

    // Compute strict depth cap: maxLen = max(minLength, ceilLog_k(count)).
    let maxLen = max(minLength, ceilLog(count, base: k))

    // Regime 3: fits at uniform length `minLength` (>= 2) via lazy A* best-first search.
    if maxLen == minLength {
      return bestFirstFixedLength(
        count: count, length: minLength, table: table, prefixIndex: prefixIndex, excluding: nil)
    }

    // Regime 4: `count > k^max(2, minLength)` -> smooth mixed `d` + `(d+1)` tree
    // expanding only the minimum needed depth-`d` leaves (`d = maxLen - 1`, `k^d < count`).
    return smoothMultiDepthTree(
      count: count, baseDepth: maxLen - 1, table: table, prefixIndex: prefixIndex)
  }

  // MARK: - Regime 2: Weighted Prefix Expansion (1+2-char)

  private struct TreeLeaf: Sendable {
    let cost: Int
    let len: UInt8
    let first: UInt16
    let second: UInt16

    @inline(__always)
    static func comesBefore(_ a: TreeLeaf, _ b: TreeLeaf) -> Bool {
      if a.cost != b.cost { return a.cost < b.cost }
      if a.len != b.len { return a.len < b.len }
      if a.first != b.first { return a.first < b.first }
      return a.second < b.second
    }
  }

  private static func weightedMixedTree(
    count: Int,
    table: TransitionTable,
    prefixIndex: Int
  ) -> GeneratedLabels {
    let k = table.k
    var weights = [Double](repeating: 0, count: count)
    for i in 0..<count {
      weights[i] = 1.0 / (1.0 + Double(i) / 8.0)
    }

    // Build single-leaf list and per-prefix pre-sorted child lists.
    var singles: [TreeLeaf] = []
    singles.reserveCapacity(k)
    let childrenByPrefix: [[TreeLeaf]]
    if prefixIndex < 0 {
      for i in 0..<k {
        singles.append(TreeLeaf(cost: table.singleCosts[i], len: 1, first: UInt16(i), second: 0))
      }
      childrenByPrefix = table.sortedChildren
    } else {
      var perPrefix: [[TreeLeaf]] = []
      perPrefix.reserveCapacity(k)
      for i in 0..<k {
        let pTrans = table.transition(prefixIndex, i)
        let sCost = table.singleCosts[i] + pTrans
        singles.append(TreeLeaf(cost: sCost, len: 1, first: UInt16(i), second: 0))
        var row: [TreeLeaf] = []
        row.reserveCapacity(k)
        for j in 0..<k {
          let cost =
            sCost + table.singleCosts[j] + table.transition(i, j)
            + table.trigramCost(prefixIndex, i, j)
          row.append(TreeLeaf(cost: cost, len: 2, first: UInt16(i), second: UInt16(j)))
        }
        row.sort(by: TreeLeaf.comesBefore)
        perPrefix.append(row)
      }
      childrenByPrefix = perPrefix
    }
    singles.sort(by: TreeLeaf.comesBefore)

    var currentLeaves = singles
    var nextLeaves: [TreeLeaf] = []
    nextLeaves.reserveCapacity(count + k)
    var expanded = [Bool](repeating: false, count: k)
    var expandedCount = 0

    // Minimum prefixes needed so (k - P) + P * k >= count.
    let minPrefixes = (count - k + (k - 2)) / (k - 1)

    @inline(__always)
    func evaluateCandidate(_ p: Int, avail: Int, cutoff: Double) -> Double {
      let cand = UInt16(p)
      let childList = childrenByPrefix[p]
      let curCount = currentLeaves.count
      let childCount = childList.count
      var ci = 0
      var bi = 0
      var pos = 0
      var sum = 0.0
      while pos < avail {
        while ci < curCount && currentLeaves[ci].len == 1 && currentLeaves[ci].first == cand {
          ci += 1
        }
        let chosenCost: Int
        if ci < curCount && bi < childCount {
          if TreeLeaf.comesBefore(currentLeaves[ci], childList[bi]) {
            chosenCost = currentLeaves[ci].cost
            ci += 1
          } else {
            chosenCost = childList[bi].cost
            bi += 1
          }
        } else if ci < curCount {
          chosenCost = currentLeaves[ci].cost
          ci += 1
        } else {
          chosenCost = childList[bi].cost
          bi += 1
        }
        sum += Double(chosenCost) * weights[pos]
        if sum >= cutoff { return sum }
        pos += 1
      }
      return sum
    }

    func commitExpansion(_ p: Int) {
      let cand = UInt16(p)
      let childList = childrenByPrefix[p]
      let curCount = currentLeaves.count
      let childCount = childList.count
      let remainingSingles = k - expandedCount - 1
      let limit = count + remainingSingles
      nextLeaves.removeAll(keepingCapacity: true)
      var ci = 0
      var bi = 0
      while nextLeaves.count < limit && (ci < curCount || bi < childCount) {
        while ci < curCount && currentLeaves[ci].len == 1 && currentLeaves[ci].first == cand {
          ci += 1
        }
        if ci < curCount && bi < childCount {
          if TreeLeaf.comesBefore(currentLeaves[ci], childList[bi]) {
            nextLeaves.append(currentLeaves[ci])
            ci += 1
          } else {
            nextLeaves.append(childList[bi])
            bi += 1
          }
        } else if ci < curCount {
          nextLeaves.append(currentLeaves[ci])
          ci += 1
        } else if bi < childCount {
          nextLeaves.append(childList[bi])
          bi += 1
        }
      }
      swap(&currentLeaves, &nextLeaves)
      expanded[p] = true
      expandedCount += 1
    }

    // Phase 1: expand up to `minPrefixes` to achieve leaf capacity >= `count`.
    while expandedCount < minPrefixes {
      let avail = min(count, currentLeaves.count + k - 1)
      var bestP = -1
      var bestScore = Double.infinity
      for p in 0..<k where !expanded[p] {
        let score = evaluateCandidate(p, avail: avail, cutoff: bestScore)
        if score < bestScore {
          bestScore = score
          bestP = p
        }
      }
      guard bestP >= 0 else { break }
      commitExpansion(bestP)
    }

    // Phase 2: expand additional singles whenever doing so strictly lowers
    // weighted top-`count` cost (balances hands and drops awkward tails).
    var currentScore = 0.0
    for i in 0..<count {
      currentScore += Double(currentLeaves[i].cost) * weights[i]
    }
    while expandedCount < k {
      var bestP = -1
      var bestScore = currentScore - 1e-9
      for p in 0..<k where !expanded[p] {
        let score = evaluateCandidate(p, avail: count, cutoff: bestScore)
        if score < bestScore {
          bestScore = score
          bestP = p
        }
      }
      guard bestP >= 0 else { break }
      commitExpansion(bestP)
      currentScore = bestScore
    }

    // Emit singles first, then doubles (each already in exact ascending cost order).
    // For unprioritized layouts `maxSingle < minDouble` already holds; partitioning
    // keeps `lastSingle < firstDouble` true even under aggressive `key_priority`.
    var singleLabels: [String] = []
    var singleCosts: [Int] = []
    var doubleLabels: [String] = []
    var doubleCosts: [Int] = []
    singleLabels.reserveCapacity(k)
    singleCosts.reserveCapacity(k)
    doubleLabels.reserveCapacity(count)
    doubleCosts.reserveCapacity(count)
    var buf: [Character] = [table.chars[0], table.chars[0]]
    for i in 0..<count {
      let leaf = currentLeaves[i]
      if leaf.len == 1 {
        singleLabels.append(String(table.chars[Int(leaf.first)]))
        singleCosts.append(leaf.cost)
      } else {
        buf[0] = table.chars[Int(leaf.first)]
        buf[1] = table.chars[Int(leaf.second)]
        doubleLabels.append(String(buf))
        doubleCosts.append(leaf.cost)
      }
    }
    return GeneratedLabels(
      labels: singleLabels + doubleLabels,
      costs: singleCosts + doubleCosts)
  }

  // MARK: - Regime 3: Lazy Best-First A* Fixed-Length Expansion

  private struct PackedSeq: Comparable, Sendable {
    var hi: UInt64 = 0
    var lo: UInt64 = 0
    var overflow: [UInt8] = []

    @inline(__always)
    func appending(_ idx: Int, at depth: Int) -> PackedSeq {
      var copy = self
      if depth < 8 && idx < 255 {
        let shift = (7 - depth) * 8
        copy.hi |= UInt64(idx + 1) << shift
      } else if depth < 16 && idx < 255 {
        let shift = (15 - depth) * 8
        copy.lo |= UInt64(idx + 1) << shift
      } else {
        copy.overflow.append(UInt8(truncatingIfNeeded: idx))
      }
      return copy
    }

    @inline(__always)
    func index(at pos: Int) -> Int {
      if pos < 8 {
        let shift = (7 - pos) * 8
        return Int((hi >> shift) & 0xFF) - 1
      } else if pos < 16 {
        let shift = (15 - pos) * 8
        return Int((lo >> shift) & 0xFF) - 1
      }
      return Int(overflow[pos - 16])
    }

    func string(chars: [Character], depth: Int) -> String {
      var buf = [Character](repeating: chars[0], count: depth)
      for i in 0..<depth {
        buf[i] = chars[index(at: i)]
      }
      return String(buf)
    }

    static func < (lhs: PackedSeq, rhs: PackedSeq) -> Bool {
      if lhs.hi != rhs.hi { return lhs.hi < rhs.hi }
      if lhs.lo != rhs.lo { return lhs.lo < rhs.lo }
      return lhs.overflow.lexicographicallyPrecedes(rhs.overflow)
    }
  }

  private struct SearchNode: Comparable {
    let f: Int
    let g: Int
    let seq: PackedSeq
    let depth: Int
    let trieNode: Int

    static func < (lhs: SearchNode, rhs: SearchNode) -> Bool {
      if lhs.f != rhs.f { return lhs.f < rhs.f }
      return lhs.seq < rhs.seq
    }
  }

  private struct MinHeap<Element: Comparable> {
    private var storage: [Element] = []

    var isEmpty: Bool { storage.isEmpty }

    mutating func reserveCapacity(_ capacity: Int) {
      storage.reserveCapacity(capacity)
    }

    mutating func push(_ element: Element) {
      storage.append(element)
      var idx = storage.count - 1
      while idx > 0 {
        let parent = (idx - 1) >> 1
        if storage[idx] < storage[parent] {
          storage.swapAt(idx, parent)
          idx = parent
        } else {
          break
        }
      }
    }

    mutating func pop() -> Element? {
      guard !storage.isEmpty else { return nil }
      if storage.count == 1 { return storage.removeLast() }
      let top = storage[0]
      storage[0] = storage.removeLast()
      var idx = 0
      let count = storage.count
      while true {
        let left = (idx << 1) + 1
        let right = left + 1
        var smallest = idx
        if left < count && storage[left] < storage[smallest] { smallest = left }
        if right < count && storage[right] < storage[smallest] { smallest = right }
        if smallest == idx { break }
        storage.swapAt(idx, smallest)
        idx = smallest
      }
      return top
    }
  }

  private static func bestFirstFixedLength(
    count: Int,
    length: Int,
    table: TransitionTable,
    prefixIndex: Int,
    excluding trie: PrefixTrie?
  ) -> GeneratedLabels {
    let k = table.k
    guard count > 0, length >= 1 else { return GeneratedLabels(labels: [], costs: []) }

    // Exact admissible lower bound h[last * length + rem] for the minimum
    // remaining cost of `rem` characters starting from `last` (trigram costs >= 0).
    var h = [Int](repeating: 0, count: k * length)
    if length > 1 {
      for rem in 1..<length {
        for a in 0..<k {
          var best = Int.max
          let rowOffset = a * k
          for b in 0..<k {
            let step =
              table.singleCosts[b] + table.transitions[rowOffset + b]
              + h[b * length + (rem - 1)]
            if step < best { best = step }
          }
          h[a * length + rem] = best
        }
      }
    }

    var heap = MinHeap<SearchNode>()
    heap.reserveCapacity(min(count * k, 4096))
    let rootTrie = trie != nil ? 0 : -1

    for i in 0..<k {
      var nextTrie = -1
      if let trie {
        nextTrie = trie.child(of: rootTrie, key: i)
        if nextTrie >= 0 {
          if length == 1 {
            if trie.isBlockedLeaf(nextTrie) { continue }
          } else {
            if trie.isTerminal(nextTrie) { continue }
          }
        }
      }
      let g = table.singleCosts[i] + (prefixIndex >= 0 ? table.transition(prefixIndex, i) : 0)
      let f = g + h[i * length + (length - 1)]
      heap.push(
        SearchNode(
          f: f, g: g, seq: PackedSeq().appending(i, at: 0), depth: 1, trieNode: nextTrie))
    }

    var labels: [String] = []
    var costs: [Int] = []
    labels.reserveCapacity(count)
    costs.reserveCapacity(count)

    while labels.count < count, let node = heap.pop() {
      if node.depth == length {
        labels.append(node.seq.string(chars: table.chars, depth: length))
        costs.append(node.g)
        continue
      }
      let nextDepth = node.depth + 1
      let rem = length - nextDepth
      let last = node.seq.index(at: node.depth - 1)
      let prev: Int
      if node.depth >= 2 {
        prev = node.seq.index(at: node.depth - 2)
      } else {
        prev = prefixIndex
      }
      let rowOffset = last * k
      for nxt in 0..<k {
        var nextTrie = -1
        if let trie, node.trieNode >= 0 {
          nextTrie = trie.child(of: node.trieNode, key: nxt)
          if nextTrie >= 0 {
            if nextDepth == length {
              if trie.isBlockedLeaf(nextTrie) { continue }
            } else {
              if trie.isTerminal(nextTrie) { continue }
            }
          }
        }
        var ng = node.g + table.singleCosts[nxt] + table.transitions[rowOffset + nxt]
        if prev >= 0 {
          ng += table.trigramCost(prev, last, nxt)
        }
        let nf = ng + h[nxt * length + rem]
        heap.push(
          SearchNode(
            f: nf,
            g: ng,
            seq: node.seq.appending(nxt, at: node.depth),
            depth: nextDepth,
            trieNode: nextTrie))
      }
    }

    return GeneratedLabels(labels: labels, costs: costs)
  }

  // MARK: - Regime 4: Smooth Multi-Depth Tree (d and d+1)

  private struct DepthLeaf: Comparable {
    let cost: Int
    let seq: PackedSeq

    static func < (lhs: DepthLeaf, rhs: DepthLeaf) -> Bool {
      if lhs.cost != rhs.cost { return lhs.cost < rhs.cost }
      return lhs.seq < rhs.seq
    }
  }

  private static func smoothMultiDepthTree(
    count: Int,
    baseDepth d: Int,
    table: TransitionTable,
    prefixIndex: Int
  ) -> GeneratedLabels {
    let k = table.k
    // Guaranteed k^d < count because `d = ceilLog_k(count) - 1`.
    var totalD = 1
    for _ in 0..<d { totalD *= k }

    var baseLeaves: [DepthLeaf] = []
    baseLeaves.reserveCapacity(totalD)
    var digits = [Int](repeating: 0, count: d)
    for n in 0..<totalD {
      var val = n
      for pos in (0..<d).reversed() {
        digits[pos] = val % k
        val /= k
      }
      var seq = PackedSeq()
      var cost = 0
      for pos in 0..<d {
        let cur = digits[pos]
        seq = seq.appending(cur, at: pos)
        cost += table.singleCosts[cur]
        if pos == 0 {
          if prefixIndex >= 0 { cost += table.transition(prefixIndex, cur) }
        } else {
          cost += table.transition(digits[pos - 1], cur)
          let prev = pos >= 2 ? digits[pos - 2] : prefixIndex
          if prev >= 0 {
            cost += table.trigramCost(prev, digits[pos - 1], cur)
          }
        }
      }
      baseLeaves.append(DepthLeaf(cost: cost, seq: seq))
    }
    baseLeaves.sort()

    // Expand the minimum number of highest-cost depth-d leaves into depth-(d+1).
    let neededExpansions = min(totalD, max(1, (count - totalD + (k - 2)) / (k - 1)))
    let keptCount = totalD - neededExpansions

    var deeper: [DepthLeaf] = []
    deeper.reserveCapacity(neededExpansions * k)
    for i in keptCount..<totalD {
      let parent = baseLeaves[i]
      let last = parent.seq.index(at: d - 1)
      let prev = d >= 2 ? parent.seq.index(at: d - 2) : prefixIndex
      let rowOffset = last * k
      for nxt in 0..<k {
        var childCost = parent.cost + table.singleCosts[nxt] + table.transitions[rowOffset + nxt]
        if prev >= 0 {
          childCost += table.trigramCost(prev, last, nxt)
        }
        deeper.append(DepthLeaf(cost: childCost, seq: parent.seq.appending(nxt, at: d)))
      }
    }
    deeper.sort()

    var labels: [String] = []
    var costs: [Int] = []
    labels.reserveCapacity(count)
    costs.reserveCapacity(count)
    for i in 0..<keptCount {
      labels.append(baseLeaves[i].seq.string(chars: table.chars, depth: d))
      costs.append(baseLeaves[i].cost)
    }
    let deeperNeeded = count - keptCount
    for i in 0..<min(deeperNeeded, deeper.count) {
      labels.append(deeper[i].seq.string(chars: table.chars, depth: d + 1))
      costs.append(deeper[i].cost)
    }
    return GeneratedLabels(labels: labels, costs: costs)
  }

  private static func ceilLog(_ count: Int, base k: Int) -> Int {
    guard count > 1, k >= 2 else { return 1 }
    var length = 1
    var capacity = k
    while capacity < count {
      length += 1
      let (next, overflow) = capacity.multipliedReportingOverflow(by: k)
      if overflow { return length }
      capacity = next
    }
    return length
  }

  // MARK: - Compact Prefix Trie (for assignAppending)

  private struct PrefixTrie {
    private struct Node {
      var isTerminal = false
      var hasDescendant = false
      var childrenStart = -1
    }

    private let alphabetSize: Int
    private var nodes: [Node] = [Node()]
    private var childPool: [Int] = []

    init(alphabetSize: Int) {
      self.alphabetSize = alphabetSize
    }

    mutating func insert(_ indices: [Int]) {
      var current = 0
      for (pos, key) in indices.enumerated() {
        if pos < indices.count {
          nodes[current].hasDescendant = true
        }
        if nodes[current].childrenStart < 0 {
          nodes[current].childrenStart = childPool.count
          childPool.append(contentsOf: repeatElement(-1, count: alphabetSize))
        }
        let slot = nodes[current].childrenStart + key
        if childPool[slot] < 0 {
          childPool[slot] = nodes.count
          nodes.append(Node())
        }
        current = childPool[slot]
      }
      nodes[current].isTerminal = true
    }

    @inline(__always)
    func child(of node: Int, key: Int) -> Int {
      let start = nodes[node].childrenStart
      guard start >= 0 else { return -1 }
      return childPool[start + key]
    }

    @inline(__always)
    func isTerminal(_ node: Int) -> Bool {
      nodes[node].isTerminal
    }

    @inline(__always)
    func isBlockedLeaf(_ node: Int) -> Bool {
      nodes[node].isTerminal || nodes[node].hasDescendant
    }
  }

  // MARK: - Spatial Dispersion Anti-Confusion Pass

  private struct LabelMeta {
    let len: Int
    let first: Character
    let second: Character
    let last: Character

    init(_ label: String) {
      let count = label.count
      self.len = count
      if let f = label.first {
        self.first = f
        let secondIdx = label.index(after: label.startIndex)
        self.second = secondIdx < label.endIndex ? label[secondIdx] : f
        self.last = label.last ?? f
      } else {
        self.first = " "
        self.second = " "
        self.last = " "
      }
    }
  }

  private struct PlacedHint {
    let cx: CGFloat
    let cy: CGFloat
    let meta: LabelMeta
  }

  private struct GridCell: Hashable {
    let x: Int
    let y: Int
  }

  private struct SpatialGrid {
    static let cellSize: CGFloat = 128
    static let radiusSq: CGFloat = 120 * 120

    private var buckets: [GridCell: [PlacedHint]] = [:]

    private static func cell(cx: CGFloat, cy: CGFloat) -> GridCell {
      GridCell(
        x: Int(floor(cx / cellSize)),
        y: Int(floor(cy / cellSize)))
    }

    mutating func insert(_ hint: PlacedHint) {
      buckets[Self.cell(cx: hint.cx, cy: hint.cy), default: []].append(hint)
    }

    func collectNeighbors(cx: CGFloat, cy: CGFloat, into out: inout [LabelMeta]) {
      out.removeAll(keepingCapacity: true)
      let base = Self.cell(cx: cx, cy: cy)
      for dx in -1...1 {
        for dy in -1...1 {
          guard let bucket = buckets[GridCell(x: base.x + dx, y: base.y + dy)] else { continue }
          for item in bucket {
            let rx = item.cx - cx
            let ry = item.cy - cy
            if rx * rx + ry * ry <= Self.radiusSq {
              out.append(item.meta)
            }
          }
        }
      }
    }
  }

  private static func hasDistinctSpatialFrames(_ targets: [JumpTarget]) -> Bool {
    guard targets.count >= 2 else { return false }
    let first = targets[0].frame
    var anyNonZero = first != .zero
    let refX = first.midX
    let refY = first.midY
    guard refX.isFinite, refY.isFinite else { return false }
    var anyDistinct = false
    for i in 1..<targets.count {
      let rect = targets[i].frame
      if rect != .zero { anyNonZero = true }
      let mx = rect.midX
      let my = rect.midY
      if mx.isFinite, my.isFinite, abs(mx - refX) > 0.001 || abs(my - refY) > 0.001 {
        anyDistinct = true
      }
      if anyNonZero && anyDistinct { return true }
    }
    return false
  }

  private static func disperseLabels(
    orderIndices: [Int],
    labels: [String],
    costs: [Int],
    targets: [JumpTarget],
    isZones: Bool,
    grid: inout SpatialGrid,
    aligned: inout [String]
  ) {
    let n = min(orderIndices.count, labels.count)
    guard n > 0 else { return }
    var pool = labels
    var poolCosts = costs
    var poolMeta = labels.map(LabelMeta.init)
    var neighbors: [LabelMeta] = []
    neighbors.reserveCapacity(16)

    let window = 10
    let maxDeltaCost = 35

    for pos in 0..<n {
      let targetIdx = orderIndices[pos]
      let frame = targets[targetIdx].frame
      let cx = frame.midX
      let cy = frame.midY
      let finitePos = cx.isFinite && cy.isFinite
      if finitePos {
        grid.collectNeighbors(cx: cx, cy: cy, into: &neighbors)
      } else {
        neighbors.removeAll(keepingCapacity: true)
      }

      var best = pos
      if !neighbors.isEmpty {
        let baseCost = poolCosts[pos]
        let baseLen = poolMeta[pos].len
        let limit = min(pos + window, pool.count)
        var bestTotal = Int.max
        for cand in pos..<limit {
          let meta = poolMeta[cand]
          if meta.len != baseLen { break }
          let deltaCost = poolCosts[cand] - baseCost
          if deltaCost > maxDeltaCost { break }
          let total = deltaCost + confusionPenalty(meta, against: neighbors, isZones: isZones)
          if total < bestTotal {
            bestTotal = total
            best = cand
            if bestTotal == 0 { break }
          }
        }
      }

      if best > pos {
        let chosenLabel = pool[best]
        let chosenCost = poolCosts[best]
        let chosenMeta = poolMeta[best]
        for shift in stride(from: best, to: pos, by: -1) {
          pool[shift] = pool[shift - 1]
          poolCosts[shift] = poolCosts[shift - 1]
          poolMeta[shift] = poolMeta[shift - 1]
        }
        pool[pos] = chosenLabel
        poolCosts[pos] = chosenCost
        poolMeta[pos] = chosenMeta
      }

      aligned[targetIdx] = pool[pos]
      if finitePos {
        grid.insert(PlacedHint(cx: cx, cy: cy, meta: poolMeta[pos]))
      }
    }
  }

  @inline(__always)
  private static func confusionPenalty(
    _ candidate: LabelMeta, against neighbors: [LabelMeta], isZones: Bool
  ) -> Int {
    var penalty = 0
    for neighbor in neighbors {
      if candidate.len == 2 && neighbor.len == 2
        && candidate.first == neighbor.last && candidate.last == neighbor.first
        && candidate.first != candidate.last
      {
        penalty += 120
      } else if isZones && candidate.len == 3 && neighbor.len == 3
        && candidate.first == neighbor.first
        && candidate.second == neighbor.last && candidate.last == neighbor.second
        && candidate.second != candidate.last
      {
        penalty += 120
      }
      if isZones {
        if candidate.len >= 2 && neighbor.len >= 2 && candidate.second == neighbor.second {
          penalty += 80
        }
      } else if candidate.first == neighbor.first {
        penalty += 80
      }
      if candidate.len >= 2 && neighbor.len >= 2 && candidate.last == neighbor.last {
        penalty += 25
      }
    }
    return penalty
  }

  // MARK: - Flat K×K Transition Table & Ergonomic Cost Model

  private struct TransitionTable: Sendable {
    let k: Int
    let chars: [Character]
    let charIndex: [Character: Int]
    let efforts: [Int]
    let singleCosts: [Int]
    let transitions: [Int]
    let handByIndex: [UInt8]
    let fingerByIndex: [Int]
    let rowByIndex: [Int]
    let sortedChildren: [[TreeLeaf]]

    init(alphabet: HintAlphabet) {
      let chars = alphabet.chars
      let k = chars.count
      self.k = k
      self.chars = chars

      var charIndex = [Character: Int](minimumCapacity: k)
      for (i, ch) in chars.enumerated() {
        charIndex[ch] = i
      }
      self.charIndex = charIndex

      var geoms = [Alphabet.KeyGeometry?](repeating: nil, count: k)
      var efforts = [Int](repeating: 100, count: k)
      var handByIndex = [UInt8](repeating: 2, count: k)
      var fingerByIndex = [Int](repeating: -1, count: k)
      var rowByIndex = [Int](repeating: -1, count: k)

      let hasGeometry = !alphabet.keyGeometry.isEmpty
      let hasHands = !alphabet.leftHand.isEmpty
      let hasRows = !alphabet.keyRows.isEmpty

      var maxScore = Int.min
      var minScore = Int.max
      if !alphabet.keyScores.isEmpty {
        for ch in chars {
          if let s = alphabet.keyScores[ch] {
            if s > maxScore { maxScore = s }
            if s < minScore { minScore = s }
          }
        }
      }
      let scoreSpan = maxScore >= minScore ? (maxScore - minScore) : 0

      for (i, ch) in chars.enumerated() {
        if let g = alphabet.keyGeometry[ch] {
          geoms[i] = g
          efforts[i] = g.effort
          handByIndex[i] = g.hand == .left ? 0 : 1
          fingerByIndex[i] = g.finger
          rowByIndex[i] = g.row
        } else {
          if !hasGeometry && !hasHands && !hasRows {
            if alphabet.keyScores.isEmpty {
              efforts[i] = 100 + i * 10
            } else {
              let delta = maxScore - (alphabet.keyScores[ch] ?? minScore)
              efforts[i] = scoreSpan <= 30 ? (100 + delta * 10) : (100 + delta)
            }
          } else {
            if alphabet.keyScores.isEmpty {
              efforts[i] = 100 + i * 10
            } else {
              efforts[i] = 100 + (maxScore - (alphabet.keyScores[ch] ?? minScore))
            }
            if hasHands {
              handByIndex[i] = alphabet.leftHand.contains(ch) ? 0 : 1
            }
            if let r = alphabet.keyRows[ch] {
              rowByIndex[i] = r
            }
          }
        }
      }

      self.efforts = efforts
      self.handByIndex = handByIndex
      self.fingerByIndex = fingerByIndex
      self.rowByIndex = rowByIndex

      var singleCosts = [Int](repeating: 0, count: k)
      for i in 0..<k {
        singleCosts[i] = HintAssigner.strokeOverhead + efforts[i]
      }
      self.singleCosts = singleCosts

      var transitions = [Int](repeating: 0, count: k * k)
      for i in 0..<k {
        let rowOffset = i * k
        for j in 0..<k {
          if let ga = geoms[i], let gb = geoms[j] {
            transitions[rowOffset + j] = Self.geometricTransition(i: i, j: j, a: ga, b: gb)
          } else if hasHands {
            transitions[rowOffset + j] = Self.syntheticHandTransition(
              i: i, j: j,
              handA: handByIndex[i], handB: handByIndex[j],
              rowA: rowByIndex[i], rowB: rowByIndex[j])
          } else {
            transitions[rowOffset + j] = 0
          }
        }
      }
      self.transitions = transitions

      var sortedChildren: [[TreeLeaf]] = []
      sortedChildren.reserveCapacity(k)
      for i in 0..<k {
        var row: [TreeLeaf] = []
        row.reserveCapacity(k)
        let rowOffset = i * k
        let sFirst = singleCosts[i]
        for j in 0..<k {
          let cost = sFirst + singleCosts[j] + transitions[rowOffset + j]
          row.append(TreeLeaf(cost: cost, len: 2, first: UInt16(i), second: UInt16(j)))
        }
        row.sort(by: TreeLeaf.comesBefore)
        sortedChildren.append(row)
      }
      self.sortedChildren = sortedChildren
    }

    @inline(__always)
    func transition(_ a: Int, _ b: Int) -> Int {
      transitions[a * k + b]
    }

    @inline(__always)
    func trigramCost(_ a: Int, _ b: Int, _ c: Int) -> Int {
      let fa = fingerByIndex[a]
      let fb = fingerByIndex[b]
      let fc = fingerByIndex[c]
      guard fa >= 0, fb >= 0, fc >= 0 else { return 0 }
      var penalty = 0
      let ha = handByIndex[a]
      if ha == handByIndex[b] && ha == handByIndex[c] {
        let d1 = fb - fa
        let d2 = fc - fb
        if d1 * d2 < 0 {
          let usesIndex = (fa == 3 || fa == 4 || fb == 3 || fb == 4 || fc == 3 || fc == 4)
          penalty += usesIndex ? 110 : 160
        }
      }
      if fa == fc {
        let dr = abs(rowByIndex[a] - rowByIndex[c])
        penalty += 65 * (1 + dr)
      }
      return penalty
    }

    private static func geometricTransition(
      i: Int, j: Int, a: Alphabet.KeyGeometry, b: Alphabet.KeyGeometry
    ) -> Int {
      // Opposite hands: fast alternation with zero cross-hand row-distance penalty.
      if a.hand != b.hand { return -35 }
      // Same key double tap.
      if i == j { return 120 }

      let dr = abs(a.row - b.row)
      let dc = abs(a.column - b.column)
      // Same-finger bigram (SFB).
      if a.finger == b.finger {
        return 180 + 110 * dr + 50 * dc
      }

      let fd = abs(a.finger - b.finger)
      // Full scissor (2+ rows apart on same hand).
      if dr >= 2 {
        switch fd {
        case 1: return 260
        case 2: return 170
        default: return 120
        }
      }

      // Lateral stretch bigram (LSB) involving an inner index column.
      if a.isInnerColumn || b.isInnerColumn {
        if fd == 1 { return 95 + (dr >= 1 ? 40 : 0) }
        if fd == 2 { return 30 }
        return dr == 0 ? 15 : 30
      }

      // Same-row roll (non-inner).
      if dr == 0 {
        let inward =
          (a.hand == .left && b.finger > a.finger)
          || (a.hand == .right && b.finger < a.finger)
        if a.row == 2 {
          return inward ? (fd == 1 ? -25 : -15) : (fd == 1 ? 5 : 15)
        }
        return inward ? (fd == 1 ? -15 : -5) : (fd == 1 ? 15 : 25)
      }

      // Half scissor (same hand, dr == 1, non-inner).
      let lowF = min(a.finger, b.finger)
      let highF = max(a.finger, b.finger)
      if (lowF == 0 && highF == 1) || (lowF == 6 && highF == 7) {
        return 130
      }
      let topFinger = a.row < b.row ? a.finger : b.finger
      let bottomFinger = a.row < b.row ? b.finger : a.finger
      let topRank = fingerLengthRank(topFinger)
      let bottomRank = fingerLengthRank(bottomFinger)
      if fd == 1 {
        return topRank > bottomRank ? 20 : 95
      }
      if topRank == 2 && bottomRank == 0 {
        return 20
      }
      return 30
    }

    @inline(__always)
    private static func fingerLengthRank(_ finger: Int) -> Int {
      switch finger {
      case 0, 7: return 0  // pinky
      case 1, 6: return 1  // ring
      case 3, 4: return 2  // index
      case 2, 5: return 3  // middle
      default: return 0
      }
    }

    private static func syntheticHandTransition(
      i: Int, j: Int, handA: UInt8, handB: UInt8, rowA: Int, rowB: Int
    ) -> Int {
      if i == j { return 120 }
      if handA != handB { return -35 }
      var penalty = 95
      if rowA >= 0 && rowB >= 0 {
        penalty += 80 * abs(rowA - rowB)
      }
      return penalty
    }
  }

  // MARK: - Fingerprint & Bounded LRU Caches

  /// Zero-allocation 128-bit fingerprint of the alphabet order and full
  /// physical key geometry (or fallback hand/score/row tables).
  private struct AlphabetFingerprint: Hashable, Sendable {
    let lo: UInt64
    let hi: UInt64
    let alphabetCount: Int

    init(_ alphabet: HintAlphabet) {
      var h1: UInt64 = 0xcbf2_9ce4_8422_2325
      var h2: UInt64 = 0x9e37_79b9_7f4a_7c15
      @inline(__always)
      func mix(_ value: UInt64) {
        h1 ^= value
        h1 &*= 0x0100_0000_01b3
        h2 = (h2 ^ (value &+ 0x9e37_79b9_7f4a_7c15)) &* 0xbf58_476d_1ce4_e5b9
        h2 ^= h2 >> 31
      }
      mix(UInt64(alphabet.chars.count))
      for ch in alphabet.chars {
        for scalar in ch.unicodeScalars {
          mix(UInt64(scalar.value))
        }
        mix(0xFF)
        if let g = alphabet.keyGeometry[ch] {
          mix(1)
          mix(UInt64(bitPattern: Int64(g.row)))
          mix(UInt64(bitPattern: Int64(g.column)))
          mix(UInt64(g.hand.rawValue))
          mix(UInt64(bitPattern: Int64(g.finger)))
          mix(g.isInnerColumn ? 1 : 0)
          mix(UInt64(bitPattern: Int64(g.effort)))
        } else {
          mix(0)
          mix(alphabet.leftHand.contains(ch) ? 1 : 0)
          mix(UInt64(bitPattern: Int64(alphabet.keyScores[ch] ?? Int.min)))
          mix(UInt64(bitPattern: Int64(alphabet.keyRows[ch] ?? -1)))
          mix(UInt64(bitPattern: Int64(alphabet.keyColumns[ch] ?? -1)))
        }
      }
      self.lo = h1
      self.hi = h2
      self.alphabetCount = alphabet.chars.count
    }
  }

  /// Fixed-capacity single-writer LRU.
  private struct LRU<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    let capacity: Int
    private var dict: [Key: Value] = [:]
    private var order: [Key] = []

    init(capacity: Int) { self.capacity = max(1, capacity) }

    mutating func value(for key: Key) -> Value? {
      guard let value = dict[key] else { return nil }
      if let idx = order.firstIndex(of: key) {
        order.remove(at: idx)
        order.append(key)
      }
      return value
    }

    mutating func set(_ key: Key, value: Value) {
      if dict[key] != nil {
        if let idx = order.firstIndex(of: key) { order.remove(at: idx) }
      } else if order.count >= capacity, let oldest = order.first {
        order.removeFirst()
        dict.removeValue(forKey: oldest)
      }
      dict[key] = value
      order.append(key)
    }
  }

  private struct CacheState: Sendable {
    var tableCache = LRU<AlphabetFingerprint, TransitionTable>(capacity: 8)
    var labelsCache = LRU<LabelsKey, GeneratedLabels>(capacity: 64)
  }

  private static let caches = OSAllocatedUnfairLock(initialState: CacheState())
}

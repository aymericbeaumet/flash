import CoreGraphics

extension CGRect {
  /// Boundary-inclusive point containment.
  ///
  /// `CGRect.contains` treats the max-X and max-Y edges as *outside* (a
  /// half-open interval). That rejects an element whose center lands exactly
  /// on the viewport's right or bottom edge — the classic case being a link
  /// that straddles the top/bottom fold so its center sits precisely on the
  /// boundary. Vimium keeps such elements (its visible-center test is `>=`
  /// and `<=` on all four sides), so Flash must use the same closed-interval
  /// test or it reports a spurious "missed hint" for every edge-straddling
  /// control.
  public func containsInclusive(_ point: CGPoint) -> Bool {
    guard !isNull else { return false }
    return point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
  }
}

public struct TargetCandidate {
  public let target: JumpTarget
  public let priority: Int
  public let providerOrder: Int
  public let ordinal: Int

  public init(
    target: JumpTarget,
    priority: Int,
    providerOrder: Int,
    ordinal: Int
  ) {
    self.target = target
    self.priority = priority
    self.providerOrder = providerOrder
    self.ordinal = ordinal
  }
}

public struct TargetFinalizerResult {
  public let targets: [JumpTarget]
  public let rawCount: Int
  public let visibleCount: Int
  public let dedupedCount: Int

  public init(targets: [JumpTarget], rawCount: Int, visibleCount: Int, dedupedCount: Int) {
    self.targets = targets
    self.rawCount = rawCount
    self.visibleCount = visibleCount
    self.dedupedCount = dedupedCount
  }
}

public enum TargetFinalizer {
  public static func finalize(
    _ candidates: [TargetCandidate],
    visibleRegions: [CGRect]
  ) -> [JumpTarget] {
    finalizeWithStats(candidates, visibleRegions: visibleRegions).targets
  }

  public static func finalizeWithStats(
    _ candidates: [TargetCandidate],
    visibleRegions: [CGRect]
  ) -> TargetFinalizerResult {
    let visible: [TargetCandidate] = candidates.compactMap { candidate in
      guard let clipped = clipToVisibleRegions(candidate.target, in: visibleRegions) else {
        return nil
      }
      return TargetCandidate(
        target: clipped,
        priority: candidate.priority,
        providerOrder: candidate.providerOrder,
        ordinal: candidate.ordinal)
    }

    var dedup = SpatialDedup()
    var kept: [JumpTarget] = []
    kept.reserveCapacity(visible.count)
    // Decorate once: the comparator runs O(n log n) times and must not
    // re-derive role tests, areas and logarithms per comparison.
    var decorated = visible.map { DedupKey($0) }
    decorated.sort { lhs, rhs in
      // Five-tier semantic ranking before area: a typing surface beats an
      // explicit control, which beats AXImage, AXCell/AXRow, and generic
      // containers over the same area.
      if lhs.semanticTier != rhs.semanticTier { return lhs.semanticTier < rhs.semanticTier }
      if lhs.area != rhs.area { return lhs.area < rhs.area }
      if !lhs.area.isFinite, lhs.logArea != rhs.logArea { return lhs.logArea < rhs.logArea }
      if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
      if lhs.providerOrder != rhs.providerOrder { return lhs.providerOrder < rhs.providerOrder }
      if lhs.ordinal != rhs.ordinal { return lhs.ordinal < rhs.ordinal }
      return verticalOrder(lhs.target, rhs.target)
    }
    for key in decorated {
      let entry = SpatialDedup.Entry(
        frame: key.target.frame,
        semanticTier: key.semanticTier,
        role: key.target.role,
        label: key.target.accessibilityLabel,
        url: key.target.url)
      guard !dedup.contains(entry) else { continue }
      dedup.insert(entry)
      kept.append(key.target)
    }

    let targets = visualRows(kept)
    return TargetFinalizerResult(
      targets: targets,
      rawCount: candidates.count,
      visibleCount: visible.count,
      dedupedCount: targets.count)
  }

  /// A candidate with its dedup ordering keys computed once.
  private struct DedupKey {
    let target: JumpTarget
    let semanticTier: Int
    let area: CGFloat
    let logArea: CGFloat
    let priority: Int
    let providerOrder: Int
    let ordinal: Int

    init(_ candidate: TargetCandidate) {
      target = candidate.target
      semanticTier = candidate.target.semanticTier
      area = TargetFinalizer.area(candidate.target.frame)
      logArea = area.isFinite ? 0 : TargetFinalizer.logArea(candidate.target.frame)
      priority = candidate.priority
      providerOrder = candidate.providerOrder
      ordinal = candidate.ordinal
    }
  }

  public static func isVisible(_ target: JumpTarget, in regions: [CGRect]) -> Bool {
    clipToVisibleRegions(target, in: regions) != nil
  }

  /// Pure visibility / occlusion check shared by `clipToVisibleRegions` and
  /// pre-Tier-2 occlusion pruning in `AccessibilityProvider`. Every returned
  /// fragment lies strictly inside `regions` (at most a 4 pt outer-edge
  /// tolerance for `isWindowChrome`, still returning the clipped fragment
  /// inside `regions` so targets never punch through occluders, the status
  /// bar, or screen edges). Returns nil when fully occluded.
  public static func visibleFragment(
    frame: CGRect,
    visibleFrame vis: CGRect,
    isWindowChrome: Bool,
    isTextInput: Bool,
    in regions: [CGRect]
  ) -> CGRect? {
    guard !regions.isEmpty else { return nil }
    guard frame.width > 0, frame.height > 0,
      frame.minX.isFinite, frame.minY.isFinite, frame.maxX.isFinite, frame.maxY.isFinite,
      vis.width > 0, vis.height > 0,
      vis.minX.isFinite, vis.minY.isFinite, vis.maxX.isFinite, vis.maxY.isFinite
    else { return nil }

    let minSide: CGFloat = (vis.width >= 3 && vis.height >= 3) ? 3 : 0
    let frameCenter = CGPoint(x: frame.midX, y: frame.midY)

    var centerFragment: CGRect?
    var largestFragment: CGRect?
    var largestArea: CGFloat = -1

    for region in regions {
      guard !region.isNull, !region.isEmpty else { continue }
      let inter = vis.intersection(region)
      guard !inter.isNull, inter.width > 0, inter.height > 0 else { continue }
      if minSide > 0, inter.width < minSide || inter.height < minSide { continue }
      if centerFragment == nil, inter.containsInclusive(frameCenter) {
        centerFragment = inter
      }
      let interArea = inter.width * inter.height
      if interArea > largestArea
        || (interArea == largestArea
          && largestFragment.map({ (inter.minX, inter.minY) < ($0.minX, $0.minY) }) == true)
      {
        largestArea = interArea
        largestFragment = inter
      }
    }

    if let centerFragment {
      return centerFragment
    }
    guard let largest = largestFragment else { return nil }
    // Allow at most 4 pt rounding tolerance on an unoccluded outer window edge
    // for window-chrome controls, returning the strictly clipped fragment.
    if isWindowChrome,
      largest.insetBy(dx: -4, dy: -4).containsInclusive(frameCenter)
    {
      return largest
    }
    let frameArea = frame.width * frame.height
    if isTextInput {
      let minArea: CGFloat = frameArea.isFinite ? min(frameArea * 0.15, 224) : 224
      guard largest.width >= 16, largest.height >= 14, largestArea >= minArea else {
        return nil
      }
      return largest
    }
    let isLarge = frame.height > 80 || frame.width > 200
    let minArea: CGFloat = frameArea.isFinite ? min(frameArea * 0.15, 1200) : 1200
    guard isLarge,
      largest.width >= 20,
      largest.height >= 16,
      largestArea >= minArea
    else { return nil }
    return largest
  }

  /// Clip `target` against the window's unoccluded `regions`.
  ///
  /// Accepts a target when:
  /// - a visible fragment contains `target.frame.center`, OR
  /// - `target.isWindowChrome` intersects `regions` with its center within
  ///   4 pt of that visible fragment (returning the strictly clipped fragment), OR
  /// - `target.isTextInput` has an unoccluded fragment of at least `16×14` pt, OR
  /// - `target` is a large control (`height > 80 || width > 200`) whose largest
  ///   unoccluded fragment is at least `20×16` pt and
  ///   `min(frameArea * 0.15, 1200)` sq pt.
  ///
  /// Updates `visibleFrame` to the fragment containing `frame.center` (else
  /// the largest fragment) and clips `anchorRect` to that fragment (clearing
  /// it when occluded), while keeping raw `target.frame` untouched.
  public static func clipToVisibleRegions(
    _ target: JumpTarget, in regions: [CGRect]
  ) -> JumpTarget? {
    let frame = target.frame
    let vis = target.effectiveVisibleFrame
    guard
      let chosenFragment = visibleFragment(
        frame: frame,
        visibleFrame: vis,
        isWindowChrome: target.isWindowChrome,
        isTextInput: target.isTextInput,
        in: regions)
    else { return nil }

    let newVisibleFrame: CGRect? = chosenFragment == frame ? nil : chosenFragment
    let newAnchorRect: CGRect?
    if let anchor = target.anchorRect {
      let clippedAnchor = anchor.intersection(chosenFragment)
      if !clippedAnchor.isNull, clippedAnchor.width >= 3, clippedAnchor.height >= 3 {
        newAnchorRect = clippedAnchor
      } else {
        newAnchorRect = nil
      }
    } else {
      newAnchorRect = nil
    }

    if newVisibleFrame == target.visibleFrame && newAnchorRect == target.anchorRect {
      return target
    }
    return target.withVisibleGeometry(newVisibleFrame, anchorRect: newAnchorRect)
  }

  private static func area(_ rect: CGRect) -> CGFloat {
    max(0, rect.width) * max(0, rect.height)
  }

  fileprivate static func logArea(_ rect: CGRect) -> CGFloat {
    log(rect.width) + log(rect.height)
  }

  private static func visualRows(_ targets: [JumpTarget]) -> [JumpTarget] {
    let ordered = targets.sorted(by: verticalOrder)
    var result: [JumpTarget] = []
    result.reserveCapacity(ordered.count)
    var start = 0
    while start < ordered.count {
      let top = ordered[start].frame.maxY
      var end = start + 1
      // Anchor each row to its highest target. Pairwise tolerance in a sort
      // comparator is nontransitive when three targets straddle two rows.
      while end < ordered.count, top - ordered[end].frame.maxY <= 8 { end += 1 }
      result.append(contentsOf: ordered[start..<end].sorted(by: horizontalOrder))
      start = end
    }
    return result
  }

  private static func verticalOrder(_ lhs: JumpTarget, _ rhs: JumpTarget) -> Bool {
    if lhs.frame.maxY != rhs.frame.maxY { return lhs.frame.maxY > rhs.frame.maxY }
    return horizontalOrder(lhs, rhs)
  }

  private static func horizontalOrder(_ lhs: JumpTarget, _ rhs: JumpTarget) -> Bool {
    if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
    if lhs.frame.minY != rhs.frame.minY { return lhs.frame.minY > rhs.frame.minY }
    if lhs.frame.width != rhs.frame.width { return lhs.frame.width < rhs.frame.width }
    if lhs.frame.height != rhs.frame.height { return lhs.frame.height < rhs.frame.height }
    if lhs.id != rhs.id { return lhs.id < rhs.id }
    if lhs.pid != rhs.pid { return (lhs.pid ?? .min) < (rhs.pid ?? .min) }
    return lhs.providerID < rhs.providerID
  }
}

/// Spatial-hash dedup keyed on a 256-pixel grid. For N=1500 targets, a
/// pairwise scan is O(N^2). Bucketing keeps this close to O(N) because
/// each target only compares against nearby rectangles.
private struct SpatialDedup {
  struct Entry {
    let frame: CGRect
    let semanticTier: Int
    let role: String?
    let label: String?
    let url: String?
  }

  private static let cellSize: CGFloat = 256
  private var buckets: [Int64: [Entry]] = [:]
  private var allEntries: [Entry] = []
  private var oversizedEntries: [Entry] = []

  private static func key(_ x: Int, _ y: Int) -> Int64 {
    (Int64(x) << 32) | (Int64(y) & 0xffff_ffff)
  }

  private func bucketRange(_ rect: CGRect) -> (xMin: Int, xMax: Int, yMin: Int, yMax: Int)? {
    let left = (rect.minX / Self.cellSize).rounded(.down)
    let right = (rect.maxX / Self.cellSize).rounded(.down)
    let bottom = (rect.minY / Self.cellSize).rounded(.down)
    let top = (rect.maxY / Self.cellSize).rounded(.down)
    // Untrusted geometry must not trap integer conversion or allocate a grid
    // proportional to its area. Exceptional frames use bounded linear lookup.
    guard (right - left + 1) * (top - bottom + 1) <= 256,
      let xMin = Int(exactly: left), let xMax = Int(exactly: right),
      let yMin = Int(exactly: bottom), let yMax = Int(exactly: top)
    else { return nil }
    return (xMin, xMax, yMin, yMax)
  }

  func contains(_ candidate: Entry) -> Bool {
    guard let r = bucketRange(candidate.frame) else {
      return allEntries.contains { duplicates(kept: $0, candidate: candidate) }
    }
    if oversizedEntries.contains(where: { duplicates(kept: $0, candidate: candidate) }) {
      return true
    }
    for x in r.xMin...r.xMax {
      for y in r.yMin...r.yMax {
        guard let bucket = buckets[Self.key(x, y)] else { continue }
        for other in bucket where duplicates(kept: other, candidate: candidate) { return true }
      }
    }
    return false
  }

  mutating func insert(_ entry: Entry) {
    allEntries.append(entry)
    guard let r = bucketRange(entry.frame) else {
      oversizedEntries.append(entry)
      return
    }
    for x in r.xMin...r.xMax {
      for y in r.yMin...r.yMax {
        buckets[Self.key(x, y), default: []].append(entry)
      }
    }
  }

  /// Whether `candidate` (`B`, sorted at or after `kept` `A` in semantic-tier
  /// then area order) is a redundant duplicate of `kept`.
  ///
  /// Two rules apply:
  /// 1. Standard substantial overlap (`containment > 0.6 && sizeRatio > 0.5`),
  ///    protecting distinct semantic controls (both `tier <= 1`) that carry
  ///    distinct URLs, distinct labels with `iou < 0.80`, or an Electron
  ///    `<select>` pair (`AXPopUpButton` + `AXMenuItem`).
  /// 2. Padded generic-wrapper collapse (`B.semanticTier == 4 && A.semanticTier <= 1`):
  ///    collapses a padded container (`AXGroup`/`AXListItem`/UIKit `AXStaticText`)
  ///    into the semantic control it tightly wraps (`interArea / area(A) > 0.85`
  ///    and within 32×24 pt padding, or matching non-empty label within 2.2×
  ///    height), while preserving large cards that own independent clickable area.
  private func duplicates(kept a: Entry, candidate b: Entry) -> Bool {
    let inter = a.frame.intersection(b.frame)
    if inter.isNull { return false }
    let interArea = inter.width * inter.height
    let aArea = a.frame.width * a.frame.height
    let bArea = b.frame.width * b.frame.height
    let smaller = min(aArea, bArea)
    let larger = max(aArea, bArea)
    guard smaller > 0, larger > 0 else { return false }
    if !larger.isFinite {
      guard inter.width > 0, inter.height > 0 else { return false }
      let aLog = TargetFinalizer.logArea(a.frame)
      let bLog = TargetFinalizer.logArea(b.frame)
      return TargetFinalizer.logArea(inter) - min(aLog, bLog) > log(0.6)
        && min(aLog, bLog) - max(aLog, bLog) > log(0.5)
    }

    let containment = interArea / smaller
    let sizeRatio = smaller / larger
    if containment > 0.6 && sizeRatio > 0.5 {
      if a.semanticTier <= 1 && b.semanticTier <= 1 {
        if let urlA = a.url, let urlB = b.url, !urlA.isEmpty, !urlB.isEmpty, urlA != urlB {
          return false
        }
        if (a.role == "AXPopUpButton" && b.role == "AXMenuItem")
          || (a.role == "AXMenuItem" && b.role == "AXPopUpButton")
        {
          return false
        }
        let unionArea = aArea + bArea - interArea
        let iou = unionArea > 0 ? interArea / unionArea : 1
        if let labelA = a.label, let labelB = b.label, !labelA.isEmpty, !labelB.isEmpty,
          labelA != labelB, iou < 0.80
        {
          return false
        }
      }
      return true
    }

    if b.semanticTier == 4 && a.semanticTier <= 1 {
      if interArea / aArea > 0.85 {
        let paddedWrapper =
          b.frame.width - a.frame.width <= 32 && b.frame.height - a.frame.height <= 24
        let sameLabel =
          a.label?.isEmpty == false && a.label == b.label
          && b.frame.height <= a.frame.height * 2.2
        if paddedWrapper || sameLabel {
          return true
        }
      }
    }

    return false
  }
}

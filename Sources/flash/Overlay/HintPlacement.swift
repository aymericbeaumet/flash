import CoreGraphics
import FlashCore
import FlashProviders

/// The geometry of `[overlay] hint_placement`, in NSScreen coordinates (y
/// grows upwards). Regular hint commits aim at the rendered chip's centre,
/// clamped into `target.effectiveAnchorRect` (`AppDelegate.hintCommitPoint`)
/// so overhanging or nudged chips still click inside their target.
extension HintPlacement {
  /// A chip of `size` for `target`, kept on `screen` (the target's display,
  /// `screen(for:among:)`) when one is given.
  func chipFrame(target: CGRect, size: CGSize, screen: CGRect?) -> CGRect {
    let frame: CGRect
    switch self {
    case .corner:
      frame = OverlayPanel.chipFrame(target: target, width: size.width, height: size.height)
    case .center:
      frame = CGRect(
        x: target.midX - size.width / 2, y: target.midY - size.height / 2,
        width: size.width, height: size.height)
    case .above, .below:
      // The leading edge, as the corner chip uses; a target barely wider
      // than the chip gets it centred instead.
      let x =
        target.width < size.width * 1.3 ? target.midX - size.width / 2 : target.minX
      let y = self == .above ? target.maxY : target.minY - size.height
      frame = CGRect(x: x, y: y, width: size.width, height: size.height)
    }
    guard let screen, !screen.isNull, !screen.isEmpty else { return frame }
    return Self.clamp(frame, into: screen)
  }

  /// The display a target's chip stays on: the one holding the target's
  /// centre, else the one it overlaps most; nil when it is on none.
  static func screen(for target: CGRect, among screens: [CGRect]) -> CGRect? {
    guard let idx = screenIndex(for: target, among: screens) else { return nil }
    return screens[idx]
  }

  static func screenIndex(for target: CGRect, among screens: [CGRect]) -> Int? {
    let centre = CGPoint(x: target.midX, y: target.midY)
    if let idx = screens.firstIndex(where: { $0.contains(centre) }) { return idx }
    var best: (index: Int, area: CGFloat)?
    for (idx, screen) in screens.enumerated() {
      let overlap = screen.intersection(target)
      guard !overlap.isNull else { continue }
      let area = overlap.width * overlap.height
      if area > (best?.area ?? 0) { best = (idx, area) }
    }
    return best?.index
  }

  /// `frame` moved the least distance that puts it inside `screen`; a chip
  /// larger than the screen keeps its bottom-left corner on it.
  static func clamp(_ frame: CGRect, into screen: CGRect) -> CGRect {
    var clamped = frame
    clamped.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
    clamped.origin.y = max(screen.minY, min(frame.minY, screen.maxY - frame.height))
    return clamped
  }
}

/// Pure, AppKit-free hint-badge layout engine:
/// - Keeps regular chips inside status-bar-safe display bounds while clamping
///   status-bar chips to their display and seeding them first.
/// - Picks a role-aware primary anchor on `target.effectiveAnchorRect`.
/// - Resolves chip collisions in O(N) using a 64 pt spatial hash and a 10-slot
///   non-overlapping ladder with 1 pt inter-chip clearance, placing
///   urgent/important then smallest-area targets first while preserving the
///   input `hints` order and labels.
enum HintBadgeLayout {
  struct ScreenBounds: Equatable {
    let frame: CGRect
    /// Top band occupied by Flash's status bar when visible, else 0.
    let topInset: CGFloat

    init(frame: CGRect, topInset: CGFloat = 0) {
      self.frame = frame
      self.topInset = max(0, topInset)
    }

    var safeFrame: CGRect {
      guard topInset > 0, frame.height > topInset else { return frame }
      return CGRect(
        x: frame.minX,
        y: frame.minY,
        width: frame.width,
        height: frame.height - topInset)
    }
  }

  static let clearance: CGFloat = 1
  private static let gridCellSize: CGFloat = 64

  private static let terminalGridRoles: Set<String> = [
    JumpTarget.terminalLinkRole, "tmux-pane", "tmux-window", "tmux-pane-title",
    "wezterm-pane", "kitty-pane",
  ]

  private static let centeredTerminalPaneRoles: Set<String> = [
    "tmux-pane", "wezterm-pane", "kitty-pane",
  ]

  private static let terminalHintProviders: Set<String> = [
    "plugin:tmux", "plugin:wezterm", "plugin:kitty",
  ]

  private static func isGridCellTarget(_ target: JumpTarget) -> Bool {
    terminalHintProviders.contains(target.providerID)
      || target.providerID == "bigram"
      || target.providerID == BigramTextCollector.wordProviderID
      || target.role.map(terminalGridRoles.contains) == true
  }

  /// Role-aware primary chip frame (before screen clamping or collision nudging).
  static func primaryFrame(
    for target: JumpTarget, size: CGSize, placement: HintPlacement
  ) -> CGRect {
    let rect = target.effectiveAnchorRect
    let chipW = size.width
    let chipH = size.height
    switch placement {
    case .corner:
      // Monospace terminal cells and inline text-grid targets (`f` in tmux /
      // WezTerm / Kitty and `s` bigram/word jumps) must sit dead-center on
      // their exact text row instead of inheriting the checkbox/icon or
      // bordered text-field upward straddle (+7.5..9 pt onto the line above).
      if isGridCellTarget(target) {
        let x =
          target.role.map(centeredTerminalPaneRoles.contains) == true
          ? rect.midX - chipW / 2
          : rect.minX
        return CGRect(x: x, y: rect.midY - chipH / 2, width: chipW, height: chipH)
      }
      if rect.width <= chipW * 1.4 && rect.height <= chipH * 1.5 {
        let x = rect.minX - min(chipW * 0.45, 9)
        let y = rect.maxY - min(chipH * 0.65, 10)
        return CGRect(x: x, y: y, width: chipW, height: chipH)
      }
      if target.isTextInput && rect.width >= chipW * 2 {
        return CGRect(x: rect.minX, y: rect.maxY - chipH * 0.45, width: chipW, height: chipH)
      }
      if rect.height < chipH * 1.6 {
        let x = rect.width < chipW * 1.3 ? rect.midX - chipW / 2 : rect.minX - 3
        return CGRect(x: x, y: rect.midY - chipH / 2, width: chipW, height: chipH)
      }
      let x = rect.width < chipW ? rect.midX - chipW / 2 : rect.minX
      return CGRect(x: x, y: rect.maxY - chipH, width: chipW, height: chipH)

    case .center:
      return CGRect(
        x: rect.midX - chipW / 2, y: rect.midY - chipH / 2, width: chipW, height: chipH)

    case .above:
      let x = rect.width < chipW * 1.3 ? rect.midX - chipW / 2 : rect.minX
      return CGRect(x: x, y: rect.maxY, width: chipW, height: chipH)

    case .below:
      let x = rect.width < chipW * 1.3 ? rect.midX - chipW / 2 : rect.minX
      return CGRect(x: x, y: rect.minY - chipH, width: chipW, height: chipH)
    }
  }

  /// Compute non-overlapping global NSScreen chip frames for `hints`, matching
  /// input index order 1-to-1. Returns `nil` at an index when `screens` is
  /// non-empty and the target's `effectiveAnchorRect` has zero intersection
  /// with any screen's `safeFrame` (or full `frame` for status-bar / menu-bar
  /// hints), dropping off-screen leaks rather than clamping them onto the
  /// screen border.
  static func layout(
    hints: [AssignedHint],
    placement: HintPlacement,
    screens: [ScreenBounds],
    statusBarProviderID: String = AppDelegate.statusBarProviderID,
    menuBarProviderID: String = AppDelegate.menuBarProviderID,
    chipSize: (AssignedHint) -> CGSize
  ) -> [CGRect?] {
    guard !hints.isEmpty else { return [] }
    func matchingScreen(for rect: CGRect, useSafeFrame: Bool) -> ScreenBounds? {
      guard !rect.isNull, !rect.isEmpty else { return nil }
      var best: (screen: ScreenBounds, area: CGFloat)?
      for screen in screens {
        let bounds = useSafeFrame ? screen.safeFrame : screen.frame
        let overlap = bounds.intersection(rect)
        guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { continue }
        let area = overlap.width * overlap.height
        if area > (best?.area ?? 0) {
          best = (screen, area)
        }
      }
      return best?.screen
    }

    var results = [CGRect?](repeating: nil, count: hints.count)
    var grid = SpatialGrid(capacity: hints.count)

    struct RegularEntry {
      let index: Int
      let priorityRank: Int
      let area: CGFloat
      let size: CGSize
      let clampBounds: CGRect?
    }
    var regular: [RegularEntry] = []
    regular.reserveCapacity(hints.count)

    // Pass 1: mouse-grid targets keep their own geometry; status-bar chips
    // clamp to their full screen and seed the collision grid first.
    for (idx, hint) in hints.enumerated() {
      let target = hint.target
      let provider = target.providerID
      if provider == "mouse_grid" {
        if target.role == MouseGrid.finalChipRole {
          let size = chipSize(hint)
          results[idx] = cornerChipFrame(target: target.frame, size: size)
        } else {
          results[idx] = target.frame
        }
        continue
      }
      let size = chipSize(hint)
      if provider == statusBarProviderID {
        let raw = cornerChipFrame(target: target.frame, size: size)
        if !screens.isEmpty {
          guard let matched = matchingScreen(for: target.frame, useSafeFrame: false) else {
            continue
          }
          let clamped = HintPlacement.clamp(raw, into: matched.frame)
          results[idx] = clamped
          grid.insert(clamped)
        } else {
          results[idx] = raw
          grid.insert(raw)
        }
        continue
      }
      let anchor = target.effectiveAnchorRect
      let clampBounds: CGRect?
      if !screens.isEmpty {
        let usesFullDisplay = provider == menuBarProviderID
        guard let matched = matchingScreen(for: anchor, useSafeFrame: !usesFullDisplay) else {
          // Drop targets whose anchor has zero intersection with any display's
          // safeFrame (or full frame for menu-bar items) instead of clamping
          // off-screen leaks onto the screen border.
          continue
        }
        clampBounds = usesFullDisplay ? matched.frame : matched.safeFrame
      } else {
        clampBounds = nil
      }
      let area = max(0, anchor.width) * max(0, anchor.height)
      regular.append(
        RegularEntry(
          index: idx, priorityRank: target.priority.rank, area: area, size: size,
          clampBounds: clampBounds))
    }

    // Pass 2: urgent/important first, then smallest targets first so small
    // icons claim clean slots before large containers shift along their edges.
    regular.sort { lhs, rhs in
      if lhs.priorityRank != rhs.priorityRank { return lhs.priorityRank > rhs.priorityRank }
      if lhs.area != rhs.area { return lhs.area < rhs.area }
      return lhs.index < rhs.index
    }

    for entry in regular {
      let target = hints[entry.index].target
      let rect = target.effectiveAnchorRect
      let placed = placeOne(
        target: target,
        rect: rect,
        size: entry.size,
        placement: placement,
        safeScreen: entry.clampBounds,
        grid: &grid)
      results[entry.index] = placed
      grid.insert(placed)
    }

    return results
  }

  private static func cornerChipFrame(target: CGRect, size: CGSize) -> CGRect {
    let centerY = target.height < size.height * 1.3
    let centerX = centerY && target.width < size.width * 1.3
    let x = centerX ? target.midX - size.width / 2 : target.minX
    let y = centerY ? target.midY - size.height / 2 : target.maxY - size.height
    return CGRect(x: x, y: y, width: size.width, height: size.height)
  }

  private static func clampOptional(_ frame: CGRect, into bounds: CGRect?) -> CGRect {
    guard let bounds, !bounds.isNull, !bounds.isEmpty else { return frame }
    return HintPlacement.clamp(frame, into: bounds)
  }

  /// Evaluates the 10-slot ladder:
  /// 1. Primary (role-aware)
  /// 2. Shift-right along target's leading/top edge (up to 3 hops)
  /// 3. Outside-left
  /// 4. Above
  /// 5. Below
  /// 6. Trailing-inside
  /// 7. Bottom-left
  /// 8. Center
  /// 9. Outside-right
  /// 10. Bounded 8-neighbor ring around primary, falling back to minimum
  ///     overlap area among all evaluated slots.
  private static func placeOne(
    target: JumpTarget,
    rect: CGRect,
    size: CGSize,
    placement: HintPlacement,
    safeScreen: CGRect?,
    grid: inout SpatialGrid
  ) -> CGRect {
    let chipW = size.width
    let chipH = size.height
    let gap = clearance

    // Slot 1: Primary.
    let primary = clampOptional(
      primaryFrame(for: target, size: size, placement: placement), into: safeScreen)
    guard let firstBlockerMaxX = grid.firstCollidingMaxX(primary, clearance: gap) else {
      return primary
    }

    var fallbackCandidates: [CGRect] = []
    fallbackCandidates.reserveCapacity(18)
    fallbackCandidates.append(primary)

    // Slot 2: Shift-right along the edge while staying inside target width.
    if rect.width >= chipW * 1.25 {
      let maxEdgeX = rect.maxX - chipW
      var x = max(primary.minX + chipW + gap, firstBlockerMaxX + gap)
      var hops = 0
      while x <= maxEdgeX, hops < 3 {
        let cand = clampOptional(
          CGRect(x: x, y: primary.minY, width: chipW, height: chipH), into: safeScreen)
        if let blockerMaxX = grid.firstCollidingMaxX(cand, clearance: gap) {
          fallbackCandidates.append(cand)
          let nextX = max(x + chipW + gap, blockerMaxX + gap)
          if nextX <= x { break }
          x = nextX
          hops += 1
        } else {
          return cand
        }
      }
    }

    let edgeX = rect.width < chipW * 1.3 ? rect.midX - chipW / 2 : rect.minX

    // Slots 3..9: deterministic non-overlapping ladder.
    let ladder: [CGRect] = [
      // 3. Outside-left
      CGRect(x: rect.minX - chipW - 2, y: primary.minY, width: chipW, height: chipH),
      // 4. Above
      CGRect(x: edgeX, y: rect.maxY + gap, width: chipW, height: chipH),
      // 5. Below
      CGRect(x: edgeX, y: rect.minY - chipH - gap, width: chipW, height: chipH),
      // 6. Trailing-inside
      CGRect(x: rect.maxX - chipW, y: primary.minY, width: chipW, height: chipH),
      // 7. Bottom-left
      CGRect(x: rect.minX, y: rect.minY, width: chipW, height: chipH),
      // 8. Center
      CGRect(x: rect.midX - chipW / 2, y: rect.midY - chipH / 2, width: chipW, height: chipH),
      // 9. Outside-right
      CGRect(x: rect.maxX + 2, y: primary.minY, width: chipW, height: chipH),
    ]

    for raw in ladder {
      let cand = clampOptional(raw, into: safeScreen)
      if !grid.collides(cand, clearance: gap) { return cand }
      fallbackCandidates.append(cand)
    }

    // Slot 10: Bounded 8-neighbor ring around primary.
    let stepX = chipW + gap
    let stepY = chipH + gap
    let ringOffsets: [(CGFloat, CGFloat)] = [
      (1, 0), (-1, 0), (0, 1), (0, -1),
      (1, 1), (-1, 1), (1, -1), (-1, -1),
    ]
    for (ox, oy) in ringOffsets {
      let cand = clampOptional(
        CGRect(
          x: primary.minX + ox * stepX,
          y: primary.minY + oy * stepY,
          width: chipW,
          height: chipH),
        into: safeScreen)
      if !grid.collides(cand, clearance: gap) { return cand }
      fallbackCandidates.append(cand)
    }

    // All slots overlapped: choose the candidate with minimum total overlap
    // area, breaking ties by proximity to primary.
    var best = primary
    var bestOverlap = grid.totalOverlapArea(primary, clearance: gap, limit: .infinity)
    var bestDistSq: CGFloat = 0
    for cand in fallbackCandidates.dropFirst() {
      let dx = cand.minX - primary.minX
      let dy = cand.minY - primary.minY
      let distSq = dx * dx + dy * dy
      let overlap = grid.totalOverlapArea(cand, clearance: gap, limit: bestOverlap)
      if overlap < bestOverlap || (overlap == bestOverlap && distSq < bestDistSq) {
        best = cand
        bestOverlap = overlap
        bestDistSq = distSq
      }
    }
    return best
  }

  /// 64 pt spatial hash grid for O(1) amortized chip collision tests and
  /// bounded-work overlap area scoring.
  private struct SpatialGrid {
    private static let invCell: CGFloat = 1 / HintBadgeLayout.gridCellSize
    private var placed: [CGRect] = []
    private var buckets: [Int64: [Int]] = [:]
    private var seenStamp: [Int] = []
    private var currentStamp: Int = 0

    init(capacity: Int) {
      placed.reserveCapacity(capacity)
      seenStamp.reserveCapacity(capacity)
      buckets.reserveCapacity(max(16, capacity / 2))
    }

    @inline(__always)
    private static func cellCoord(_ value: CGFloat) -> Int {
      Int(floor(value * invCell))
    }

    @inline(__always)
    private static func key(_ x: Int, _ y: Int) -> Int64 {
      (Int64(x) << 32) | (Int64(y) & 0xffff_ffff)
    }

    @inline(__always)
    private static func overlaps(_ a: CGRect, _ b: CGRect, clearance: CGFloat) -> Bool {
      a.minX < b.maxX + clearance && a.maxX + clearance > b.minX
        && a.minY < b.maxY + clearance && a.maxY + clearance > b.minY
    }

    mutating func insert(_ rect: CGRect) {
      guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else {
        return
      }
      let idx = placed.count
      placed.append(rect)
      seenStamp.append(0)
      let xMin = Self.cellCoord(rect.minX)
      let xMax = Self.cellCoord(rect.maxX)
      let yMin = Self.cellCoord(rect.minY)
      let yMax = Self.cellCoord(rect.maxY)
      // Bound cell span against pathological geometry.
      guard (xMax - xMin + 1) * (yMax - yMin + 1) <= 64 else { return }
      for x in xMin...xMax {
        for y in yMin...yMax {
          buckets[Self.key(x, y), default: []].append(idx)
        }
      }
    }

    func collides(_ rect: CGRect, clearance: CGFloat) -> Bool {
      firstCollidingMaxX(rect, clearance: clearance) != nil
    }

    func firstCollidingMaxX(_ rect: CGRect, clearance: CGFloat) -> CGFloat? {
      let xMin = Self.cellCoord(rect.minX - clearance)
      let xMax = Self.cellCoord(rect.maxX + clearance)
      let yMin = Self.cellCoord(rect.minY - clearance)
      let yMax = Self.cellCoord(rect.maxY + clearance)
      if xMin == xMax && yMin == yMax {
        guard let list = buckets[Self.key(xMin, yMin)] else { return nil }
        for idx in list {
          let other = placed[idx]
          if Self.overlaps(rect, other, clearance: clearance) { return other.maxX }
        }
        return nil
      }
      for x in xMin...xMax {
        for y in yMin...yMax {
          guard let list = buckets[Self.key(x, y)] else { continue }
          for idx in list {
            let other = placed[idx]
            if Self.overlaps(rect, other, clearance: clearance) { return other.maxX }
          }
        }
      }
      return nil
    }

    mutating func totalOverlapArea(
      _ rect: CGRect, clearance: CGFloat, limit: CGFloat
    ) -> CGFloat {
      let xMin = Self.cellCoord(rect.minX - clearance)
      let xMax = Self.cellCoord(rect.maxX + clearance)
      let yMin = Self.cellCoord(rect.minY - clearance)
      let yMax = Self.cellCoord(rect.maxY + clearance)
      var total: CGFloat = 0
      if xMin == xMax && yMin == yMax {
        guard let list = buckets[Self.key(xMin, yMin)] else { return 0 }
        for idx in list {
          let other = placed[idx]
          let dx = min(rect.maxX, other.maxX) - max(rect.minX, other.minX) + clearance
          if dx <= 0 { continue }
          let dy = min(rect.maxY, other.maxY) - max(rect.minY, other.minY) + clearance
          if dy <= 0 { continue }
          total += dx * dy
          if total > limit { return total }
        }
        return total
      }
      currentStamp &+= 1
      let stamp = currentStamp
      for x in xMin...xMax {
        for y in yMin...yMax {
          guard let list = buckets[Self.key(x, y)] else { continue }
          for idx in list {
            if seenStamp[idx] == stamp { continue }
            seenStamp[idx] = stamp
            let other = placed[idx]
            let dx = min(rect.maxX, other.maxX) - max(rect.minX, other.minX) + clearance
            if dx <= 0 { continue }
            let dy = min(rect.maxY, other.maxY) - max(rect.minY, other.minY) + clearance
            if dy <= 0 { continue }
            total += dx * dy
            if total > limit { return total }
          }
        }
      }
      return total
    }
  }
}

import CoreGraphics
import FlashCore
import Foundation

/// Where the easiest labels go (`[hints] label_order`), combining geometry
/// with target salience for `.center` while keeping `.reading` strictly
/// top-to-bottom / left-to-right. Frames and regions are NSScreen rectangles:
/// y grows upward, so the top row of zones is the band with the largest y.
enum HintLabelOrdering {
  private static let primaryControlRoles: Set<String> = [
    "AXButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXTabButton",
  ]

  /// `region` when it is a usable rectangle, else the frames' bounding box.
  static func frame(of frames: [CGRect], region: CGRect?) -> CGRect {
    if let region, usable(region) { return region }
    var union = CGRect.null
    for frame in frames where usable(frame) { union = union.union(frame) }
    return union.isNull ? .zero : union
  }

  private static func usable(_ rect: CGRect) -> Bool {
    !rect.isNull && !rect.isInfinite && rect.width > 0 && rect.height > 0
      && rect.minX.isFinite && rect.minY.isFinite
  }

  /// Upper-centre visual focus point (42% down from the top in NSScreen's
  /// upward-growing y axis).
  static func visualCenter(of bounds: CGRect) -> CGPoint {
    CGPoint(x: bounds.midX, y: bounds.minY + 0.58 * bounds.height)
  }

  /// Target indexes, nearest the visual centre of the region first; ties keep
  /// reading order.
  static func centerRanks(frames: [CGRect], region: CGRect?) -> [Int] {
    let bounds = frame(of: frames, region: region)
    let centre = visualCenter(of: bounds)
    return frames.indices.sorted { lhs, rhs in
      let a = distance(frames[lhs], to: centre)
      let b = distance(frames[rhs], to: centre)
      if a != b { return a < b }
      return lhs < rhs
    }
  }

  /// Target indexes ordered by distance from the visual centre combined with
  /// semantic target salience: high-priority targets, text inputs and primary
  /// controls are boosted; extreme top/bottom chrome bands (~5% edges) are
  /// softly demoted. Ties keep reading order.
  static func centerRanks(targets: [JumpTarget], region: CGRect?) -> [Int] {
    guard !targets.isEmpty else { return [] }
    let bounds = frame(of: targets.map(\.frame), region: region)
    let centre = visualCenter(of: bounds)
    let diag = max(Double(hypot(bounds.width, bounds.height)), 1.0)
    let checkChromeBands = bounds.height >= 120
    var scores = [Double](repeating: 0, count: targets.count)
    for (index, target) in targets.enumerated() {
      let rect = target.frame
      let dx = Double(rect.midX - centre.x)
      let dy = Double(rect.midY - centre.y)
      let dist = hypot(dx, dy)
      var score = dist.isFinite ? dist / diag : .infinity
      score += salienceAdjustment(for: target)
      if checkChromeBands, bounds.height > 0 {
        let relY = (rect.midY - bounds.minY) / bounds.height
        if relY.isFinite && (relY < 0.05 || relY > 0.95) {
          score += 0.12
        }
      }
      scores[index] = score
    }
    return targets.indices.sorted { lhs, rhs in
      let a = scores[lhs]
      let b = scores[rhs]
      if a != b { return a < b }
      return lhs < rhs
    }
  }

  private static func salienceAdjustment(for target: JumpTarget) -> Double {
    var adjustment = 0.0
    switch target.priority {
    case .urgent: adjustment -= 0.35
    case .important: adjustment -= 0.22
    case .high: adjustment -= 0.10
    case .normal: break
    case .low: adjustment += 0.10
    }
    if target.isTextInput {
      adjustment -= 0.14
    }
    if let role = target.role, primaryControlRoles.contains(role) {
      adjustment -= 0.06
    } else if target.isGenericContainer {
      adjustment += 0.06
    }
    return adjustment
  }

  private static func distance(_ frame: CGRect, to point: CGPoint) -> CGFloat {
    let dx = frame.midX - point.x
    let dy = frame.midY - point.y
    let squared = dx * dx + dy * dy
    return squared.isFinite ? squared : .infinity
  }

  /// The zone keys as they sit on the keyboard: one array per physical row,
  /// top row first, each left to right. A literal alphabet has no keyboard
  /// and is one row in written order.
  static func zoneRows(
    alphabet: [Character], keyRows: [Character: Int], keyColumns: [Character: Int]
  ) -> [[Character]] {
    let placed = alphabet.filter { keyRows[$0] != nil && keyColumns[$0] != nil }
    guard placed.count == alphabet.count, !alphabet.isEmpty else { return [alphabet] }
    let rowIndexes = Set(alphabet.compactMap { keyRows[$0] }).sorted()
    let written = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, $0) })
    return rowIndexes.map { row in
      alphabet.filter { keyRows[$0] == row }.sorted { lhs, rhs in
        let a = keyColumns[lhs] ?? 0
        let b = keyColumns[rhs] ?? 0
        if a != b { return a < b }
        return (written[lhs] ?? 0) < (written[rhs] ?? 0)
      }
    }
  }

  /// The zone key of every frame: the row band its centre falls in, then the
  /// column band within that row. A centre outside the region clamps to its
  /// nearest zone.
  static func zones(frames: [CGRect], rows: [[Character]], region: CGRect?) -> [Character] {
    let bounds = frame(of: frames, region: region)
    guard !rows.isEmpty, rows.allSatisfy({ !$0.isEmpty }) else { return [] }
    return frames.map { frame in
      let rowBand = band(
        (bounds.maxY - frame.midY) / max(bounds.height, 1), count: rows.count)
      let row = rows[rowBand]
      let column = band((frame.midX - bounds.minX) / max(bounds.width, 1), count: row.count)
      return row[column]
    }
  }

  /// Which of `count` equal bands a 0…1 position falls in, clamped.
  private static func band(_ position: CGFloat, count: Int) -> Int {
    guard count > 1, position.isFinite else { return 0 }
    let index = Int((position * CGFloat(count)).rounded(.down))
    return min(max(index, 0), count - 1)
  }
}

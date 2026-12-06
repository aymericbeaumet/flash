import CoreGraphics
import Darwin

// @unchecked Sendable: `resolveClickPoint` is a non-`@Sendable` closure provided
// by the owning source. The host invokes it on its resolution queue at commit;
// the target itself is treated as immutable in between. Other fields are all
// value types.
public struct JumpTarget: @unchecked Sendable {
  public let id: String
  /// Raw element bounds in NSScreen coordinates. Kept unclipped for oracle
  /// matching and moved-window commit tracking.
  public let frame: CGRect
  /// Portion of `frame` visible after ancestor scroll/web-area clipping and
  /// window-occlusion subtraction, when narrower than `frame`.
  public let visibleFrame: CGRect?
  /// Refined sub-region inside `effectiveVisibleFrame` where the hint badge
  /// and click point anchor (for example the visible first line of a wrapped
  /// multi-line web link).
  public let anchorRect: CGRect?
  public let role: String?
  public let accessibilityLabel: String?
  /// URL associated with this target when AX exposes one. Primarily
  /// useful for link-like targets; nil for controls without URL
  /// metadata.
  public let url: String?
  /// Opaque source context retained across fresh captures (for example one
  /// terminal pane in one server lifetime). Absent when the source has none.
  public let contextID: String?
  /// pid of the app that owns this target. Always the focused app
  /// (Flash only walks the active window) but kept on the target so the
  /// commit path can re-activate by pid without re-querying NSWorkspace.
  public let pid: pid_t?
  /// Validate the captured target and resolve its current click point, using
  /// the preferred point in the original frame. The host runs this off main.
  /// An absent resolver describes a coordinate target; a resolver returning
  /// nil cancels the commit because the original target can no longer be hit.
  public let resolveClickPoint: ((CGPoint) -> CGPoint?)?
  public let providerID: String
  /// Whether this target is a typing surface: a text, search or password
  /// field, a text area, a combo box (`isTextInput(role:subrole:)`), and in
  /// UIKit content only one that takes keyboard focus. Discovery ranks it
  /// over a control laid over the same area and never counts it as a
  /// generic container. It says nothing about the mode: a click on it keeps
  /// the mode, as every click does.
  public let isTextInput: Bool
  /// Whether this target is a top-level window-chrome control (close, help,
  /// default or cancel button) that may sit in the title bar just outside a
  /// content clip.
  public let isWindowChrome: Bool
  /// Source-declared salience for this target. The renderer currently paints
  /// `.important` and `.urgent` targets in the accent style; the commit path
  /// is unchanged.
  public let priority: FlashPriority

  public init(
    id: String,
    frame: CGRect,
    visibleFrame: CGRect? = nil,
    anchorRect: CGRect? = nil,
    role: String? = nil,
    accessibilityLabel: String? = nil,
    url: String? = nil,
    contextID: String? = nil,
    pid: pid_t? = nil,
    resolveClickPoint: ((CGPoint) -> CGPoint?)? = nil,
    isTextInput: Bool = false,
    isWindowChrome: Bool = false,
    priority: FlashPriority = .normal,
    providerID: String
  ) {
    self.id = id
    self.frame = frame
    self.visibleFrame = visibleFrame
    self.anchorRect = anchorRect
    self.role = role
    self.accessibilityLabel = accessibilityLabel
    self.url = url
    self.contextID = contextID
    self.pid = pid
    self.resolveClickPoint = resolveClickPoint
    self.isTextInput = isTextInput
    self.isWindowChrome = isWindowChrome
    self.priority = priority
    self.providerID = providerID
  }

  /// Visible portion of the target, falling back to `frame` when unclipped.
  public var effectiveVisibleFrame: CGRect {
    visibleFrame ?? frame
  }

  /// Region where the hint badge and click point anchor.
  public var effectiveAnchorRect: CGRect {
    anchorRect ?? effectiveVisibleFrame
  }

  /// Five-tier semantic ranking for spatial deduplication (lower wins):
  ///   0 = typing surfaces (`isTextInput`)
  ///   1 = explicit interactive controls & custom plugin roles
  ///   2 = `AXImage`
  ///   3 = `AXCell` / `AXRow`
  ///   4 = generic containers (`AXGroup`, `AXListItem`, UIKit `AXStaticText`)
  public static func semanticTier(role: String?, isTextInput: Bool) -> Int {
    if isTextInput { return 0 }
    switch role {
    case "AXGroup", "AXListItem", IOSContent.cellRole:
      return 4
    case "AXCell", "AXRow":
      return 3
    case "AXImage":
      return 2
    default:
      return 1
    }
  }

  public var semanticTier: Int {
    Self.semanticTier(role: role, isTextInput: isTextInput)
  }

  /// Generic elements admitted only because the app makes them clickable (a
  /// web app's cards and rows, an iOS app's conversation rows and messages);
  /// dedup ranks them below every semantic control. A typing surface is never
  /// generic, whatever its role (WhatsApp's search field is an `AXStaticText`).
  public var isGenericContainer: Bool {
    semanticTier == 4
  }

  /// AX roles that represent a typing surface (`EditableTextClassifier.textInputRoles`).
  public static var textInputRoles: Set<String> { EditableTextClassifier.textInputRoles }

  /// A typing surface by role/subrole (`EditableTextClassifier`): standard
  /// text inputs, secure fields, and search fields whatever role carries them
  /// (WhatsApp's `AXStaticText` search field, Finder's toolbar `AXButton`).
  public static func isTextInput(role: String?, subrole: String?) -> Bool {
    EditableTextClassifier.isTextInput(role: role, subrole: subrole)
  }

  /// This target with its typing-surface judgement replaced, for a provider
  /// that settles it after capture (UIKit's read-only text).
  public func withTextInput(_ isTextInput: Bool) -> JumpTarget {
    JumpTarget(
      id: id, frame: frame, visibleFrame: visibleFrame, anchorRect: anchorRect,
      role: role, accessibilityLabel: accessibilityLabel, url: url,
      contextID: contextID, pid: pid, resolveClickPoint: resolveClickPoint,
      isTextInput: isTextInput, isWindowChrome: isWindowChrome,
      priority: priority, providerID: providerID)
  }

  /// This target with updated clipped visible geometry and anchor rect.
  public func withVisibleGeometry(_ visibleFrame: CGRect?, anchorRect: CGRect?) -> JumpTarget {
    JumpTarget(
      id: id, frame: frame, visibleFrame: visibleFrame, anchorRect: anchorRect,
      role: role, accessibilityLabel: accessibilityLabel, url: url,
      contextID: contextID, pid: pid, resolveClickPoint: resolveClickPoint,
      isTextInput: isTextInput, isWindowChrome: isWindowChrome,
      priority: priority, providerID: providerID)
  }

  /// Semantic role for links discovered inside terminal content. Terminal
  /// emulators use Shift-click to bypass application mouse reporting and
  /// activate their own link handling, so the host adds Shift when committing
  /// one of these targets. Native accessibility links continue to use AXLink.
  public static let terminalLinkRole = "FlashTerminalLink"
  /// Semantic role for URLs and filesystem paths discovered by OCR.
  public static let ocrLinkRole = "FlashOCRLink"
  /// Semantic role for actionable UI labels discovered by OCR.
  public static let ocrTextRole = "FlashOCRText"

  public func resolvedClickPoint(preferred point: CGPoint) -> CGPoint? {
    guard let resolveClickPoint else { return point }
    return resolveClickPoint(point)
  }

  /// Plugin target IDs may be walk ordinals, so match the captured semantics.
  /// The same link text is often visible more than once — a path repeated in
  /// a terminal pane — and then the copy nearest the captured position is the
  /// one the user picked; only two copies at the same distance are ambiguous.
  public func matchingClickPoint(preferred point: CGPoint, among targets: [JumpTarget]) -> CGPoint?
  {
    guard accessibilityLabel?.isEmpty == false || url?.isEmpty == false else { return nil }
    let ranked =
      targets
      .filter {
        $0.providerID == providerID && $0.pid == pid && $0.role == role
          && $0.accessibilityLabel == accessibilityLabel && $0.url == url
          && $0.contextID == contextID
          && $0.isTextInput == isTextInput
      }
      .map { candidate -> (target: JumpTarget, distance: CGFloat) in
        let dx = candidate.frame.midX - frame.midX
        let dy = candidate.frame.midY - frame.midY
        let distance = dx * dx + dy * dy
        return (candidate, distance.isFinite ? distance : .infinity)
      }
      .sorted { $0.distance < $1.distance }
    guard let nearest = ranked.first,
      ranked.dropFirst().first.map({ $0.distance > nearest.distance }) ?? true
    else { return nil }
    return Self.relocatedClickPoint(point, from: frame, to: nearest.target.frame)
  }

  public static func relocatedClickPoint(
    _ point: CGPoint, from original: CGRect, to current: CGRect
  ) -> CGPoint? {
    guard point.x.isFinite, point.y.isFinite,
      [original, current].allSatisfy({
        !$0.isNull && !$0.isInfinite && $0.width > 0 && $0.height > 0
          && $0.minX.isFinite && $0.minY.isFinite && $0.maxX.isFinite && $0.maxY.isFinite
      })
    else { return nil }
    let x = min(1, max(0, (point.x - original.minX) / original.width))
    let y = min(1, max(0, (point.y - original.minY) / original.height))
    let insetX = min(0.5, current.width / 2)
    let insetY = min(0.5, current.height / 2)
    return CGPoint(
      x: min(current.maxX - insetX, max(current.minX + insetX, current.minX + x * current.width)),
      y: min(current.maxY - insetY, max(current.minY + insetY, current.minY + y * current.height)))
  }
}

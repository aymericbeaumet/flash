import AppKit
import ApplicationServices
import FlashCore

extension NormalModeDispatcher {
  /// ARIA landmark subroles exposed by Chromium, Electron and WebKit for
  /// scrollable split-pane regions (sidebars, main panels, detail drawers).
  static let ariaLandmarkSubroles: Set<String> = [
    "AXLandmarkNavigation",
    "AXLandmarkMain",
    "AXLandmarkComplementary",
    "AXLandmarkRegion",
  ]

  /// Minimum width and height (points) for an ARIA landmark, `AXSplitGroup`
  /// pane or scrollable `AXGroup` to qualify as an independent scroll pane.
  static let minimumScrollablePaneDimension: CGFloat = 150

  /// Pure description of an AX node for scrollable pane classification.
  struct ScrollPaneCandidate: Equatable, Sendable {
    var role: String?
    var subrole: String?
    var parentRole: String?
    var hasScrollBar: Bool
    var frame: CGRect
    var hidden: Bool
  }

  /// Decides whether `candidate` represents a scrollable container or split
  /// pane (`AXScrollArea`, ARIA landmark, `AXSplitGroup` pane, or scrollable
  /// `AXGroup` >= 150×150 pt).
  static func isScrollablePaneCandidate(_ candidate: ScrollPaneCandidate) -> Bool {
    guard !candidate.hidden, !candidate.frame.isNull, !candidate.frame.isEmpty else {
      return false
    }
    if candidate.role == (kAXScrollAreaRole as String) {
      return candidate.frame.width >= 40 && candidate.frame.height >= 40
    }
    if let subrole = candidate.subrole, ariaLandmarkSubroles.contains(subrole) {
      return candidate.frame.width >= minimumScrollablePaneDimension
        && candidate.frame.height >= minimumScrollablePaneDimension
    }
    if candidate.parentRole == (kAXSplitGroupRole as String),
      candidate.role != "AXSplitter"
    {
      return candidate.frame.width >= minimumScrollablePaneDimension
        && candidate.frame.height >= minimumScrollablePaneDimension
    }
    if candidate.role == (kAXGroupRole as String), candidate.hasScrollBar {
      return candidate.frame.width >= minimumScrollablePaneDimension
        && candidate.frame.height >= minimumScrollablePaneDimension
    }
    return false
  }

  /// Whether a focused-element ancestor node can supply `FocusRegionTracker`'s
  /// `scrollFrame` (scroll area, ARIA landmark, `AXSplitGroup` pane, or
  /// scrollable `AXGroup` >= 150×150 pt).
  static func ancestorQualifiesAsScrollFrame(
    role: String?,
    subrole: String?,
    parentRole: String?,
    hasScrollBar: Bool,
    frame: CGRect?
  ) -> Bool {
    guard let frame, !frame.isNull, !frame.isEmpty else { return false }
    return isScrollablePaneCandidate(
      ScrollPaneCandidate(
        role: role,
        subrole: subrole,
        parentRole: parentRole,
        hasScrollBar: hasScrollBar,
        frame: frame,
        hidden: false))
  }

  /// The focused element of `pid` as `FocusRegion`, with the frame of the
  /// scroll area or ARIA/split pane around it. A declared terminal emulator
  /// answers without a read; otherwise the focused-text read decides text and
  /// terminals, and the roles of the element and its first ancestors decide a
  /// collection.
  /// Blocking AX IPC, each element bounded by `focusedTextMessagingTimeout`:
  /// run it on `FocusRegionTracker.axQueue`, never on main.
  static func focusRegion(pid: pid_t) -> FocusRegionTracker.Reading {
    let (text, element) = focusedTextElement(pid: pid, detail: .kind)
    let identity = element?.elementID
    let primaryH = ScreenSpace.primaryHeight
    guard text.kind == .uneditable, let element else {
      let region = FocusRegion.classify(text: text, roles: [])
      let largest =
        region == .terminal ? nil : largestScrollablePaneFrame(pid: pid, primaryHeight: primaryH)
      return FocusRegionTracker.Reading(
        region: region, largestScrollFrame: largest, element: identity)
    }
    var roles: [(role: String?, subrole: String?)] = []
    var scrollFrame: CGRect?
    var fallbackPaneFrame: CGRect?
    var current: AXUIElement? = element.element
    // Walk up to 6 ancestors so Electron/web DOM nesting still reaches an
    // enclosing ARIA landmark, split pane or scrollable group, while keeping
    // collection classification restricted to `FocusRegion.ancestorDepth`.
    let maxScrollAncestorDepth = max(FocusRegion.ancestorDepth + 1, 6)
    var chain: [(element: AXUIElement, role: String?, subrole: String?, hasScrollBar: Bool)] = []
    chain.reserveCapacity(maxScrollAncestorDepth + 1)
    for depth in 0...maxScrollAncestorDepth {
      guard let node = current else { break }
      let info = roleSubroleScrollAndParent(of: node)
      if depth <= FocusRegion.ancestorDepth { roles.append((info.role, info.subrole)) }
      chain.append((node, info.role, info.subrole, info.hasScrollBar))
      current = info.parent
    }
    for index in chain.indices {
      let entry = chain[index]
      let parentRole = index + 1 < chain.count ? chain[index + 1].role : nil
      if entry.role == kAXScrollAreaRole as String {
        if let candidate = frame(of: entry.element, primaryScreenHeight: primaryH),
          candidate.width >= 40, candidate.height >= 40
        {
          scrollFrame = candidate
          break
        }
      } else if fallbackPaneFrame == nil {
        let isLandmark = entry.subrole.map { ariaLandmarkSubroles.contains($0) } ?? false
        let isSplitPane =
          parentRole == (kAXSplitGroupRole as String) && entry.role != "AXSplitter"
        let isScrollableGroup = entry.role == (kAXGroupRole as String) && entry.hasScrollBar
        if isLandmark || isSplitPane || isScrollableGroup,
          let candidate = frame(of: entry.element, primaryScreenHeight: primaryH),
          ancestorQualifiesAsScrollFrame(
            role: entry.role, subrole: entry.subrole, parentRole: parentRole,
            hasScrollBar: entry.hasScrollBar, frame: candidate)
        {
          fallbackPaneFrame = candidate
        }
      }
    }
    let resolvedScrollFrame = scrollFrame ?? fallbackPaneFrame
    let largest =
      resolvedScrollFrame == nil
      ? largestScrollablePaneFrame(pid: pid, primaryHeight: primaryH) : nil
    return FocusRegionTracker.Reading(
      region: FocusRegion.classify(text: text, roles: roles),
      scrollFrame: resolvedScrollFrame,
      largestScrollFrame: largest,
      element: identity)
  }

  /// Finds the largest visible scrollable pane (`AXScrollArea`, ARIA landmark,
  /// `AXSplitGroup` pane, or scrollable `AXGroup` >= 150×150 pt) in the focused
  /// window of `pid`. Bounded to `maxNodes` so chrome-focused windows still get
  /// a valid scroll target off the main loop.
  static func largestScrollablePaneFrame(
    pid: pid_t,
    primaryHeight: CGFloat,
    maxNodes: Int = 250
  ) -> CGRect? {
    let panes = windowScrollablePanes(pid: pid, primaryHeight: primaryHeight, maxNodes: maxNodes)
    return panes.max { lhs, rhs in
      (lhs.frame.width * lhs.frame.height) < (rhs.frame.width * rhs.frame.height)
    }?.frame
  }

  /// A visible pane inside a window (ARIA landmark, `AXSplitGroup` pane,
  /// `AXScrollArea`, or scrollable `AXGroup` >= 150×150 pt) with its AX element
  /// and NSScreen frame. Used by both `FocusRegionProbe` and directional pane
  /// focus (`window focus --direction=...`).
  struct WindowPane {
    let element: AXUIElement
    let frame: CGRect
    let isLandmarkOrSplit: Bool
  }

  /// Enumerates visible scrollable/landmark/split panes inside `pid`'s focused
  /// window in BFS order, deduplicated by overlapping frame (`IoU >= 0.85`).
  static func windowScrollablePanes(
    pid: pid_t,
    primaryHeight: CGFloat,
    maxNodes: Int = 400
  ) -> [WindowPane] {
    let app = AXApp.make(pid: pid, messagingTimeout: focusedTextMessagingTimeout)
    guard
      let window = elementAttribute(app, kAXFocusedWindowAttribute as String)
        ?? elementAttribute(app, kAXMainWindowAttribute as String)
    else { return [] }
    let windowFrame = frame(of: window, primaryScreenHeight: primaryHeight)

    let attrs: CFArray =
      [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXHiddenAttribute,
        kAXVerticalScrollBarAttribute,
        kAXHorizontalScrollBarAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXChildrenAttribute,
      ] as CFArray

    struct WalkNode {
      let element: AXUIElement
      let parentRole: String?
    }

    var queue = [WalkNode(element: window, parentRole: nil)]
    var cursor = 0
    var rawPanes: [WindowPane] = []

    while cursor < queue.count, cursor < maxNodes {
      let node = queue[cursor]
      cursor += 1
      AXUIElementSetMessagingTimeout(node.element, focusedTextMessagingTimeout)
      var raw: CFArray?
      guard
        AXUIElementCopyMultipleAttributeValues(
          node.element, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
        let values = raw as? [Any], values.count == 8
      else { continue }

      let hidden = (values[2] as? Bool) ?? false
      guard !hidden else { continue }
      let role = values[0] as? String
      let subrole = values[1] as? String
      let children = values[7] as? [AXUIElement] ?? []
      let hasDirectBar =
        isAXElement(values[3] as CFTypeRef) || isAXElement(values[4] as CFTypeRef)

      let isLandmark = subrole.map { ariaLandmarkSubroles.contains($0) } ?? false
      let isSplitPane =
        node.parentRole == (kAXSplitGroupRole as String) && role != "AXSplitter"
      let isScrollArea = role == (kAXScrollAreaRole as String)
      let isScrollableGroup = role == (kAXGroupRole as String) && hasDirectBar

      if isScrollArea || isLandmark || isSplitPane || isScrollableGroup {
        if let axRect = frameFromPositionAndSizeValues(
          values[5] as CFTypeRef, values[6] as CFTypeRef)
        {
          let nsRect = ScreenRect<AXSpace>(axRect).toNS(primaryHeight: primaryHeight).cgRect
          let clipped: CGRect
          if let windowFrame, !windowFrame.isNull, !windowFrame.isEmpty {
            let intersection = nsRect.intersection(windowFrame)
            clipped = intersection.isNull ? .zero : intersection
          } else {
            clipped = nsRect
          }
          if isScrollablePaneCandidate(
            ScrollPaneCandidate(
              role: role,
              subrole: subrole,
              parentRole: node.parentRole,
              hasScrollBar: hasDirectBar,
              frame: clipped,
              hidden: false))
          {
            rawPanes.append(
              WindowPane(
                element: node.element,
                frame: clipped,
                isLandmarkOrSplit: isLandmark || isSplitPane))
          }
        }
      }

      for child in children {
        queue.append(WalkNode(element: child, parentRole: role))
      }
    }

    return deduplicatePanes(rawPanes)
  }

  /// Drops near-duplicate wrapper frames (`IoU >= 0.85`), preferring distinct
  /// split/landmark panes and non-overlapping scroll areas.
  static func deduplicateFrames(
    _ frames: [CGRect],
    iouThreshold: CGFloat = 0.85
  ) -> [Int] {
    var kept: [Int] = []
    for (index, rect) in frames.enumerated() {
      let duplicate = kept.contains { existingIndex in
        frameIoU(frames[existingIndex], rect) >= iouThreshold
      }
      if !duplicate {
        kept.append(index)
      }
    }
    return kept
  }

  static func frameIoU(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
    let intersection = lhs.intersection(rhs)
    guard !intersection.isNull, !intersection.isEmpty else { return 0 }
    let interArea = intersection.width * intersection.height
    let unionArea = lhs.width * lhs.height + rhs.width * rhs.height - interArea
    guard unionArea > 0 else { return 0 }
    return interArea / unionArea
  }

  private static func deduplicatePanes(_ panes: [WindowPane]) -> [WindowPane] {
    let kept = deduplicateFrames(panes.map(\.frame))
    return kept.map { panes[$0] }
  }

  /// Selects the nearest sibling pane in `direction` from `currentFrame` among
  /// `panes` (NSScreen coordinates). Requires at least 2 distinct panes.
  static func directionalPaneIndex(
    direction: WindowFocusDirection,
    from currentIndex: Int,
    panes: [CGRect]
  ) -> Int? {
    guard panes.count >= 2, panes.indices.contains(currentIndex) else { return nil }
    let candidates = panes.enumerated().map { idx, frame in
      WindowFocusCandidate(id: idx, frame: frame)
    }
    return WindowFocusPlanner.nearest(direction, from: currentIndex, in: candidates)
  }

  /// Returns the index of the pane containing `point`, preferring the smallest
  /// enclosing pane when nested panes overlap.
  static func containingPaneIndex(for point: CGPoint, in panes: [CGRect]) -> Int? {
    panes.enumerated()
      .filter { $0.element.contains(point) }
      .min { lhs, rhs in
        (lhs.element.width * lhs.element.height) < (rhs.element.width * rhs.element.height)
      }?
      .offset
  }

  /// Moves keyboard/scroll focus to a sibling ARIA landmark or `AXSplitGroup`
  /// pane in `direction` inside `pid`'s focused window, returning the chosen
  /// pane's NSScreen click point when a sibling pane exists, or `nil` when the
  /// window has no sibling pane in that direction (so callers fall through to
  /// tiled/OS windows).
  static func directionalSplitPanePoint(
    direction: WindowFocusDirection,
    pid: pid_t,
    pointer: CGPoint,
    primaryHeight: CGFloat
  ) -> CGPoint? {
    let panes = windowScrollablePanes(pid: pid, primaryHeight: primaryHeight)
    // Prefer landmark/split panes when present (Slack, Linear, Claude, Notion,
    // Discord, Mail, Finder); otherwise use distinct scroll areas if there are
    // multiple non-overlapping panes.
    let landmarkOrSplit = panes.filter(\.isLandmarkOrSplit)
    let activePanes = landmarkOrSplit.count >= 2 ? landmarkOrSplit : panes
    guard activePanes.count >= 2 else { return nil }

    let frames = activePanes.map(\.frame)
    let app = AXApp.make(pid: pid, messagingTimeout: focusedTextMessagingTimeout)
    let focusedPoint: CGPoint? = elementAttribute(app, kAXFocusedUIElementAttribute as String)
      .flatMap { frame(of: $0, primaryScreenHeight: primaryHeight) }
      .map { CGPoint(x: $0.midX, y: $0.midY) }

    guard
      let currentIndex =
        focusedPoint.flatMap({ containingPaneIndex(for: $0, in: frames) })
        ?? containingPaneIndex(for: pointer, in: frames),
      let targetIndex = directionalPaneIndex(
        direction: direction, from: currentIndex, panes: frames)
    else { return nil }

    let targetPane = activePanes[targetIndex]
    _ = AXUIElementSetAttributeValue(
      targetPane.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    return CGPoint(x: targetPane.frame.midX, y: targetPane.frame.midY)
  }

  private static func isAXElement(_ raw: CFTypeRef?) -> Bool {
    guard let raw else { return false }
    return CFGetTypeID(raw) == AXUIElementGetTypeID()
  }

  private static func frameFromPositionAndSizeValues(
    _ posRaw: CFTypeRef, _ sizeRaw: CFTypeRef
  ) -> CGRect? {
    guard CFGetTypeID(posRaw) == AXValueGetTypeID(),
      CFGetTypeID(sizeRaw) == AXValueGetTypeID()
    else { return nil }
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(posRaw as! AXValue, .cgPoint, &origin),
      AXValueGetValue(sizeRaw as! AXValue, .cgSize, &size),
      origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite
    else { return nil }
    return CGRect(origin: origin, size: size)
  }

  /// Role, subrole, direct scrollbar presence, and parent in one round trip.
  private static func roleSubroleScrollAndParent(of element: AXUIElement)
    -> (role: String?, subrole: String?, hasScrollBar: Bool, parent: AXUIElement?)
  {
    let names =
      [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXParentAttribute,
        kAXVerticalScrollBarAttribute,
        kAXHorizontalScrollBarAttribute,
      ] as CFArray
    var raw: CFArray?
    guard
      AXUIElementCopyMultipleAttributeValues(
        element, names, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
      let values = raw as? [Any], values.count == 5
    else { return (nil, nil, false, nil) }
    var parent: AXUIElement?
    if let value = values[2] as CFTypeRef?, CFGetTypeID(value) == AXUIElementGetTypeID() {
      let element = value as! AXUIElement
      AXUIElementSetMessagingTimeout(element, focusedTextMessagingTimeout)
      parent = element
    }
    let hasScrollBar =
      isAXElement(values[3] as CFTypeRef) || isAXElement(values[4] as CFTypeRef)
    return (values[0] as? String, values[1] as? String, hasScrollBar, parent)
  }
}

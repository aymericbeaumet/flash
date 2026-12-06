import AppKit
import ApplicationServices
import FlashCore

struct WindowScreenLayout: Equatable, Sendable {
  let id: CGDirectDisplayID
  let frame: CGRect
  let usableFrame: CGRect
  /// The display's stable identity, its UUID when macOS has one. A
  /// CGDirectDisplayID can be reassigned when a display reconnects; the UUID
  /// survives it, so it is what a layout's home display is matched by.
  let identity: String

  init(id: CGDirectDisplayID, frame: CGRect, usableFrame: CGRect, identity: String? = nil) {
    self.id = id
    self.frame = frame
    self.usableFrame = usableFrame
    self.identity = identity ?? "display-\(id)"
  }
}

/// A tracked window's semantic layout and the displays it belongs to.
/// `home` is the display the layout was placed on, by a `window move`, a
/// placement rule or the user, named by its stable identity; `screenID` is
/// the display it sits on now. A display change keeps the layout on whatever
/// display the window lands on while home is away, and puts it back on home
/// at the same layout once home returns, as macOS returns windows to a
/// reconnected display. Pure value state.
struct WindowLayoutIntent: Equatable, Sendable {
  var layout: WindowLayout
  var home: String
  var screenID: CGDirectDisplayID

  init(layout: WindowLayout, placedOn screen: WindowScreenLayout) {
    self.init(layout: layout, home: screen.identity, screenID: screen.id)
  }

  init(layout: WindowLayout, home: String, screenID: CGDirectDisplayID) {
    self.layout = layout
    self.home = home
    self.screenID = screenID
  }

  /// Where the layout goes after a display change: home whenever it is
  /// connected, else the display recovery chose last (so passes do not chase
  /// a window macOS is still moving), else the display macOS moved it to,
  /// else the primary.
  func recoveryPlan(
    currentFrame: CGRect?, screens: [WindowScreenLayout]
  ) -> WindowMover.LayoutRecoveryPlan? {
    guard let primary = screens.first else { return nil }
    let screen =
      screens.first(where: { $0.identity == home })
      ?? screens.first(where: { $0.id == screenID })
      ?? currentFrame.flatMap { WindowMover.screenContaining(frame: $0, screens: screens) }
      ?? primary
    return WindowMover.LayoutRecoveryPlan(
      screen: screen, frame: WindowMover.rectFor(layout: layout, in: screen.usableFrame))
  }

  /// Recovery put the window on `screen`; home stays where it was placed.
  mutating func recovered(on screen: WindowScreenLayout) {
    screenID = screen.id
  }

  /// The intent a window's observed `frame` carries, or nil for a free-form
  /// frame. The same layout on home or on the display it already sits on is
  /// `existing` unchanged, so focusing a window recovery left on a fallback
  /// display keeps its home. An untracked window is adopted with its display,
  /// or `home` when a departed display left it behind, as home.
  static func observed(
    frame: CGRect, screens: [WindowScreenLayout], existing: WindowLayoutIntent?,
    declared: [WindowLayout], home: String? = nil
  ) -> WindowLayoutIntent? {
    guard let screen = WindowMover.screenContaining(frame: frame, screens: screens),
      let layout = WindowMover.semanticLayout(
        matching: frame, in: screen.usableFrame, existing: existing?.layout, declared: declared)
    else { return nil }
    if var existing, existing.layout == layout,
      screen.identity == existing.home || screen.id == existing.screenID
    {
      existing.screenID = screen.id
      return existing
    }
    guard existing == nil, let home else {
      return WindowLayoutIntent(layout: layout, placedOn: screen)
    }
    return WindowLayoutIntent(layout: layout, home: home, screenID: screen.id)
  }
}

/// One Accessibility write of a window placement.
enum WindowFrameWrite: String, Equatable, Sendable {
  /// `kAXSizeAttribute`; the app keeps the window's top-left corner.
  case size
  /// `kAXPositionAttribute`, the top-left corner; the app keeps the size.
  case position
}

extension WindowMover {
  struct MoveResult {
    let window: AXUIElement
    let layout: WindowLayout?
    /// The display the window was placed on.
    let screen: WindowScreenLayout
    /// The window's NSScreen frame before `apply`, for `window undo`.
    let previousFrame: CGRect
    /// The target NSScreen frame passed to `apply`.
    let appliedFrame: CGRect
  }

  struct FramePlan {
    let frame: CGRect
    let layout: WindowLayout?
  }

  struct LayoutRecoveryPlan {
    let screen: WindowScreenLayout
    let frame: CGRect
  }

  /// How a placement ended: the window took the rect, its app kept it
  /// elsewhere, or its frame could not be read back (the session is locked,
  /// or the app is not answering Accessibility).
  enum ApplyOutcome: Equatable, Sendable {
    case converged, refused, unreadable
  }

  /// A placement's outcome and the Accessibility writes it took, for the move log.
  struct Placement: Equatable, Sendable {
    let outcome: ApplyOutcome
    let writes: [WindowFrameWrite]
    let corrections: Int
  }

  /// Snapshot AppKit-owned screen state on the main thread before any AX work
  /// moves to a background queue.
  static func screenLayouts(
    statusBarReservesSpace: Bool,
    statusBarMonitor: Config.StatusBar.Monitor
  ) -> [WindowScreenLayout] {
    let screens = NSScreen.screens
    return screenLayouts(
      // NSScreenNumber is present for physical displays. Keep a deterministic
      // fallback for virtual/test screens rather than dropping the layout.
      screens: screens.enumerated().map { index, screen in
        (
          id: screen.displayID ?? CGDirectDisplayID(index + 1), frame: screen.frame,
          visibleFrame: screen.visibleFrame
        )
      },
      snapshot: MainActor.assumeIsolated { OverlayPanel.currentScreenSnapshot() },
      statusBarReservesSpace: statusBarReservesSpace, statusBarMonitor: statusBarMonitor,
      identities: Dictionary(
        screens.compactMap { screen in
          screen.displayID.flatMap { id in displayIdentity(id).map { (id, $0) } }
        }, uniquingKeysWith: { first, _ in first }))
  }

  /// Each display's slots: its live visible frame, less the status bar band
  /// on displays showing the bar.
  static func screenLayouts(
    screens: [(id: CGDirectDisplayID, frame: CGRect, visibleFrame: CGRect)],
    snapshot: OverlayPanel.ScreenSnapshot,
    statusBarReservesSpace: Bool,
    statusBarMonitor: Config.StatusBar.Monitor,
    identities: [CGDirectDisplayID: String] = [:]
  ) -> [WindowScreenLayout] {
    let mainFrame = (screens.first { $0.frame.origin == .zero } ?? screens.first)?.frame
    let ordered = screens.sorted { lhs, rhs in
      if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
      return lhs.frame.maxY > rhs.frame.maxY
    }
    let indexedFrame: CGRect? = {
      guard case .index(let number) = statusBarMonitor, ordered.indices.contains(number - 1) else {
        return nil
      }
      return ordered[number - 1].frame
    }()
    return screens.map { screen in
      let reserves: Bool
      if case .index = statusBarMonitor {
        reserves = statusBarReservesSpace && screen.frame == (indexedFrame ?? mainFrame)
      } else {
        reserves = shouldReserveStatusBarSpace(
          statusBarVisible: statusBarReservesSpace, monitor: statusBarMonitor,
          isMainScreen: screen.frame == mainFrame)
      }
      return WindowScreenLayout(
        id: screen.id,
        frame: screen.frame,
        usableFrame: usableFrame(
          screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
          statusBarHeight: reserves ? snapshot.statusBarHeight(forScreenFrame: screen.frame) : nil),
        identity: identities[screen.id])
    }
  }

  /// The display's UUID (`CGDisplayCreateUUIDFromDisplayID`, about 10 µs), or
  /// nil for a display macOS gives none.
  static func displayIdentity(_ id: CGDirectDisplayID) -> String? {
    guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
    return CFUUIDCreateString(nil, uuid) as String?
  }

  static func shouldReserveStatusBarSpace(
    statusBarVisible: Bool,
    monitor: Config.StatusBar.Monitor,
    isMainScreen: Bool,
    orderedIndex: Int? = nil,
    screenCount: Int? = nil
  ) -> Bool {
    guard statusBarVisible else { return false }
    switch monitor {
    case .all:
      return true
    case .primary:
      return isMainScreen
    case .index(let number):
      if let orderedIndex {
        if let screenCount, number > screenCount { return isMainScreen }
        return orderedIndex == number
      }
      return isMainScreen
    }
  }

  static func primaryHeight(in screens: [WindowScreenLayout]) -> CGFloat? {
    screens.first(where: { $0.frame.origin == .zero })?.frame.height
      ?? screens.first?.frame.height
  }

  /// The visible frame, less `statusBarHeight` points along the screen's top
  /// when the display shows the bar (nil when it does not).
  static func usableFrame(
    screenFrame: CGRect, visibleFrame: CGRect, statusBarHeight: CGFloat?
  ) -> CGRect {
    guard let statusBarHeight else { return visibleFrame }
    let maxY = screenFrame.maxY - statusBarHeight
    return CGRect(
      x: visibleFrame.minX,
      y: visibleFrame.minY,
      width: visibleFrame.width,
      height: max(0, maxY - visibleFrame.minY))
  }

  /// Index of the display containing `frame`'s centre, or the one it overlaps
  /// most. Nil when `frame` misses every display.
  static func screenOwningIndex(
    forFrame frame: CGRect, screens: [WindowScreenLayout]
  ) -> Int? {
    let centre = CGPoint(x: frame.midX, y: frame.midY)
    if let index = screens.firstIndex(where: { $0.frame.contains(centre) }) { return index }
    var bestIndex: Int?
    var bestArea: CGFloat = 0
    for (index, screen) in screens.enumerated() {
      let area = intersectionArea(frame, screen.frame)
      if area > bestArea {
        bestArea = area
        bestIndex = index
      }
    }
    return bestIndex
  }

  /// The display that contains the frame's centre, or the one it overlaps
  /// most. Nil when the frame misses every display.
  static func screenOwning(
    frame: CGRect, screens: [WindowScreenLayout]
  ) -> WindowScreenLayout? {
    screenOwningIndex(forFrame: frame, screens: screens).map { screens[$0] }
  }

  /// Index of the screen owning `frame`, falling back to `0` when orphaned.
  static func screenIndex(
    forFrame frame: CGRect, screens: [WindowScreenLayout]
  ) -> Int {
    screenOwningIndex(forFrame: frame, screens: screens) ?? 0
  }

  static func screenContaining(
    frame: CGRect, screens: [WindowScreenLayout]
  ) -> WindowScreenLayout? {
    guard !screens.isEmpty else { return nil }
    return screens[screenIndex(forFrame: frame, screens: screens)]
  }

  /// The display `offset` steps from `screens[index]`, walking them left to
  /// right, then top to bottom, wrapping.
  static func relativeScreenIndex(
    from index: Int, offset: Int, screens: [WindowScreenLayout]
  ) -> Int {
    guard !screens.isEmpty, offset != 0 else { return index }
    let arranged = screens.indices.sorted { lhs, rhs in
      let a = screens[lhs].frame
      let b = screens[rhs].frame
      if a.minX != b.minX { return a.minX < b.minX }
      return a.maxY > b.maxY
    }
    guard let position = arranged.firstIndex(of: index) else { return index }
    let count = arranged.count
    return arranged[((position + offset) % count + count) % count]
  }

  private static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
    let intersection = lhs.intersection(rhs)
    guard !intersection.isNull else { return 0 }
    return intersection.width * intersection.height
  }

  /// Plan a move in NSScreen coordinates. A requested layout wins; otherwise a
  /// screen-only move carries a still-matching tracked intent or named slot
  /// onto the destination. Free-form frames remap proportionally.
  static func framePlan(
    currentFrame: CGRect,
    from source: WindowScreenLayout,
    to destination: WindowScreenLayout,
    currentLayout: WindowLayout?,
    requestedLayout: WindowLayout?,
    requestedPartial: PartialProportionalWindowFrame? = nil,
    screenChanged: Bool
  ) -> FramePlan? {
    if let requestedLayout {
      if requestedLayout == .position(.center) {
        return FramePlan(
          frame: rectFor(
            position: .center, in: destination.usableFrame, currentSize: currentFrame.size),
          layout: nil)
      }
      return FramePlan(
        frame: rectFor(layout: requestedLayout, in: destination.usableFrame),
        layout: requestedLayout)
    }
    if let requestedPartial {
      let src = source.usableFrame
      let srcW = max(src.width, 1)
      let srcH = max(src.height, 1)
      let curW = min(max(Double(currentFrame.width / srcW) * 100, 1), 100)
      let curH = min(max(Double(currentFrame.height / srcH) * 100, 1), 100)
      let curX = min(max(Double((currentFrame.minX - src.minX) / srcW) * 100, 0), 100)
      let curY = min(max(Double((src.maxY - currentFrame.maxY) / srcH) * 100, 0), 100)
      let w = requestedPartial.widthPercent ?? curW
      let h = requestedPartial.heightPercent ?? curH
      let x = min(requestedPartial.xPercent ?? curX, max(0, 100 - w))
      let y = min(requestedPartial.yPercent ?? curY, max(0, 100 - h))
      let resolved = ProportionalWindowFrame(
        xPercent: x, yPercent: y, widthPercent: w, heightPercent: h)
      return FramePlan(
        frame: rectFor(layout: .proportional(resolved), in: destination.usableFrame),
        layout: .proportional(resolved))
    }
    guard screenChanged else { return nil }
    if let currentLayout,
      framesApproximatelyEqual(
        currentFrame,
        rectFor(layout: currentLayout, in: source.usableFrame))
    {
      return FramePlan(
        frame: rectFor(layout: currentLayout, in: destination.usableFrame),
        layout: currentLayout)
    }
    if let sourcePosition = position(matching: currentFrame, in: source.usableFrame) {
      return FramePlan(
        frame: rectFor(position: sourcePosition, in: destination.usableFrame),
        layout: .position(sourcePosition))
    }
    return FramePlan(
      frame: remap(frame: currentFrame, from: source.usableFrame, to: destination.usableFrame),
      layout: nil)
  }

  /// Where a window should sit after a display is unplugged, when its frame
  /// no longer fits a connected screen. Nil when it already fits or would not move.
  static func relocatedFrame(
    _ frame: CGRect,
    from previous: [WindowScreenLayout],
    to current: [WindowScreenLayout]
  ) -> CGRect? {
    guard frame.width > 1, frame.height > 1, !current.isEmpty,
      !frameFits(frame, on: current), !frameIsCovered(frame, by: current)
    else { return nil }
    let onCurrent = screenOwning(frame: frame, screens: current)
    let source = screenOwning(frame: frame, screens: previous)
    guard source != nil || onCurrent != nil else { return nil }
    let destination = onCurrent ?? current[0]
    let placed: CGRect
    if let source,
      !framesApproximatelyEqual(source.usableFrame, destination.usableFrame, tolerance: 1)
    {
      placed = fitted(
        remap(frame: frame, from: source.usableFrame, to: destination.usableFrame),
        within: destination.usableFrame)
    } else {
      placed = fitted(frame, within: destination.usableFrame)
    }
    guard !framesMatchPlacement(placed, frame) else { return nil }
    return placed
  }

  /// True when the connected displays together cover `frame`, less a few
  /// points of AX rounding along its edges.
  static func frameIsCovered(
    _ frame: CGRect, by screens: [WindowScreenLayout], tolerance: CGFloat = 8
  ) -> Bool {
    let inner = frame.insetBy(
      dx: min(tolerance, frame.width / 2 - 0.5), dy: min(tolerance, frame.height / 2 - 0.5))
    let covered = screens.reduce(CGFloat(0)) { $0 + intersectionArea(inner, $1.frame) }
    return covered >= inner.width * inner.height - 0.5
  }

  /// True when `frame` lies inside some connected display within `tolerance`.
  static func frameFits(
    _ frame: CGRect, on screens: [WindowScreenLayout], tolerance: CGFloat = 8
  ) -> Bool {
    screens.contains { $0.frame.insetBy(dx: -tolerance, dy: -tolerance).contains(frame) }
  }

  /// Shrink and slide `frame` until it lies inside `usable`.
  static func fitted(_ frame: CGRect, within usable: CGRect) -> CGRect {
    guard usable.width > 1, usable.height > 1 else { return frame }
    var result = frame
    result.size.width = min(result.width, usable.width)
    result.size.height = min(result.height, usable.height)
    if result.minX < usable.minX { result.origin.x = usable.minX }
    if result.minY < usable.minY { result.origin.y = usable.minY }
    if result.maxX > usable.maxX { result.origin.x = usable.maxX - result.width }
    if result.maxY > usable.maxY { result.origin.y = usable.maxY - result.height }
    return result
  }

  /// Proportionally remap `frame` from one visible frame into another (NSScreen Y-up).
  static func remap(frame: CGRect, from src: CGRect, to dst: CGRect) -> CGRect {
    guard src.width > 0, src.height > 0 else { return frame }
    return CGRect(
      x: dst.minX + ((frame.minX - src.minX) / src.width) * dst.width,
      y: dst.minY + ((frame.minY - src.minY) / src.height) * dst.height,
      width: (frame.width / src.width) * dst.width,
      height: (frame.height / src.height) * dst.height)
  }

  static func description(of layout: WindowLayout) -> String {
    switch layout {
    case .position(let position):
      return "position=\(position.rawValue)"
    case .proportional(let frame):
      return "x=\(frame.xPercent)% y=\(frame.yPercent)% "
        + "width=\(frame.widthPercent)% height=\(frame.heightPercent)%"
    }
  }

  /// Convert an AX rect (top-left origin, Y-down) to NSScreen (bottom-left, Y-up).
  static func nsRectFromAX(
    position: CGPoint, size: CGSize, primaryHeight: CGFloat
  ) -> CGRect {
    ScreenRect<AXSpace>(CGRect(origin: position, size: size)).toNS(primaryHeight: primaryHeight)
      .cgRect
  }

  /// A slot's edges on whole points so neighbouring slots share an exact edge.
  static func pointAligned(_ rect: CGRect) -> CGRect {
    let minX = rect.minX.rounded()
    let minY = rect.minY.rounded()
    return CGRect(
      x: minX, y: minY,
      width: rect.maxX.rounded() - minX, height: rect.maxY.rounded() - minY)
  }

  /// Map a `WindowPosition` onto a slot of `vf` (NSScreen / Y-up).
  static func rectFor(
    position: WindowPosition, in vf: CGRect, currentSize: CGSize? = nil
  ) -> CGRect {
    let halfW = vf.width / 2
    let halfH = vf.height / 2
    let thirdW = vf.width / 3
    let raw: CGRect
    switch position {
    case .maximized: raw = vf
    case .leftHalf: raw = CGRect(x: vf.minX, y: vf.minY, width: halfW, height: vf.height)
    case .rightHalf: raw = CGRect(x: vf.midX, y: vf.minY, width: halfW, height: vf.height)
    case .topHalf: raw = CGRect(x: vf.minX, y: vf.midY, width: vf.width, height: halfH)
    case .bottomHalf: raw = CGRect(x: vf.minX, y: vf.minY, width: vf.width, height: halfH)
    case .topLeft: raw = CGRect(x: vf.minX, y: vf.midY, width: halfW, height: halfH)
    case .topRight: raw = CGRect(x: vf.midX, y: vf.midY, width: halfW, height: halfH)
    case .bottomLeft: raw = CGRect(x: vf.minX, y: vf.minY, width: halfW, height: halfH)
    case .bottomRight: raw = CGRect(x: vf.midX, y: vf.minY, width: halfW, height: halfH)
    case .leftThird: raw = CGRect(x: vf.minX, y: vf.minY, width: thirdW, height: vf.height)
    case .centerThird:
      raw = CGRect(x: vf.minX + thirdW, y: vf.minY, width: thirdW, height: vf.height)
    case .rightThird:
      raw = CGRect(x: vf.minX + thirdW * 2, y: vf.minY, width: thirdW, height: vf.height)
    case .leftTwoThirds:
      raw = CGRect(x: vf.minX, y: vf.minY, width: thirdW * 2, height: vf.height)
    case .rightTwoThirds:
      raw = CGRect(x: vf.minX + thirdW, y: vf.minY, width: thirdW * 2, height: vf.height)
    case .centered:
      let w = vf.width * 0.7
      let h = vf.height * 0.8
      raw = CGRect(
        x: vf.minX + (vf.width - w) / 2, y: vf.minY + (vf.height - h) / 2, width: w, height: h)
    case .center:
      let w = min(currentSize?.width ?? (vf.width * 0.7), vf.width)
      let h = min(currentSize?.height ?? (vf.height * 0.8), vf.height)
      raw = CGRect(
        x: vf.minX + (vf.width - w) / 2, y: vf.minY + (vf.height - h) / 2, width: w, height: h)
    }
    return pointAligned(raw)
  }

  /// Map a semantic layout onto `usableFrame`. Proportional `x`/`y` are measured
  /// from top-left even though the returned rect is NSScreen Y-up.
  static func rectFor(layout: WindowLayout, in usableFrame: CGRect) -> CGRect {
    switch layout {
    case .position(let position):
      return rectFor(position: position, in: usableFrame)
    case .proportional(let frame):
      let width = usableFrame.width * CGFloat(frame.widthPercent / 100)
      let height = usableFrame.height * CGFloat(frame.heightPercent / 100)
      return pointAligned(
        CGRect(
          x: usableFrame.minX + usableFrame.width * CGFloat(frame.xPercent / 100),
          y: usableFrame.maxY - usableFrame.height * CGFloat(frame.yPercent / 100) - height,
          width: width,
          height: height))
    }
  }

  /// Recover the semantic slot represented by an observed window frame.
  static func position(
    matching frame: CGRect,
    in usableFrame: CGRect,
    tolerance: CGFloat = 2
  ) -> WindowPosition? {
    WindowPosition.allCases.first {
      $0 != .center
        && framesApproximatelyEqual(
          frame, rectFor(position: $0, in: usableFrame), tolerance: tolerance)
    }
  }

  /// The layout `frame` sits in: tracked layout first, then a named slot,
  /// then a declared proportional layout from config mappings.
  static func semanticLayout(
    matching frame: CGRect,
    in usableFrame: CGRect,
    existing: WindowLayout?,
    declared: [WindowLayout] = []
  ) -> WindowLayout? {
    if let existing, framesApproximatelyEqual(frame, rectFor(layout: existing, in: usableFrame)) {
      return existing
    }
    if let position = position(matching: frame, in: usableFrame) {
      return .position(position)
    }
    return declared.first { framesApproximatelyEqual(frame, rectFor(layout: $0, in: usableFrame)) }
  }

  /// Compare four rect components against `tolerance` (`<` when `strict`, else `<=`).
  static func framesMatch(
    _ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat, strict: Bool = false
  ) -> Bool {
    let within: (CGFloat) -> Bool = strict ? { $0 < tolerance } : { $0 <= tolerance }
    return within(abs(lhs.minX - rhs.minX)) && within(abs(lhs.minY - rhs.minY))
      && within(abs(lhs.width - rhs.width)) && within(abs(lhs.height - rhs.height))
  }

  static func framesApproximatelyEqual(
    _ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 2
  ) -> Bool {
    framesMatch(lhs, rhs, tolerance: tolerance)
  }

  /// Exact-to-the-point placement match: under a point absorbs fractional rounding.
  static func framesMatchPlacement(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
    framesMatch(lhs, rhs, tolerance: 1, strict: true)
  }

  /// The ordered Accessibility writes taking a window from `current` to
  /// `target` within `bounds` (NSScreen coordinates): only what differs,
  /// shrink-before-move or move-before-grow to stay on screen, or the
  /// size -> position -> size burst when arriving from outside `bounds`.
  static func frameWrites(
    from current: CGRect, to target: CGRect, within bounds: CGRect
  ) -> [WindowFrameWrite] {
    guard !framesMatchPlacement(current, target) else { return [] }
    let moves = abs(current.minX - target.minX) >= 1 || abs(current.maxY - target.maxY) >= 1
    let resizes =
      abs(current.width - target.width) >= 1 || abs(current.height - target.height) >= 1
    switch (moves, resizes) {
    case (true, false): return [.position]
    case (false, true): return [.size]
    default: break
    }
    guard bounds.insetBy(dx: -1, dy: -1).contains(current) else {
      return [.size, .position, .size]
    }
    let resizedInPlace = CGRect(
      x: current.minX, y: current.maxY - target.height,
      width: target.width, height: target.height)
    let movedFirst = CGRect(
      x: target.minX, y: target.maxY - current.height,
      width: current.width, height: current.height)
    return overflow(of: resizedInPlace, beyond: bounds) <= overflow(of: movedFirst, beyond: bounds)
      ? [.size, .position] : [.position, .size]
  }

  private static func overflow(of rect: CGRect, beyond bounds: CGRect) -> CGFloat {
    max(0, bounds.minX - rect.minX) + max(0, rect.maxX - bounds.maxX)
      + max(0, bounds.minY - rect.minY) + max(0, rect.maxY - bounds.maxY)
  }

  static func shouldTemporarilyDisableEnhancedUserInterface(
    currentValue: Bool?,
    isSettable: Bool,
    engine: AppTraits.Engine?
  ) -> Bool {
    // Gecko's own enhanced-UI state is owned by `GeckoAccessibility`.
    currentValue == true && isSettable && engine != .gecko
  }

  /// Whether `resolveWindow`'s one-attribute fallbacks can still answer after
  /// its batched lookup failed (false when the batch already waited out the
  /// messaging timeout).
  static func windowLookupFallbacksMayAnswer(
    afterBatch status: AXError, elapsedMs: Double, timeoutMs: Double
  ) -> Bool {
    !(status == .cannotComplete && elapsedMs >= timeoutMs * 0.9)
  }

  static func elapsedMs(since start: DispatchTime) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
  }
}

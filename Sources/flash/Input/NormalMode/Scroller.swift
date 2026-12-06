import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FlashCore

/// Vertical steps post line-based wheel events at the cursor. Horizontal and
/// document-edge scrolling retain their focused-window Accessibility fallbacks.
extension NormalModeDispatcher {
  @discardableResult
  static func scroll(
    _ kind: ScrollKind,
    pid: pid_t,
    bundleID: String = "",
    windowFrame: CGRect? = nil
  ) -> Bool {
    if let lines = scrollLineDelta(for: kind) {
      return synthesizeLineScroll(lines: lines)
    }
    let pageTarget = windowFrame.flatMap { pageScrollTarget(pid: pid, visibleIn: $0) }
    if let pageTarget {
      if scrollPageInstantly(kind, element: pageTarget.element) {
        FlashLog.debug("[normal] scroll method=page_ax_edge kind=\(kind) bundle=\(bundleID)")
        return true
      }
      if synthesizeScrollWheel(
        kind, bundleID: bundleID, windowFrame: windowFrame, pageFrame: pageTarget.frame)
      {
        FlashLog.debug("[normal] scroll method=page_wheel kind=\(kind) bundle=\(bundleID)")
        return true
      }
    }

    switch kind {
    case .top, .bottom:
      if scrollInstantly(kind, pid: pid) {
        FlashLog.debug("[normal] scroll method=ax_value kind=\(kind) bundle=\(bundleID)")
        return true
      }
      // A terminal refuses the huge pixel delta below; its edge is a bounded
      // line scroll, delivered like ctrl-u / ctrl-d.
      if pixelWheelSynthesisIsUnsafeInTerminal(bundleIdentifier: bundleID),
        let lines = edgeLineDelta(for: kind), synthesizeLineScroll(lines: lines, spread: false)
      {
        FlashLog.debug("[normal] scroll method=edge_lines kind=\(kind) bundle=\(bundleID)")
        return true
      }
      // Wheel fallback for gg/G: a single huge delta sends apps that
      // honour wheel-delta proportionally (Firefox, most web/Electron
      // apps) all the way to the edge. Terminals never reach it — the
      // wheel is refused there — so `gg`/`G` inside tmux is the tmux
      // plugin's `scroll top`/`scroll bottom` source command instead.
      if synthesizeScrollWheel(kind, bundleID: bundleID, windowFrame: windowFrame, pageFrame: nil) {
        FlashLog.debug("[normal] scroll method=edge_wheel kind=\(kind) bundle=\(bundleID)")
        return true
      }
    default:
      if synthesizeScrollWheel(kind, bundleID: bundleID, windowFrame: windowFrame, pageFrame: nil) {
        FlashLog.debug("[normal] scroll method=wheel kind=\(kind) bundle=\(bundleID)")
        return true
      }
      if scrollInstantly(kind, pid: pid) {
        FlashLog.debug("[normal] scroll method=ax_value kind=\(kind) bundle=\(bundleID)")
        return true
      }
    }

    if performScrollAction(kind, pid: pid) {
      FlashLog.debug("[normal] scroll method=ax_action kind=\(kind) bundle=\(bundleID)")
      return true
    }
    FlashLog.debug("[normal] no hermetic scroller for \(kind) bundle=\(bundleID)")
    return false
  }

  static func adjustedScrollValue(
    current: Double,
    lower: Double,
    upper: Double,
    deltaFraction: Double
  ) -> Double {
    guard upper > lower else { return current }
    let adjusted = current + (upper - lower) * deltaFraction
    return min(max(adjusted, lower), upper)
  }

  static func edgeScrollValue(lower: Double, upper: Double, edge: ScrollEdge) -> Double {
    switch edge {
    case .minimum: return lower
    case .maximum: return upper
    }
  }

  private enum Axis: Equatable {
    case horizontal
    case vertical
  }

  enum ScrollEdge {
    case minimum
    case maximum
  }

  private struct ScrollIntent {
    var axis: Axis
    var deltaFraction: Double?
    var edge: ScrollEdge?
  }

  private struct PageScrollTarget {
    var element: AXUIElement
    var frame: CGRect
  }

  private static func scrollInstantly(_ kind: ScrollKind, pid: pid_t) -> Bool {
    guard let intent = intent(for: kind),
      let bar = scrollBar(axis: intent.axis, pid: pid),
      let current = numberAttribute(bar, kAXValueAttribute as String),
      let lower = numberAttribute(bar, kAXMinValueAttribute as String),
      let upper = numberAttribute(bar, kAXMaxValueAttribute as String)
    else { return false }

    let next: Double
    if let edge = intent.edge {
      next = edgeScrollValue(lower: lower, upper: upper, edge: edge)
    } else if let deltaFraction = intent.deltaFraction {
      next = adjustedScrollValue(
        current: current,
        lower: lower,
        upper: upper,
        deltaFraction: deltaFraction)
    } else {
      return false
    }

    guard abs(next - current) > .ulpOfOne else { return true }
    return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
      == .success
  }

  private static func scrollPageInstantly(_ kind: ScrollKind, element: AXUIElement) -> Bool {
    guard let intent = intent(for: kind),
      intent.axis == .vertical,
      let edge = intent.edge,
      let bar = directScrollBar(on: element, axis: .vertical)
        ?? scrollBarNear(element: element, axis: .vertical),
      let current = numberAttribute(bar, kAXValueAttribute as String),
      let lower = numberAttribute(bar, kAXMinValueAttribute as String),
      let upper = numberAttribute(bar, kAXMaxValueAttribute as String)
    else { return false }

    let next = edgeScrollValue(lower: lower, upper: upper, edge: edge)
    guard abs(next - current) > .ulpOfOne else { return true }
    return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
      == .success
  }

  private static func performScrollAction(_ kind: ScrollKind, pid: pid_t) -> Bool {
    let actions = scrollActionNames(for: kind)
    guard !actions.isEmpty else { return false }

    let app = AXApp.make(pid: pid)
    if let focused = elementAttribute(app, kAXFocusedUIElementAttribute as String),
      performActionNear(element: focused, actions: actions)
    {
      return true
    }
    guard let window = elementAttribute(app, kAXFocusedWindowAttribute as String) else {
      return false
    }
    if performActionNear(element: window, actions: actions) {
      return true
    }
    return performFirstActionInTree(in: window, actions: actions, maxNodes: 2_000)
  }

  private static func scrollActionNames(for kind: ScrollKind) -> [String] {
    switch kind {
    case .left:
      return ["AXScrollLeftByPage", "AXScrollLeft"]
    case .right:
      return ["AXScrollRightByPage", "AXScrollRight"]
    case .up, .down, .lineUp, .lineDown, .halfPageUp, .halfPageDown, .pageUp, .pageDown, .top,
      .bottom:
      return []
    }
  }

  private static func performActionNear(element: AXUIElement, actions: [String]) -> Bool {
    var current = element
    for _ in 0..<10 {
      if performFirstSupportedAction(current, actions: actions) {
        return true
      }
      guard let parent = elementAttribute(current, kAXParentAttribute as String) else {
        return false
      }
      current = parent
    }
    return false
  }

  private static func performFirstActionInTree(
    in root: AXUIElement,
    actions: [String],
    maxNodes: Int
  ) -> Bool {
    var queue = [root]
    var index = 0
    while index < queue.count, index < maxNodes {
      let element = queue[index]
      index += 1
      if performFirstSupportedAction(element, actions: actions) {
        return true
      }
      var raw: CFTypeRef?
      if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw)
        == .success,
        let children = raw as? [AXUIElement]
      {
        queue.append(contentsOf: children)
      }
    }
    return false
  }

  private static func performFirstSupportedAction(
    _ element: AXUIElement,
    actions: [String]
  ) -> Bool {
    for action in actions {
      if AXUIElementPerformAction(element, action as CFString) == .success {
        return true
      }
    }
    return false
  }

  private static func intent(for kind: ScrollKind) -> ScrollIntent? {
    switch kind {
    case .left:
      return ScrollIntent(axis: .horizontal, deltaFraction: -0.08, edge: nil)
    case .right:
      return ScrollIntent(axis: .horizontal, deltaFraction: 0.08, edge: nil)
    case .up, .down, .lineUp, .lineDown, .halfPageUp, .halfPageDown, .pageUp, .pageDown:
      return nil
    case .top:
      return ScrollIntent(axis: .vertical, deltaFraction: nil, edge: .minimum)
    case .bottom:
      return ScrollIntent(axis: .vertical, deltaFraction: nil, edge: .maximum)
    }
  }

  /// Horizontal/edge fallbacks retain their terminal AX behavior. Explicit
  /// vertical line scrolling goes directly through the terminal's mouse handling.
  static func pixelWheelSynthesisIsUnsafeInTerminal(bundleIdentifier: String) -> Bool {
    TerminalEmulators.contains(bundleIdentifier)
  }

  /// Injection seam: production posts to the HID tap.
  static var wheelEventPoster: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }

  static func scrollLineDelta(for kind: ScrollKind, repeatCount: Int = 1) -> Int32? {
    let lines: Int32
    switch kind {
    case .up: lines = FlashTunables.scrollStepLines
    case .down: lines = -FlashTunables.scrollStepLines
    // Vim's `ctrl+y` / `ctrl+e`: one line, whatever `scroll_step_lines` is.
    case .lineUp: lines = 1
    case .lineDown: lines = -1
    case .halfPageUp: lines = FlashTunables.scrollPageLines
    case .halfPageDown: lines = -FlashTunables.scrollPageLines
    // A page is two half pages: `ctrl+f` / `ctrl+b` scroll twice `ctrl+d` / `ctrl+u`.
    case .pageUp: lines = 2 * FlashTunables.scrollPageLines
    case .pageDown: lines = -2 * FlashTunables.scrollPageLines
    case .left, .right, .top, .bottom: return nil
    }
    return lines * Int32(RepeatCount.clamp(repeatCount))
  }

  /// Lines one `gg` / `G` scrolls where only line scrolling is safe: past
  /// either end of any realistic scrollback, bounded so a program that
  /// tracks the mouse receives a finite burst of wheel reports.
  static let edgeScrollLines: Int32 = 1_000

  static func edgeLineDelta(for kind: ScrollKind) -> Int32? {
    switch kind {
    case .top: return edgeScrollLines
    case .bottom: return -edgeScrollLines
    case .up, .down, .lineUp, .lineDown, .halfPageUp, .halfPageDown, .pageUp, .pageDown, .left,
      .right:
      return nil
    }
  }

  /// A vertical step as line wheel events at the cursor. With
  /// `[mode] scroll_smooth_ms` set, `spread` splits it over that duration on
  /// the click queue, and every line scroll — spread or not, like a terminal
  /// `gg` / `G` — first drops what a previous smooth scroll has left.
  @discardableResult
  static func synthesizeLineScroll(
    lines: Int32, spread: Bool = true, at location: CGPoint? = nil
  ) -> Bool {
    let smoothMs = FlashTunables.scrollSmoothMs
    guard smoothMs > 0 else { return postLineScroll(lines: lines, at: location) }
    ActionDispatcher.postWheelSteps(
      SmoothScroll.steps(lines: lines, durationMs: spread ? smoothMs : 0)
    ) { postLineScroll(lines: $0, at: location) }
    return true
  }

  /// Records when Flash itself left the pointer parked on non-scrollable window
  /// chrome via a hint click (toolbar, tab bar, top header band). Any user
  /// mouse movement past `movementTolerance`, explicit `mf` / `scroll target`,
  /// or focus change to another app clears it.
  struct ChromeParkedPointer: Equatable, Sendable {
    var point: CGPoint
    var pid: pid_t?

    static let movementTolerance: CGFloat = 12

    func isStillParked(at pointer: CGPoint, pid currentPID: pid_t?) -> Bool {
      if let parkedPID = pid, let currentPID, parkedPID != currentPID { return false }
      let dx = pointer.x - point.x
      let dy = pointer.y - point.y
      return (dx * dx + dy * dy) <= Self.movementTolerance * Self.movementTolerance
    }
  }

  /// Height of the top window chrome/header band (titlebar + tab strip +
  /// toolbar) in points. In NSScreen coordinates (Y up), `y >= window.maxY - topChromeBandHeight`.
  static let topChromeBandHeight: CGFloat = 88

  /// AX roles that belong to non-scrollable window chrome.
  static let nonScrollableChromeRoles: Set<String> = [
    "AXTabButton", "AXTab", "AXToolbar", "AXToolbarButton", "AXMenuBar", "AXMenuBarItem",
  ]

  /// Returns `true` when clicking `target` leaves the pointer parked on
  /// non-scrollable window chrome (flagged chrome, toolbar/tab role, or inside
  /// the window's top header band).
  static func isNonScrollableChrome(target: JumpTarget, windowFrame: CGRect?) -> Bool {
    if target.isWindowChrome { return true }
    if let role = target.role, nonScrollableChromeRoles.contains(role) { return true }
    if let windowFrame, !windowFrame.isNull, windowFrame.height >= 200 {
      let frame = target.effectiveVisibleFrame
      if frame.midY >= windowFrame.maxY - topChromeBandHeight {
        return true
      }
    }
    return false
  }

  /// Where a line scroll lands: at the pointer (nil) while it is inside the
  /// focused `window`'s scrollable content; else in the middle of the focused
  /// element's scroll area, the largest scrollable viewport, or the window's
  /// content region. When Flash itself parked the pointer on non-scrollable
  /// window chrome (e.g. a hint click on a tab or toolbar button), or the
  /// pointer sits in the top chrome band above the known scroll region, wheel
  /// events redirect to the scrollable viewport instead of dead chrome.
  /// NSScreen coordinates; no window known keeps the pointer.
  static func lineScrollPoint(
    pointer: CGPoint,
    window: CGRect?,
    scrollArea: CGRect?,
    parkedInChrome: ChromeParkedPointer? = nil,
    pid: pid_t? = nil,
    largestViewport: CGRect? = nil
  ) -> CGPoint? {
    guard let window, !window.isNull, window.width > 8, window.height > 8 else { return nil }
    let inner = window.insetBy(dx: 4, dy: 4)
    let validScrollArea: CGRect? = {
      guard let area = scrollArea?.intersection(inner),
        !area.isNull, area.width > 0, area.height > 0
      else { return nil }
      return area
    }()
    let validViewport: CGRect? = {
      guard let viewport = largestViewport?.intersection(inner),
        !viewport.isNull, viewport.width > 0, viewport.height > 0
      else { return nil }
      return viewport
    }()
    func fallbackPoint() -> CGPoint {
      if let area = validScrollArea {
        return CGPoint(x: area.midX, y: area.midY)
      }
      if let viewport = validViewport {
        return CGPoint(x: viewport.midX, y: viewport.midY)
      }
      if window.height > topChromeBandHeight + 16,
        inner.midY >= window.maxY - topChromeBandHeight
      {
        let safeY = max(inner.minY, window.maxY - topChromeBandHeight - 4)
        return CGPoint(x: inner.midX, y: safeY)
      }
      return CGPoint(x: inner.midX, y: inner.midY)
    }
    guard inner.contains(pointer) else {
      return fallbackPoint()
    }
    if let parkedInChrome, parkedInChrome.isStillParked(at: pointer, pid: pid) {
      return fallbackPoint()
    }
    // Even without a recorded chrome hint click (e.g. after switching tabs or
    // focusing a window whose pointer was resting in the toolbar), redirect
    // when the pointer is in the top chrome band above the known scroll region.
    let inTopChromeBand =
      window.height >= 200 && pointer.y >= window.maxY - topChromeBandHeight
    if inTopChromeBand {
      if let area = validScrollArea, !area.contains(pointer), pointer.y > area.maxY {
        return CGPoint(x: area.midX, y: area.midY)
      }
      if validScrollArea == nil,
        let viewport = validViewport, !viewport.contains(pointer), pointer.y > viewport.maxY
      {
        return CGPoint(x: viewport.midX, y: viewport.midY)
      }
    }
    return nil
  }

  /// One pixel wheel event at `location`, in CoreGraphics' top-left global
  /// coordinates (Accessibility's): `zt`, `zz` and `zb` scroll the focused
  /// text by the pixels between the caret's line and its place. Positive
  /// scrolls the view up.
  static func postPixelScroll(vertical: Int32, at location: CGPoint) -> Bool {
    guard
      let event = CGEvent(
        scrollWheelEvent2Source: SyntheticEventSources.session, units: .pixel, wheelCount: 1,
        wheel1: vertical, wheel2: 0, wheel3: 0)
    else { return false }
    event.flags = []
    event.location = location
    event.setIntegerValueField(
      .eventSourceUserData, value: ActionDispatcher.syntheticMouseEventTag)
    wheelEventPoster(event)
    return true
  }

  @discardableResult
  private static func postLineScroll(lines: Int32, at location: CGPoint? = nil) -> Bool {
    let source = SyntheticEventSources.session
    guard
      let event = CGEvent(
        scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
        wheel1: lines, wheel2: 0, wheel3: 0)
    else { return false }
    event.flags = []
    if let location {
      event.location =
        ScreenPoint<NSSpace>(location).toAX(primaryHeight: ScreenSpace.primaryHeight).cgPoint
    } else if let cursor = CGEvent(source: nil)?.location {
      event.location = cursor
    }
    event.setIntegerValueField(
      .eventSourceUserData, value: ActionDispatcher.syntheticMouseEventTag)
    wheelEventPoster(event)
    return true
  }

  private static func synthesizeScrollWheel(
    _ kind: ScrollKind,
    bundleID: String,
    windowFrame: CGRect?,
    pageFrame: CGRect?
  ) -> Bool {
    if pixelWheelSynthesisIsUnsafeInTerminal(bundleIdentifier: bundleID) {
      FlashLog.debug("[normal] suppress terminal wheel kind=\(kind) bundle=\(bundleID)")
      return false
    }
    guard let windowFrame, !windowFrame.isNull, windowFrame.width > 0, windowFrame.height > 0,
      let delta = pixelScrollWheelDelta(for: kind)
    else {
      return false
    }
    let source = SyntheticEventSources.session
    guard
      let event = CGEvent(
        scrollWheelEvent2Source: source,
        units: .pixel,
        wheelCount: 2,
        wheel1: delta.vertical,
        wheel2: delta.horizontal,
        wheel3: 0)
    else {
      return false
    }
    let screenH = ScreenSpace.primaryHeight
    let point = scrollWheelPoint(windowFrame: windowFrame, pageFrame: pageFrame)
    event.location = ScreenPoint<NSSpace>(point).toAX(primaryHeight: screenH).cgPoint
    event.setIntegerValueField(
      .eventSourceUserData, value: ActionDispatcher.syntheticMouseEventTag)
    wheelEventPoster(event)
    return true
  }

  private static func scrollWheelPoint(windowFrame: CGRect, pageFrame: CGRect?) -> CGPoint {
    let frame = pageFrame ?? windowFrame
    // Prefer the user's current cursor location when it sits inside the
    // window — that's the natural "where I'm looking" for both
    // tmux/alacritty (cursor lives over the focused pane) and slack
    // (cursor lives over the channel or thread the user just clicked
    // into). When the cursor is parked outside the window, fall back to
    // the page/window centre instead of the old right-edge anchor, so a
    // multi-pane terminal doesn't always scroll the rightmost pane.
    let screenH = ScreenSpace.primaryHeight
    let cgCursor = CGEvent(source: nil)?.location ?? .zero
    let nsCursor = ScreenPoint<AXSpace>(cgCursor).toNS(primaryHeight: screenH).cgPoint
    if windowFrame.insetBy(dx: 4, dy: 4).contains(nsCursor) {
      return nsCursor
    }
    let x = min(max(frame.midX, windowFrame.minX + 4), windowFrame.maxX - 4)
    let y = min(max(frame.midY, windowFrame.minY + 4), windowFrame.maxY - 4)
    return CGPoint(x: x, y: y)
  }

  static func pixelScrollWheelDelta(for kind: ScrollKind) -> (vertical: Int32, horizontal: Int32)? {
    switch kind {
    case .left:
      return (vertical: 0, horizontal: scrollStepPixels)
    case .right:
      return (vertical: 0, horizontal: -scrollStepPixels)
    case .up, .down, .lineUp, .lineDown, .halfPageUp, .halfPageDown, .pageUp, .pageDown:
      return nil
    case .top:
      // Huge positive delta — apps that honour wheel delta proportionally
      // (Firefox, Slack's Electron view, most web apps) jump to the top
      // in one event; apps that only step (terminals in tmux mouse mode)
      // get many steps' worth, which is the closest we can do without
      // a per-app scroll-to-top affordance.
      return (vertical: extremeWheelDelta, horizontal: 0)
    case .bottom:
      return (vertical: -extremeWheelDelta, horizontal: 0)
    }
  }

  /// One-shot scroll-wheel delta used for gg/G fallback when AX
  /// scrollbars don't actually scroll (tmux, some Electron apps).
  /// Picked to be larger than any realistic document height while still
  /// fitting Int32 with room to spare.
  private static let extremeWheelDelta: Int32 = 1_000_000

  private static func scrollBar(axis: Axis, pid: pid_t) -> AXUIElement? {
    let app = AXApp.make(pid: pid)
    if let focused = elementAttribute(app, kAXFocusedUIElementAttribute as String),
      let bar = scrollBarNear(element: focused, axis: axis)
    {
      return bar
    }
    guard let window = elementAttribute(app, kAXFocusedWindowAttribute as String) else {
      return nil
    }
    return firstScrollBar(in: window, axis: axis, maxNodes: 2_000)
  }

  private static func scrollBarNear(element: AXUIElement, axis: Axis) -> AXUIElement? {
    var current = element
    for _ in 0..<10 {
      if let bar = directScrollBar(on: current, axis: axis) {
        return bar
      }
      guard let parent = elementAttribute(current, kAXParentAttribute as String) else {
        return nil
      }
      current = parent
    }
    return nil
  }

  private static func firstScrollBar(
    in root: AXUIElement,
    axis: Axis,
    maxNodes: Int
  ) -> AXUIElement? {
    var queue = [root]
    var index = 0
    while index < queue.count, index < maxNodes {
      let element = queue[index]
      index += 1
      if let bar = directScrollBar(on: element, axis: axis) {
        return bar
      }
      if isScrollBar(element, axis: axis), canAdjustScrollBar(element) {
        return element
      }
      var raw: CFTypeRef?
      if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw)
        == .success,
        let children = raw as? [AXUIElement]
      {
        queue.append(contentsOf: children)
      }
    }
    return nil
  }

  private static func directScrollBar(on element: AXUIElement, axis: Axis) -> AXUIElement? {
    let name =
      axis == .vertical
      ? (kAXVerticalScrollBarAttribute as String)
      : (kAXHorizontalScrollBarAttribute as String)
    guard let bar = elementAttribute(element, name), canAdjustScrollBar(bar) else {
      return nil
    }
    return bar
  }

  private static func isScrollBar(_ element: AXUIElement, axis: Axis) -> Bool {
    guard role(of: element) == "AXScrollBar" else { return false }
    guard let orientation = stringAttribute(element, kAXOrientationAttribute as String) else {
      return true
    }
    switch axis {
    case .vertical:
      return orientation == (kAXVerticalOrientationValue as String)
    case .horizontal:
      return orientation == (kAXHorizontalOrientationValue as String)
    }
  }

  private static func canAdjustScrollBar(_ element: AXUIElement) -> Bool {
    numberAttribute(element, kAXValueAttribute as String) != nil
      && numberAttribute(element, kAXMinValueAttribute as String) != nil
      && numberAttribute(element, kAXMaxValueAttribute as String) != nil
  }

  static let documentRoles: Set<String> = ["AXWebArea", "AXDocument"]

  private static func pageScrollTarget(pid: pid_t, visibleIn windowFrame: CGRect)
    -> PageScrollTarget?
  {
    guard !windowFrame.isNull, windowFrame.width > 0, windowFrame.height > 0 else {
      return nil
    }
    let app = AXApp.make(pid: pid)
    guard let window = elementAttribute(app, kAXFocusedWindowAttribute as String) else {
      return nil
    }

    let screenH = ScreenSpace.primaryHeight
    var best: PageScrollTarget?
    var bestArea: CGFloat = 0
    var queue = [window]
    var index = 0
    while index < queue.count, index < 600 {
      let element = queue[index]
      index += 1
      if role(of: element).map({ documentRoles.contains($0) }) == true,
        let frame = frame(of: element, primaryScreenHeight: screenH)
      {
        let clipped = frame.intersection(windowFrame)
        if !clipped.isNull, clipped.width > 40, clipped.height > 40 {
          let area = clipped.width * clipped.height
          if area > bestArea {
            bestArea = area
            best = PageScrollTarget(element: element, frame: clipped)
          }
        }
      }
      queue.append(contentsOf: children(of: element))
    }
    return best
  }
}

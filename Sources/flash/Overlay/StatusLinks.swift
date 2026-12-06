import AppKit
import CoreGraphics
import FlashCore

enum StatusBarHoverGate: Equatable {
  case ready
  case dismissed(String)

  func hovering(_ name: String?) -> Self {
    guard case .dismissed(let blocked) = self, name == blocked else { return .ready }
    return self
  }

  func permits(_ name: String) -> Bool { self != .dismissed(name) }
}

/// What a click-window sync depends on, compared as values: no per-layout
/// string of every band, link and popup body.
struct StatusBarClickSignature: Equatable {
  struct Link: Equatable {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var url: URL
  }
  struct Popup: Equatable {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var anchorX: CGFloat
    var anchorWidth: CGFloat
    var name: String
  }
  var bands: [CGRect]
  var links: [Link]
  var popups: [Popup]
  var cycles: [StatusBarCycleRegion]
}

struct StatusBarPopupRegion: Equatable {
  /// The hover and click target: the whole span, across the bar's height.
  var rect: CGRect
  var name: String
  var content: String
  var document: [FlashStatusTextSegment]? = nil
  /// The span's visible text without its outer separator spaces, across the
  /// bar's height: the bounds the hover wash hugs. Nil when no bar measured
  /// the span.
  var textBounds: CGRect? = nil
  /// The first `#[link]` on the span. A fresh popup whose command names
  /// `$FLASH_STATUS_LINK` receives it when the hover starts the process.
  var link: String? = nil

  /// What the popup hangs from (`OverlayPanel.statusBarPopupFrame`).
  var anchor: CGRect { textBounds ?? rect }

  /// The same span in a space offset by (`dx`, `dy`), such as a click
  /// window's.
  func offsetBy(dx: CGFloat, dy: CGFloat) -> Self {
    var moved = self
    moved.rect = rect.offsetBy(dx: dx, dy: dy)
    moved.textBounds = textBounds?.offsetBy(dx: dx, dy: dy)
    return moved
  }
}

/// One carousel drawn on the bar: scrolling over this span steps it
/// (`FlashStatusBarController.stepCycle`).
struct StatusBarCycleRegion: Equatable {
  /// The run's span, across the bar's height.
  var rect: CGRect
  /// Which carousel it shows (`StatusCycleKey`).
  var key: String

  func offsetBy(dx: CGFloat, dy: CGFloat) -> Self {
    var moved = self
    moved.rect = rect.offsetBy(dx: dx, dy: dy)
    return moved
  }
}

/// Scrolls over a carousel run, as the steps they ask for: one per swipe
/// and one per wheel notch, each playing the whole push before the next.
///
/// The direction is the system's, as any scroll view reads it: down (a
/// negative delta) is the next line and up the previous, so the line moves
/// with the fingers under natural scrolling and with the wheel without it.
/// A swipe steps once its travel reaches `pointsPerStep` and is then spent,
/// however long it runs; the glide after it (`momentum`) is nothing. No step
/// starts within `settleSeconds` of the last, the push's own length, so a
/// fast wheel spin is one step and no push is cut short.
struct StatusBarCycleScroll {
  /// Where a scroll event sits in its gesture (`init(_:)` reads an event).
  enum Phase: Equatable {
    /// A wheel notch, or a device that reports no gesture phases.
    case wheel
    case began
    case changed
    case ended
    case momentum
  }

  static let pointsPerStep: CGFloat = 20
  static let settleSeconds = StatusRunRenderer.cycleTransitionDuration

  private var travel: CGFloat = 0
  private var swipeSpent = false
  private var lastStepAt = -TimeInterval.infinity

  /// The step this scroll asks for: 1 for the next line, -1 for the
  /// previous, 0 for none. `time` is the event's timestamp.
  mutating func advance(deltaY: CGFloat, phase: Phase, at time: TimeInterval) -> Int {
    switch phase {
    case .momentum:
      return 0
    case .ended:
      travel = 0
      swipeSpent = false
      return 0
    case .wheel:
      guard deltaY != 0 else { return 0 }
      return step(deltaY, at: time)
    case .began, .changed:
      if phase == .began {
        travel = 0
        swipeSpent = false
      }
      guard !swipeSpent else { return 0 }
      travel += deltaY
      guard abs(travel) >= Self.pointsPerStep else { return 0 }
      swipeSpent = true
      return step(travel, at: time)
    }
  }

  private mutating func step(_ delta: CGFloat, at time: TimeInterval) -> Int {
    guard time - lastStepAt >= Self.settleSeconds else { return 0 }
    lastStepAt = time
    return delta < 0 ? 1 : -1
  }
}

extension StatusBarCycleScroll.Phase {
  init(_ event: NSEvent) {
    if !event.momentumPhase.isEmpty {
      self = .momentum
    } else if event.phase.isEmpty {
      self = .wheel
    } else if !event.phase.isDisjoint(with: [.began, .mayBegin]) {
      self = .began
    } else if !event.phase.isDisjoint(with: [.ended, .cancelled]) {
      self = .ended
    } else {
      self = .changed
    }
  }
}

enum StatusBarHintAction: Equatable {
  case click(URL)
  case hover(StatusBarPopupRegion)
}

/// One place on the bar a hint stands for: a `#[link]` or `#[range]` run, or
/// the part of a popup span no such run covers.
struct StatusBarHintRegion: Equatable {
  /// The interactive span, across the bar's height.
  var rect: CGRect
  /// The span's visible text, the bounds the hover wash hugs. The hint's chip
  /// and its click point sit on it.
  var textBounds: CGRect
  var action: StatusBarHintAction
  /// The popup a pointer on this span opens, if any.
  var popup: StatusBarPopupRegion?

  /// Where committing the hint acts: the centre of its visible text.
  var point: CGPoint { CGPoint(x: textBounds.midX, y: textBounds.midY) }
}

struct StatusBarScreenInteractions {
  var screenFrame: CGRect
  var links: [(rect: CGRect, url: URL)]
  var popups: [StatusBarPopupRegion]
  /// The bar's hint regions (`OverlayPanel.statusBarHintRegions`), measured
  /// with the same layout as `links` and `popups`.
  var hints: [StatusBarHintRegion] = []
  /// The carousel runs a scroll steps, measured with the same layout.
  var cycles: [StatusBarCycleRegion] = []
}

/// One drawn status-bar run, in screen coordinates, for a letter search.
struct StatusBarLetterRun: Equatable {
  /// The glyphs. A pill run is its label; the padded cells are not searchable.
  var text: String
  /// The run's screen rect. A left-aligned run starts at `minX`. A centred
  /// run (the mode pill) draws `text` in the middle of the rect.
  var frame: CGRect
  var cellWidth: CGFloat
  var centered: Bool
}

/// The status bar on one screen: its glyphs and the interactive spans `f` hints.
struct StatusBarLetterSurface: Equatable {
  var screenFrame: CGRect
  var runs: [StatusBarLetterRun]
  var regions: [StatusBarHintRegion]
}

/// The status bar's click surface: one window per screen spanning the menu-bar
/// band, routed by normal Cocoa hit-testing — no CGEvent tap. Two jobs:
///
///   1. Swallow every click that lands in the band so a click on the bar never
///      falls through to the wallpaper ("click to show desktop") or the app
///      beneath it. This is why the whole band is covered, not just the links.
///   2. Open a `#[link=…]` run when the click lands on one (a real click, not a
///      drag).
///
/// It sits at `OverlayPanel.statusBarClickWindowLevel` (above the system
/// menu-bar level and the bar window) because macOS only delivers menu-bar-band
/// clicks to windows at or above that level. To avoid stealing the native menu
/// bar's own clicks, the window flips to click-through
/// (`ignoresMouseEvents = true`) and the bar window drops below the menu bar
/// whenever the auto-hidden menu bar is actually revealed under the pointer
/// (`OverlayPanel.startMenuBarRevealTracking`), so native wins then; when the
/// menu bar is folded away, the band is Flash's and the window swallows the
/// click. Hover feedback follows `StatusBarHoverState` instead.
final class StatusBarClickView: NSView {
  /// Screen-space origin of this view's click window, read dynamically by the
  /// callbacks wired once at panel creation.
  var bandOrigin: CGPoint = .zero

  /// Link sub-rects in this view's coordinate space, with their targets.
  var links: [(rect: CGRect, url: URL)] = []

  /// Replaces `links` only when the geometry or targets actually changed.
  func setLinks(_ next: [(rect: CGRect, url: URL)]) {
    guard
      links.count != next.count
        || !zip(links, next).allSatisfy({ $0.rect == $1.rect && $0.url == $1.url })
    else { return }
    links = next
  }

  private struct PopupDiagnosticKey: Equatable {
    var name: String
    var rect: CGRect
  }

  var popups: [StatusBarPopupRegion] = [] {
    didSet {
      guard !suppressingPopupDiagnostics else { return }
      let keys = popups.map { PopupDiagnosticKey(name: $0.name, rect: $0.rect) }
      guard keys != popupDiagnosticKeys else { return }
      popupDiagnosticKeys = keys
      let regions = popups.enumerated().map { index, popup in
        "\(index):\(StatusFormatDocument.stableID(popup.name)):\(NSStringFromRect(popup.rect)):\(popup.content.utf8.count)"
      }.joined(separator: ";")
      FlashLog.debug(
        "[statusbar] hover_regions_changed",
        fields: [
          "window": String(window?.windowNumber ?? 0),
          "popup_count": String(popups.count), "regions": regions,
        ],
        source: "core:StatusBarClickView.regions")
    }
  }
  private var popupDiagnosticKeys: [PopupDiagnosticKey] = []
  private var suppressingPopupDiagnostics = false
  private var hoverDiagnosticSignature: String?
  private var trackingDiagnosticBounds: CGRect?

  /// Updates popup bodies (`content`, `document`, `link`) in place when only
  /// payload content changed on an unchanged click-window geometry signature.
  func syncPopupBodies(from screenPopups: [StatusBarPopupRegion], band: CGRect) {
    suppressingPopupDiagnostics = true
    defer { suppressingPopupDiagnostics = false }
    var localIndex = 0
    for popup in screenPopups where band.intersects(popup.rect) {
      guard localIndex < popups.count, popups[localIndex].name == popup.name else { continue }
      if popups[localIndex].content != popup.content { popups[localIndex].content = popup.content }
      if popups[localIndex].document != popup.document {
        popups[localIndex].document = popup.document
      }
      if popups[localIndex].link != popup.link { popups[localIndex].link = popup.link }
      localIndex += 1
    }
  }

  /// Fired on `mouseEntered`. The overlay uses it to arm the menu-bar
  /// reveal probe only while the pointer is actually in the band, so the
  /// probe costs nothing in the steady state.
  var onPointerEntered: (() -> Void)?
  /// Asked before any hover response. False while the native menu bar owns
  /// the band (`StatusBarHoverState`). Hover must not rely on click-through to
  /// keep this view's `.activeAlways` tracking events away, so such an event
  /// washes nothing, opens nothing and leaves the cursor alone.
  var hoverPermitted: (() -> Bool)?

  /// Dispatches a named `#[range=user|<name>]` click (the `[statusbar.click]`
  /// action map). Set by the overlay from the AppDelegate's handler.
  var onStatusBarAction: ((String) -> Void)?
  /// Follows a `#[link=…]` URL through the overlay's `StatusLinkOpener`,
  /// the one place a status link is allowed or refused. Unset, a link opens
  /// nothing.
  var openLink: ((URL) -> Void)?
  /// Reports the popup under the pointer (or nil) and the pointer in screen
  /// coordinates. The popup hangs from its label, so moving along the label
  /// leaves it in place.
  var onPopupHover: ((StatusBarPopupRegion?, NSPoint) -> Void)?
  var onPopupClick: ((StatusBarPopupRegion, NSPoint) -> Void)?
  /// A committed left-click found a handler (a link or a named range
  /// action). The hovered popup has served its purpose, so it closes.
  var onLinkActivated: (() -> Void)?
  /// Reports the hovered link or popup run (view coordinates, nil when the
  /// pointer is over plain text or has left) so the bar can wash it.
  var onHoverHighlight: ((CGRect?) -> Void)?
  /// A scroll over a carousel run: step that carousel by this many items,
  /// positive for the next one.
  var onCycleStep: ((String, Int) -> Void)?

  /// Carousel sub-rects in this view's coordinate space, with the carousel
  /// each shows.
  var cycles: [StatusBarCycleRegion] = []
  private var cycleScroll = StatusBarCycleScroll()

  /// The wash follows the narrowest interactive span under the pointer. A
  /// whole-row popup — a feed row wraps its label, title, domain and arrow in
  /// one region so they share one preview — must not wash the entire row when
  /// the pointer sits on one of its links. The popup that opens is unaffected.
  static func hoverWashRect(link: CGRect?, popup: CGRect?) -> CGRect? {
    guard let popup else { return link }
    guard let link, link.width < popup.width else { return popup }
    return link
  }

  /// Window-space location of the in-flight `mouseDown`, used to tell a click
  /// from a drag: a link opens only if the pointer comes back up within
  /// `dragSlop` of where it went down. A drag (window-drag, selection sweep,
  /// a slip toward a menu) opens nothing — but is still swallowed.
  private var mouseDownLocation: NSPoint?
  private var rightMouseDownLocation: NSPoint?
  private var mouseDownURL: URL?
  private var rightMouseDownPopup: StatusBarPopupRegion?

  /// Movement past this (points) counts as a drag, not a click.
  static let dragSlop: CGFloat = 4

  /// Pure click-vs-drag test, exposed for unit testing.
  static func isClick(from down: NSPoint, to up: NSPoint) -> Bool {
    let dx = up.x - down.x
    let dy = up.y - down.y
    return (dx * dx + dy * dy) <= dragSlop * dragSlop
  }

  /// A scroll over a carousel run steps it by hand (`StatusBarCycleScroll`).
  /// A scroll anywhere else on the band is left alone.
  override func scrollWheel(with event: NSEvent) {
    let local = convert(event.locationInWindow, from: nil)
    guard let region = cycles.first(where: { $0.rect.contains(local) }) else {
      super.scrollWheel(with: event)
      return
    }
    let step = cycleScroll.advance(
      deltaY: event.scrollingDeltaY, phase: .init(event), at: event.timestamp)
    guard step != 0 else { return }
    onCycleStep?(region.key, step)
  }

  override func mouseDown(with event: NSEvent) {
    mouseDownLocation = event.locationInWindow
    let local = convert(event.locationInWindow, from: nil)
    // Only physical clicks reach here now. A hinted status-bar link is opened
    // straight from the hint's own URL (`activateStatusBarLink`) instead of
    // being replayed as a synthetic click into this window, so there is no
    // pending gesture to reconcile against whatever the bar published since.
    mouseDownURL = links.first(where: { $0.rect.contains(local) })?.url
    FlashLog.trace(
      "[statusbar] click_down at=\(local) links=\(links.count) popups=\(popups.count) "
        + "has_link=\(mouseDownURL != nil)")
  }

  override func mouseUp(with event: NSEvent) {
    defer {
      mouseDownLocation = nil
      mouseDownURL = nil
    }
    guard let start = mouseDownLocation,
      Self.isClick(from: start, to: event.locationInWindow)
    else {
      FlashLog.trace(
        "[statusbar] click_up dropped had_down=\(mouseDownLocation != nil) treated_as=drag")
      return
    }
    let url = mouseDownURL
    FlashLog.trace("[statusbar] click_up has_link=\(url != nil)")
    if let url {
      onLinkActivated?()
      activate(url: url)
    }
    // Non-link clicks are intentionally not forwarded (no super call): the band
    // is Flash's while the menu bar is folded, so the click stops here instead
    // of leaking to the wallpaper or the window underneath.
  }

  /// Follow a status-bar link: a `#[range=…]` action goes back to Flash, and
  /// anything else goes through the overlay's `StatusLinkOpener` (`openLink`),
  /// which opens it in the handling app when its scheme is allowed.
  func activate(url: URL) {
    if let action = FlashStatusBarRenderer.rangeActionName(from: url) {
      onStatusBarAction?(action)
      return
    }
    openLink?(url)
  }

  override func rightMouseDown(with event: NSEvent) {
    rightMouseDownLocation = event.locationInWindow
    let local = convert(event.locationInWindow, from: nil)
    rightMouseDownPopup = popups.first(where: { $0.rect.contains(local) })
  }

  override func rightMouseUp(with event: NSEvent) {
    defer {
      rightMouseDownLocation = nil
      rightMouseDownPopup = nil
    }
    guard let start = rightMouseDownLocation,
      Self.isClick(from: start, to: event.locationInWindow)
    else { return }
    guard let popup = rightMouseDownPopup else { return }
    let point = window?.convertPoint(toScreen: event.locationInWindow) ?? .zero
    onPopupClick?(popup, point)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas { removeTrackingArea(area) }
    addTrackingArea(
      NSTrackingArea(
        rect: bounds,
        options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited],
        owner: self,
        userInfo: nil))
    if trackingDiagnosticBounds != bounds {
      trackingDiagnosticBounds = bounds
      FlashLog.debug(
        "[statusbar] hover_tracking_updated",
        fields: ["window": String(window?.windowNumber ?? 0), "bounds": NSStringFromRect(bounds)],
        source: "core:StatusBarClickView.tracking")
    }
  }

  override func mouseMoved(with event: NSEvent) { updatePointer(at: event) }
  override func mouseEntered(with event: NSEvent) {
    onPointerEntered?()
    updatePointer(at: event)
  }
  override func mouseExited(with event: NSEvent) {
    let point = window?.convertPoint(toScreen: event.locationInWindow) ?? .zero
    logHover(event: "exited", popup: nil, overLink: false, point: point)
    onPopupHover?(nil, point)
    onHoverHighlight?(nil)
  }

  /// Update hover wash and popup preview without overriding the system cursor
  /// from the background.
  private func updatePointer(at event: NSEvent) {
    let point = window?.convertPoint(toScreen: event.locationInWindow) ?? .zero
    let kind = event.type == .mouseEntered ? "entered" : "moved"
    guard hoverPermitted?() ?? true else {
      logHover(event: kind, popup: nil, overLink: false, point: point, suppressed: true)
      return
    }
    let local = convert(event.locationInWindow, from: nil)
    let link = links.first(where: { $0.rect.contains(local) })
    let overLink = link != nil
    let popup = popups.first(where: { $0.rect.contains(local) })
    logHover(event: kind, popup: popup, overLink: overLink, point: point)
    onPopupHover?(popup, point)
    onHoverHighlight?(Self.hoverWashRect(link: link?.rect, popup: popup?.rect))
  }

  private func logHover(
    event: String, popup: StatusBarPopupRegion?, overLink: Bool, point: CGPoint,
    suppressed: Bool = false
  ) {
    let popupID = popup.map { StatusFormatDocument.stableID($0.name) } ?? "none"
    let signature = "\(popupID):\(overLink):\(window?.ignoresMouseEvents ?? false):\(suppressed)"
    guard event != "moved" || signature != hoverDiagnosticSignature else { return }
    hoverDiagnosticSignature = event == "exited" ? nil : signature
    FlashLog.debug(
      "[statusbar] hover_target_changed",
      fields: [
        "event": event, "popup_id": popupID, "over_link": String(overLink),
        "window": String(window?.windowNumber ?? 0),
        "ignores_mouse": String(window?.ignoresMouseEvents ?? false),
        "hover_suppressed": String(suppressed),
        "popup_count": String(popups.count),
        "content_bytes": String(popup?.content.utf8.count ?? 0),
        "pointer": NSStringFromPoint(point),
      ],
      source: "core:StatusBarClickView.hover")
  }
}

final class StatusBarClickPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  init() {
    super.init(
      contentRect: .zero,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    level = OverlayPanel.statusBarClickWindowLevel
    ignoresMouseEvents = false
    acceptsMouseMovedEvents = true
    // Off full-screen Spaces with the bar, so a full-screen app keeps the
    // clicks in its band.
    collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    contentView = StatusBarClickView(frame: .zero)
  }

  var clickView: StatusBarClickView { contentView as! StatusBarClickView }
}

/// The hover dwell before a terminal popup's child is forked: idle, or one
/// named popup waiting with its pending work item. One value, so a move that
/// arrives while the dwell is pending can only keep waiting or cancel it,
/// never present early.
enum StatusBarSpawnDwell {
  case idle
  case dwelling(name: String, work: DispatchWorkItem)

  var pendingName: String? {
    if case .dwelling(let name, _) = self { return name }
    return nil
  }

  /// Cancel the pending work, returning the popup it was waiting for.
  mutating func cancel() -> String? {
    guard case .dwelling(let name, let work) = self else { return nil }
    work.cancel()
    self = .idle
    return name
  }
}

/// The reveal probe's last verdict and the tracking cycle it belongs to.
struct MenuBarRevealProbeState: Equatable {
  var generation: UInt64 = 0
  var revealed = false
}

extension OverlayPanel {
  func statusPopupRects(
    raw: String, popupTexts: [String: String], font: NSFont, labelFrame: CGRect,
    alignment: CATextLayerAlignmentMode, barFrame: CGRect, panelFrame: CGRect
  ) -> [StatusBarPopupRegion] {
    statusPopupRects(
      raw: FlashStatusBarRenderer.segments(from: raw), popupTexts: popupTexts,
      font: font, labelFrame: labelFrame, alignment: alignment, barFrame: barFrame,
      panelFrame: panelFrame)
  }

  /// Hintable status spans ordered from left to right: the bar's actual
  /// interactive regions, so committing a hint does what a physical click
  /// there does. Every `#[link]` / `#[range]` run is one click region. A popup
  /// span contributes only its visible text that no such run covers — a popup
  /// wrapping several links (`Cld … Cdx …`) adds nothing between them, where a
  /// click would open nothing. `textBounds` maps a span to its visible text
  /// (the hover wash bounds); a span without visible text gets no hint.
  static func statusBarHintRegions(
    links: [(rect: CGRect, url: URL)],
    popups: [StatusBarPopupRegion],
    textBounds: (CGRect) -> CGRect?
  ) -> [StatusBarHintRegion] {
    func popup(at point: CGPoint) -> StatusBarPopupRegion? {
      popups.first { $0.rect.contains(point) }
    }
    var regions: [StatusBarHintRegion] = []
    for link in links {
      guard let text = textBounds(link.rect) else { continue }
      let point = CGPoint(x: text.midX, y: text.midY)
      regions.append(
        StatusBarHintRegion(
          rect: link.rect, textBounds: text, action: .click(link.url), popup: popup(at: point)))
    }
    for popup in popups {
      for piece in uncoveredSpans(of: popup.rect, by: links.map(\.rect)) {
        guard let text = textBounds(piece) else { continue }
        regions.append(
          StatusBarHintRegion(rect: piece, textBounds: text, action: .hover(popup), popup: popup))
      }
    }
    return regions.sorted {
      if abs($0.textBounds.minX - $1.textBounds.minX) >= 0.5 {
        return $0.textBounds.minX < $1.textBounds.minX
      }
      return $0.textBounds.minY < $1.textBounds.minY
    }
  }

  /// The horizontal pieces of `span` that none of `covers` overlaps.
  static func uncoveredSpans(of span: CGRect, by covers: [CGRect]) -> [CGRect] {
    let overlapping =
      covers
      .filter { $0.minY < span.maxY && $0.maxY > span.minY }
      .sorted { $0.minX < $1.minX }
    var pieces: [CGRect] = []
    var cursor = span.minX
    func piece(to end: CGFloat) {
      guard end - cursor >= 0.5 else { return }
      pieces.append(CGRect(x: cursor, y: span.minY, width: end - cursor, height: span.height))
    }
    for cover in overlapping where cover.maxX > cursor {
      piece(to: min(cover.minX, span.maxX))
      cursor = max(cursor, cover.maxX)
      if cursor >= span.maxX { break }
    }
    piece(to: span.maxX)
    return pieces
  }

  /// Screen-space hit regions for `#[popup=<name>]` spans. Content is already
  /// resolved by the status controller; measurement uses the exact fitted
  /// string rendered by the label, keeping hover geometry pixel-aligned.
  func statusPopupRects(
    raw: [FlashStatusTextSegment],
    popupTexts: [String: String],
    font: NSFont,
    labelFrame: CGRect,
    alignment: CATextLayerAlignmentMode,
    barFrame: CGRect,
    panelFrame: CGRect
  ) -> [StatusBarPopupRegion] {
    let (runs, totalWidth) = FlashStatusBarRenderer.popupRuns(
      from: raw, font: font, popupTexts: popupTexts)
    guard !runs.isEmpty else { return [] }
    let pad: CGFloat
    switch alignment {
    case .right:
      pad = max(0, labelFrame.width - totalWidth)
    case .center, .justified:
      pad = max(0, (labelFrame.width - totalWidth) / 2)
    default:
      pad = 0
    }
    return runs.map { run in
      StatusBarPopupRegion(
        rect: CGRect(
          x: panelFrame.minX + barFrame.minX + labelFrame.minX + pad + run.xOffset,
          y: panelFrame.minY + barFrame.minY,
          width: run.width,
          height: barFrame.height),
        name: run.name,
        content: run.content,
        document: run.document ?? statusBarPopupDocuments[run.name],
        link: run.link)
    }
  }

  /// Where a label's popup shows, hovered or pinned: horizontally centred on
  /// the span it hangs from (`StatusBarPopupRegion.anchor`), its top `offset`
  /// below the bar (spans cover the bar's height, so the span's bottom is the
  /// bar's), then clamped to the visible frame of the bar's display (including
  /// negative-origin secondary displays). Oversized content is clipped to that
  /// frame. The pointer plays no part, so moving along the label never moves
  /// the popup.
  static func statusBarPopupFrame(
    span: CGRect,
    popupSize: CGSize,
    visibleFrame: CGRect,
    offset: CGFloat
  ) -> CGRect {
    let width = min(max(1, popupSize.width), visibleFrame.width)
    let height = min(max(1, popupSize.height), visibleFrame.height)
    let x = min(
      max(span.midX - width / 2, visibleFrame.minX),
      visibleFrame.maxX - width)
    let top = min(span.minY - max(0, offset), visibleFrame.maxY)
    let y = max(visibleFrame.minY, top - height)
    return CGRect(x: x, y: y, width: width, height: height)
  }

  /// Natural popup geometry. Keep the measured text rect intact instead of
  /// rounding it independently: independent rounding leaves the spare fraction
  /// on the trailing edge, making nominally uniform padding visibly uneven.
  static func statusBarPopupLayout(
    textSize: CGSize,
    padding: CGFloat,
    borderWidth: CGFloat
  ) -> (popupSize: CGSize, labelFrame: CGRect) {
    let border = max(0, borderWidth)
    let inset = max(0, padding) + border
    let labelSize = CGSize(width: max(1, textSize.width), height: max(1, textSize.height))
    return (
      popupSize: CGSize(
        width: labelSize.width + inset * 2,
        height: labelSize.height + inset * 2),
      labelFrame: CGRect(origin: CGPoint(x: inset, y: inset), size: labelSize)
    )
  }

  func showStatusBarPopup(
    _ popup: StatusBarPopupRegion,
    at pointer: CGPoint,
    screenSnapshot snapshot: ScreenSnapshot = OverlayPanel.currentScreenSnapshot(),
    preservingContent: Bool = false
  ) {
    if statusPopupController.isContentSnapshot, !preservingContent {
      if statusPopupController.containsSnapshotAnchor(pointer) { return }
      statusPopupController.leaveAnchor()
    }
    // A terminal popup with no running session forks a PTY child on first
    // hover. Sweeping the pointer across the bar must not spawn one child per
    // span, so such a popup waits for a short dwell with the pointer still on
    // it before it is prepared; document popups and running sessions show
    // immediately as before. While the dwell is pending every further move
    // on that span keeps waiting: only the dwell's own work item presents.
    if statusBarTerminalNeedsSpawnHandler?(popup.name) == true {
      if statusBarSpawnDwell.pendingName == popup.name { return }
      _ = statusBarSpawnDwell.cancel()
      let work = DispatchWorkItem { [weak self] in
        guard let self, self.statusBarSpawnDwell.pendingName == popup.name else { return }
        self.statusBarSpawnDwell = .idle
        guard popup.rect.contains(NSEvent.mouseLocation) else { return }
        self.presentStatusBarPopup(
          popup, at: pointer, screenSnapshot: snapshot, preservingContent: preservingContent)
      }
      statusBarSpawnDwell = .dwelling(name: popup.name, work: work)
      DispatchQueue.main.asyncAfter(
        deadline: .now() + .milliseconds(Self.statusBarHoverDwellMs), execute: work)
      return
    }
    _ = statusBarSpawnDwell.cancel()
    presentStatusBarPopup(
      popup, at: pointer, screenSnapshot: snapshot, preservingContent: preservingContent)
  }

  /// Show `popup` now: the hover gate, the display, the terminal preparation
  /// and the preview. `showStatusBarPopup` decides whether this waits.
  private func presentStatusBarPopup(
    _ popup: StatusBarPopupRegion,
    at pointer: CGPoint,
    screenSnapshot snapshot: ScreenSnapshot,
    preservingContent: Bool
  ) {
    guard popup.name != statusPopupController.focusedName else {
      hideStatusBarPreview(reason: "focused_anchor")
      return
    }
    statusBarHoverGate = statusBarHoverGate.hovering(popup.name)
    guard statusBarHoverGate.permits(popup.name) else { return }
    // The popup shows on the display whose bar draws its label.
    let labelCentre = CGPoint(x: popup.anchor.midX, y: popup.anchor.midY)
    guard
      let screen = snapshot.screens.first(where: { $0.frame.contains(labelCentre) })
        ?? snapshot.screens.first(where: { $0.frame.intersects(popup.rect) })
    else {
      hideStatusBarPreview(reason: "screen_missing")
      return
    }
    if let current = statusPopupController.previewName, current != popup.name {
      hideStatusBarPreview(reason: "anchor_changed")
    }
    guard statusBarTerminalPrepareHandler?(popup.name, popup.link) ?? true else {
      hideStatusBarPreview(reason: "terminal_missing")
      return
    }
    statusPopupController.preview(
      popup, visibleFrame: screen.visibleFrame, style: popupStyle,
      font: NSFont.monospacedSystemFont(
        ofSize: Self.statusBarFontSize(overlayFontSize: CGFloat(overlayConfig.fontSize)),
        weight: .medium), preservingContent: preservingContent)
    activeStatusBarPopupName = statusPopupController.anchoredName
    activeStatusBarPopupContent = statusPopupController.anchoredContent
    activeStatusBarPopupVisibleFrame = screen.visibleFrame
  }

  /// Follow a hinted status-bar link directly.
  ///
  /// This used to arm the click view with the URL and then synthesize a click
  /// into the menu-bar band, hoping the event came back to Flash's own click
  /// window. That chain has several ways to break — the pointer warp wakes the
  /// native menu-bar reveal, the arming is matched by timestamp and proximity,
  /// and the click has to be delivered to a window in the menu-bar band — and
  /// when any link broke, the hint silently did nothing. The hint already
  /// carries the URL the user picked, so follow it. Re-publication of the bar
  /// in the meantime cannot change it either, which is what the arming was
  /// protecting in the first place. A URL goes through `statusLinkOpener`,
  /// the one place a status link is allowed or refused.
  func activateStatusBarLink(_ url: URL) {
    if let action = FlashStatusBarRenderer.rangeActionName(from: url) {
      statusBarActionHandler?(action)
      return
    }
    statusLinkOpener.follow(url)
  }

  func activateStatusBarPopup(
    _ popup: StatusBarPopupRegion, at pointer: CGPoint,
    screenSnapshot snapshot: ScreenSnapshot = OverlayPanel.currentScreenSnapshot()
  ) {
    guard statusPopupController.focusedName != popup.name else { return }
    _ = statusBarSpawnDwell.cancel()
    statusBarHoverGate = .ready
    presentStatusBarPopup(popup, at: pointer, screenSnapshot: snapshot, preservingContent: false)
    statusPopupController.focus()
  }

  /// Close the hovered popup because a left-click just ran a handler. The
  /// pointer stays where it is, so the gate keeps that popup shut until the
  /// pointer leaves its region; a pinned popup is left alone because it is no
  /// longer tied to hover.
  func dismissStatusBarPopupForClick() {
    guard let name = statusPopupController.previewName else { return }
    statusBarHoverGate = .dismissed(name)
    hideStatusBarPreview(reason: "link_click")
  }

  func hideStatusBarPreview(reason: String = "anchor_left") {
    _ = statusBarSpawnDwell.cancel()
    statusPopupController.dismissPreview(reason: reason)
    activeStatusBarPopupName = statusPopupController.anchoredName
  }

  func hideStatusBarPopup(reason: String = "overlay_hidden") {
    _ = statusBarSpawnDwell.cancel()
    statusPopupController.dismiss(reason: reason)
    activeStatusBarPopupName = nil
  }

  /// The bars `f` can reach, with the glyphs currently drawn on each.
  func statusBarLetterSurfaces() -> [StatusBarLetterSurface] {
    let surfaces = [primaryStatusBarSurface] + secondaryStatusBars
    return zip(statusBarInteractionsByScreen, surfaces).map { interactions, surface in
      StatusBarLetterSurface(
        screenFrame: interactions.screenFrame,
        runs: surface.letterRuns(panelFrame: statusBarWindow.frame),
        regions: interactions.hints)
    }
  }

  /// Route a hovered segment (screen coordinates) to the surface drawing it;
  /// every other surface hides its wash.
  func setStatusBarHoverHighlight(_ screenRect: CGRect?) {
    let origin = statusBarWindow.frame.origin
    for surface in [primaryStatusBarSurface] + secondaryStatusBars {
      let bar = surface.backgroundLayer.frame.offsetBy(dx: origin.x, dy: origin.y)
      if let screenRect, bar.intersects(screenRect) {
        surface.setHoverHighlight(screenRect.offsetBy(dx: -bar.minX, dy: -bar.minY))
      } else {
        surface.setHoverHighlight(nil)
      }
    }
  }

  /// Pool, position, and show one full-band click window per screen, each
  /// carrying the link runs that fall inside its band (in window-local
  /// coordinates). Keyed strictly on geometry and target identities so
  /// content-only refreshes (e.g. a closed 1 Hz calendar) never rebuild or
  /// reorder click windows.
  func syncStatusBarClickWindows(
    bandRects: [CGRect],
    links: [(rect: CGRect, url: URL)],
    popups: [StatusBarPopupRegion] = [],
    cycles: [StatusBarCycleRegion] = []
  ) {
    let signature = StatusBarClickSignature(
      bands: bandRects,
      links: links.map {
        .init(x: $0.rect.minX, y: $0.rect.minY, width: $0.rect.width, url: $0.url)
      },
      popups: popups.map {
        .init(
          x: $0.rect.minX, y: $0.rect.minY, width: $0.rect.width, anchorX: $0.anchor.minX,
          anchorWidth: $0.anchor.width, name: $0.name)
      },
      cycles: cycles)
    if signature == lastStatusBarClickSignature {
      for (window, band) in zip(statusBarClickWindows, bandRects) {
        window.clickView.syncPopupBodies(from: popups, band: band)
      }
      if statusPopupController.isVisible || statusBarSpawnDwell.pendingName != nil {
        refreshStatusBarPopup(popups: popups, links: links, at: NSEvent.mouseLocation)
      }
      return
    }
    lastStatusBarClickSignature = signature

    while statusBarClickWindows.count > bandRects.count {
      statusBarClickWindows.removeLast().orderOut(nil)
    }
    while statusBarClickWindows.count < bandRects.count {
      let window = StatusBarClickPanel()
      window.sharingType = CaptureSharing.sharingType(hidden: hidesFromCapture)
      wireStatusBarClickView(window.clickView)
      statusBarClickWindows.append(window)
    }
    for (window, band) in zip(statusBarClickWindows, bandRects) {
      if window.level != OverlayPanel.statusBarClickWindowLevel {
        window.level = OverlayPanel.statusBarClickWindowLevel
      }
      if window.frame != band {
        window.setFrame(band, display: false)
      }
      let view = window.clickView
      let targetViewFrame = NSRect(origin: .zero, size: band.size)
      if view.frame != targetViewFrame {
        view.frame = targetViewFrame
      }
      view.bandOrigin = band.origin
      view.setLinks(
        links.compactMap { link in
          guard band.intersects(link.rect) else { return nil }
          let local = CGRect(
            x: link.rect.minX - band.minX,
            y: link.rect.minY - band.minY,
            width: link.rect.width,
            height: link.rect.height)
          return (rect: local, url: link.url)
        })
      view.popups = popups.compactMap { popup in
        guard band.intersects(popup.rect) else { return nil }
        return popup.offsetBy(dx: -band.minX, dy: -band.minY)
      }
      view.cycles = cycles.compactMap { cycle in
        guard band.intersects(cycle.rect) else { return nil }
        return cycle.offsetBy(dx: -band.minX, dy: -band.minY)
      }
      if !window.isVisible {
        window.orderFrontRegardless()
      }
    }
    // A content/config refresh does not generate mouseMoved for a stationary
    // pointer. Re-hit-test now so an open popup updates immediately.
    refreshStatusBarPopup(popups: popups, links: links, at: NSEvent.mouseLocation)
    // The probe normally arms on hover, but if the pointer is already parked
    // in the band when the windows (re)appear no `mouseEntered` will fire —
    // catch that case here.
    if Self.pointerIsInMenuBarBand(bandHeight: Self.mainDisplayMenuBarBandHeight()) {
      startMenuBarRevealTracking()
    }
  }

  /// Point one click window's view at this panel once on panel creation: its
  /// hover, popup and action handlers read `view.bandOrigin` and panel
  /// handlers dynamically so resizes and refreshes allocate no closures.
  func wireStatusBarClickView(_ view: StatusBarClickView) {
    view.onPointerEntered = { [weak self] in self?.startMenuBarRevealTracking() }
    view.hoverPermitted = { [weak self] in self?.statusBarHover.permitsHover ?? true }
    view.onStatusBarAction = { [weak self] action in self?.statusBarActionHandler?(action) }
    view.openLink = { [weak self] url in _ = self?.statusLinkOpener.follow(url) }
    view.onLinkActivated = { [weak self] in self?.dismissStatusBarPopupForClick() }
    view.onPopupClick = { [weak self, weak view] popup, point in
      guard let self, let origin = view?.bandOrigin else { return }
      self.activateStatusBarPopup(popup.offsetBy(dx: origin.x, dy: origin.y), at: point)
    }
    view.onPopupHover = { [weak self, weak view] popup, point in
      guard let self else { return }
      if let popup, let origin = view?.bandOrigin {
        self.showStatusBarPopup(popup.offsetBy(dx: origin.x, dy: origin.y), at: point)
      } else {
        if self.statusPopupController.containsSnapshotAnchor(point) { return }
        self.statusBarHoverGate = .ready
        self.statusPopupController.leaveAnchor()
        self.activeStatusBarPopupName = self.statusPopupController.anchoredName
      }
    }
    view.onHoverHighlight = { [weak self, weak view] rect in
      guard let self else { return }
      let origin = view?.bandOrigin ?? .zero
      self.setStatusBarHoverHighlight(rect?.offsetBy(dx: origin.x, dy: origin.y))
    }
    view.onCycleStep = { [weak self] key, step in self?.statusBarCycleStepHandler?(key, step) }
  }

  /// Re-hit-test live status content, including the wash under a stationary
  /// pointer. An open popup updates in place, still hanging from its label.
  func refreshStatusBarPopup(
    popups: [StatusBarPopupRegion],
    links: [(rect: CGRect, url: URL)] = [],
    at pointer: CGPoint,
    screenSnapshot: ScreenSnapshot = OverlayPanel.currentScreenSnapshot()
  ) {
    statusPopupController.refresh(popups) { anchor in
      let centre = CGPoint(x: anchor.midX, y: anchor.midY)
      return screenSnapshot.screens.first { $0.frame.contains(centre) }?.visibleFrame
        ?? screenSnapshot.screens.first { $0.frame.intersects(anchor) }?.visibleFrame
    }
    activeStatusBarPopupName = statusPopupController.anchoredName
    activeStatusBarPopupContent = statusPopupController.anchoredContent
    hitTestStatusBarHover(popups: popups, links: links, at: pointer, screenSnapshot: screenSnapshot)
  }

  /// Answer a pointer that may not have moved, as a hover event would: after
  /// a content refresh, or once the native menu bar folds away.
  func hitTestStatusBarHover(
    popups: [StatusBarPopupRegion],
    links: [(rect: CGRect, url: URL)],
    at pointer: CGPoint,
    screenSnapshot: ScreenSnapshot = OverlayPanel.currentScreenSnapshot()
  ) {
    if statusPopupController.containsSnapshotAnchor(pointer) { return }
    let permitted = statusBarHover.permitsHover
    let popup = permitted ? popups.first(where: { $0.rect.contains(pointer) }) : nil
    let link = permitted ? links.first(where: { $0.rect.contains(pointer) }) : nil
    setStatusBarHoverHighlight(
      StatusBarClickView.hoverWashRect(link: link?.rect, popup: popup?.rect))
    if let popup {
      showStatusBarPopup(popup, at: pointer, screenSnapshot: screenSnapshot)
    } else {
      statusBarHoverGate = .ready
      statusPopupController.leaveAnchor()
      activeStatusBarPopupName = statusPopupController.anchoredName
    }
  }

  /// Tear down every click window (bar hidden).
  func hideStatusBarClickWindows() {
    lastModeBadgeLayoutStamp = nil
    stopMenuBarRevealTracking()
    hideStatusBarPreview()
    if !statusPopupController.presentation.isStandalone { hideStatusBarPopup() }
    guard !statusBarClickWindows.isEmpty || lastStatusBarClickSignature != nil else { return }
    for window in statusBarClickWindows { window.orderOut(nil) }
    statusBarClickWindows.removeAll()
    lastStatusBarClickSignature = nil
  }

  // MARK: Reveal-aware yielding

  /// Serial queue the reveal probe runs on. The pointer checks are
  /// thread-safe C calls (`CGEvent(source:)`, `CGDisplayBounds`) and stay off
  /// the main run loop; the window-list read hops to main through
  /// `WindowSnapshot.windowList`, and only while the pointer is in the band.
  /// `.userInitiated` to match its `system` priority: the probe's lateness
  /// is the bar failing to step aside under the pointer.
  private static let menuBarRevealProbeQueue = DispatchQueue(
    label: "flash.status_bar.reveal", qos: .userInitiated)
  static let menuBarRevealClientID = "core:menu_bar_reveal"
  static let menuBarRevealIntervalMs = 80

  /// The bar window and its click windows both outrank the native menu bar, so
  /// they must step aside while it is actually revealed under the pointer —
  /// otherwise reaching for the top edge would show nothing. Poll on a short
  /// cadence and flip `ignoresMouseEvents` plus the bar's window level:
  /// revealed → click-through and bar lowered (native wins); folded → bar back
  /// on top and the windows catching. The probe runs only while the pointer is
  /// near the band (armed by `mouseEntered`, self-stopping otherwise), and hops
  /// to main only when the state flips. Call on the main thread.
  func startMenuBarRevealTracking() {
    if !menuBarRevealProbeArmed {
      FlashLog.debug(
        "[statusbar] menu_reveal_tracking_started", source: "core:StatusLinks.menuReveal")
    }
    // Every start is a new tracking cycle: a stop a previous tick queued, or
    // a verdict it was still delivering, belongs to the old one and is
    // dropped, so a pointer that re-entered the band keeps its probe.
    menuBarRevealProbeArmed = true
    menuBarRevealGeneration &+= 1
    let generation = menuBarRevealGeneration
    let bandHeight = Self.mainDisplayMenuBarBandHeight()
    PollScheduler.shared.register(
      Self.menuBarRevealClientID, everyMs: Self.menuBarRevealIntervalMs, priority: .system,
      on: Self.menuBarRevealProbeQueue
    ) { [weak self] in self?.probeMenuBarReveal(generation: generation, bandHeight: bandHeight) }
  }

  /// `ifGeneration` is the cycle a probe tick asked from; a stop from a cycle
  /// already left is dropped. Without it, this is the owner stopping.
  func stopMenuBarRevealTracking(ifGeneration generation: UInt64? = nil) {
    if let generation, !(menuBarRevealProbeArmed && generation == menuBarRevealGeneration) {
      return
    }
    if menuBarRevealProbeArmed {
      FlashLog.debug(
        "[statusbar] menu_reveal_tracking_stopped", source: "core:StatusLinks.menuReveal")
    }
    menuBarRevealProbeArmed = false
    PollScheduler.shared.unregister(Self.menuBarRevealClientID)
    // Leave the windows catching and the bar on top (the defaults) so a stale
    // click-through or yielded state can't survive a hide/show.
    for window in statusBarClickWindows where window.ignoresMouseEvents {
      window.ignoresMouseEvents = false
    }
    setStatusBarYieldsToNativeMenuBar(false)
    // Teardown, or the pointer already left the band: the next hover event
    // hit-tests for itself, so the fold needs no resume here.
    updateStatusBarHover(nativeMenuBarRevealed: false)
  }

  /// One probe tick, on the probe queue, for the cycle it was armed under.
  private func probeMenuBarReveal(generation: UInt64, bandHeight: CGFloat) {
    if menuBarRevealProbeState.generation != generation {
      menuBarRevealProbeState = MenuBarRevealProbeState(generation: generation)
    }
    let pointerNearBand = Self.pointerIsInMenuBarBand(bandHeight: bandHeight)
    let revealed =
      pointerNearBand
      && Self.nativeMenuBarIsRevealed(
        mainScreenWidth: CGDisplayBounds(CGMainDisplayID()).width)
    let changed = revealed != menuBarRevealProbeState.revealed
    menuBarRevealProbeState.revealed = revealed
    if changed {
      DispatchQueue.main.async { [weak self] in
        self?.nativeMenuBarRevealDidChange(revealed, generation: generation)
      }
    }
    if !pointerNearBand && !revealed {
      // Pointer left the band with the menu bar folded: nothing to watch.
      // `mouseEntered` re-arms on the next hover.
      DispatchQueue.main.async { [weak self] in
        self?.stopMenuBarRevealTracking(ifGeneration: generation)
      }
    }
  }

  /// Apply one reveal verdict from the probe, on the main thread: clicks and
  /// the bar's level go to the native menu bar, and so does hover — whatever
  /// hover feedback the reveal lands on is cleared, and a fold re-hit-tests
  /// the pointer where it rests.
  func nativeMenuBarRevealDidChange(
    _ revealed: Bool, generation: UInt64? = nil, pointer: CGPoint = NSEvent.mouseLocation
  ) {
    // A verdict from a cycle already left — the probe was stopped, or the
    // band re-entered since — would yield the bar with no probe to fold it.
    if let generation, !(menuBarRevealProbeArmed && generation == menuBarRevealGeneration) {
      return
    }
    for window in statusBarClickWindows where window.ignoresMouseEvents != revealed {
      window.ignoresMouseEvents = revealed
    }
    setStatusBarYieldsToNativeMenuBar(revealed)
    FlashLog.debug(
      "[statusbar] menu_reveal_changed",
      fields: [
        "revealed": String(revealed),
        "click_windows": String(statusBarClickWindows.count),
      ],
      source: "core:StatusLinks.menuReveal")
    if revealed { statusBarNativeMenuDidReveal() }
    if updateStatusBarHover(nativeMenuBarRevealed: revealed) == .resume {
      hitTestStatusBarHover(
        popups: statusBarInteractionsByScreen.flatMap(\.popups),
        links: statusBarInteractionsByScreen.flatMap(\.links), at: pointer)
    }
  }

  func statusBarNativeMenuDidReveal() {
    hideStatusBarPreview(reason: "native_menu_revealed")
    if !statusPopupController.presentation.isStandalone {
      hideStatusBarPopup(reason: "native_menu_revealed")
    }
  }

  /// Slack below the measured status bar band so a pointer resting on its
  /// bottom border stays tracked while browser tab strips right below it stop
  /// triggering the reveal probe.
  static let menuBarRevealBandMargin: CGFloat = 2

  /// The measured status bar height on the main display (where the auto-hidden
  /// native menu bar reveals). Read on the main thread from the current screen
  /// snapshot so background probe ticks need only CG calls.
  static func mainDisplayMenuBarBandHeight(
    snapshot: ScreenSnapshot = OverlayPanel.currentScreenSnapshot()
  ) -> CGFloat {
    let height =
      snapshot.mainFrame.map { snapshot.statusBarHeight(forScreenFrame: $0) }
      ?? snapshot.nativeStatusBarFallbackHeight
    return height > 0 ? height : 24
  }

  /// Pure geometry check for whether `pointer` (CG top-left global coords) sits
  /// inside the main display's menu-bar reveal band (`bandHeight + 2 pt`).
  static func pointerIsInMenuBarBand(
    pointer: CGPoint, mainBounds main: CGRect, bandHeight: CGFloat
  ) -> Bool {
    let limit = main.minY + max(0, bandHeight) + menuBarRevealBandMargin
    return pointer.y >= main.minY && pointer.y <= limit
      && pointer.x >= main.minX && pointer.x <= main.maxX
  }

  /// True while the pointer sits in the top band of the main display — the
  /// only place the auto-hidden menu bar can reveal. Thread-safe (CG calls
  /// only; `CGEvent` locations use a top-left global origin, so the band is
  /// small y).
  static func pointerIsInMenuBarBand(bandHeight: CGFloat) -> Bool {
    guard let pointer = CGEvent(source: nil)?.location else { return false }
    let main = CGDisplayBounds(CGMainDisplayID())
    return pointerIsInMenuBarBand(pointer: pointer, mainBounds: main, bandHeight: bandHeight)
  }

  /// True when the window server has an on-screen window at the main-menu level
  /// spanning the top of the main display — i.e. the menu bar is revealed.
  /// Matches by level + bounds only (no window-title read), so it needs no
  /// Screen Recording permission.
  static func nativeMenuBarIsRevealed(mainScreenWidth: CGFloat) -> Bool {
    guard
      let bars = WindowSnapshot.readMenuBarWindowBounds([.optionOnScreenOnly])
    else { return false }
    for bounds in bars {
      // CGWindow bounds use a top-left global origin: a revealed menu bar sits
      // flush at the top (y ~ 0) and spans most of the main display.
      if bounds.minY <= 1, bounds.width >= mainScreenWidth * 0.6 { return true }
    }
    return false
  }
}

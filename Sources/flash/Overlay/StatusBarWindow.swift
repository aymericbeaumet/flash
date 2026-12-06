import AppKit
import QuartzCore

/// The persistent status bar's own window. Its frame is the tight union of the
/// painted status-bar bands (so it never overlaps app windows below the bar),
/// is transparent and click-through, and is ordered above the native menu bar and
/// its extras, so a reveal Flash did not ask for (a menu key equivalent
/// flashing its title, Flash itself becoming active, a wake) slides those
/// windows down *behind* the bar instead of painting over it. A reveal under
/// the pointer is the exception and lowers the bar; see
/// `OverlayPanel.setStatusBarYieldsToNativeMenuBar`. It never covers a
/// full-screen app: it is not a full-screen auxiliary, so a native full-screen
/// Space leaves it out, and it hides while the frontmost app is full screen
/// (`FullScreenPresentationObserver`).
final class StatusBarWindow: NSPanel {
  let contentLayer = CALayer()

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  /// The bar intentionally sits in the top menu-bar band (above `visibleFrame`),
  /// including while temporarily yielded below the native menu bar. Do not let
  /// AppKit push it down below the menu bar on resize or display changes.
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    frameRect
  }

  init(frame: NSRect) {
    super.init(
      contentRect: frame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false)
    level = OverlayPanel.statusBarWindowLevel
    collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    animationBehavior = .none
    ignoresMouseEvents = true
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
    view.wantsLayer = true
    view.layer = contentLayer
    contentLayer.frame = view.bounds
    contentLayer.actions = OverlayPanel.noActions
    contentView = view
  }
}

extension OverlayPanel {
  /// The tight window frame covering all painted status-bar bands (unioned from
  /// `.null`). Keeps `StatusBarWindow` strictly over the top strip rather than
  /// covering the full display.
  static func statusBarWindowFrame(for bands: [CGRect]) -> CGRect {
    var union = CGRect.null
    for band in bands where !band.isEmpty {
      union = union.union(band)
    }
    return union.isNull ? .zero : union
  }

  /// Idempotent `StatusBarWindow` frame + layer sync.
  func applyStatusBarWindowFrame(_ frame: CGRect) {
    guard !frame.isEmpty, statusBarWindow.frame != frame else { return }
    statusBarWindow.setFrame(frame, display: false)
    statusBarWindow.contentView?.frame = NSRect(origin: .zero, size: frame.size)
    statusBarWindow.contentLayer.frame = statusBarWindow.contentView?.bounds ?? .zero
  }

  static func statusBarWindowLevel(yieldingToNativeMenuBar yields: Bool) -> NSWindow.Level {
    yields ? statusBarYieldedWindowLevel : statusBarWindowLevel
  }

  /// Host the bar layers in the status-bar window and order it with the bar's
  /// visibility. The layers are parented nowhere else, so transient overlay
  /// renders that rebuild `contentLayer.sublayers` can never detach the bar.
  func syncStatusBarWindow(forceOrderFront: Bool = false) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    guard modeSurface.barVisible else {
      statusBarWindow.contentLayer.sublayers = nil
      if statusBarWindow.isVisible { statusBarWindow.orderOut(nil) }
      return
    }
    let layers: [CALayer] = [modeBadgeLayer] + secondaryStatusBars.map(\.backgroundLayer)
    let hosted = statusBarWindow.contentLayer.sublayers ?? []
    let sublayersChanged =
      hosted.count != layers.count || !zip(hosted, layers).allSatisfy({ $0 === $1 })
    if sublayersChanged {
      statusBarWindow.contentLayer.sublayers = layers
    }
    let levelChanged = applyStatusBarWindowLevel()
    if forceOrderFront || !statusBarWindow.isVisible || levelChanged || sublayersChanged {
      statusBarWindow.orderFrontRegardless()
    }
  }

  /// Lower the bar below the native menu bar while the reveal probe sees it
  /// revealed under the pointer, so the native menus show and take the click;
  /// restore the elevated level as soon as it folds away again.
  func setStatusBarYieldsToNativeMenuBar(_ yields: Bool) {
    guard statusBarYieldsToNativeMenuBar != yields else { return }
    statusBarYieldsToNativeMenuBar = yields
    _ = applyStatusBarWindowLevel()
    statusBarDidChange?()
  }

  @discardableResult
  func applyStatusBarWindowLevel() -> Bool {
    let target = Self.statusBarWindowLevel(yieldingToNativeMenuBar: statusBarYieldsToNativeMenuBar)
    if statusBarWindow.level != target {
      statusBarWindow.level = target
      return true
    }
    return false
  }
}

extension OverlayPanel {
  /// What the bar window and its layers look like right now, for the HTTP
  /// inspector: enough to tell a bar that is drawn but not shown (window
  /// hidden, occluded, lowered, layers detached, text faded or never drawn)
  /// from a bar whose model is empty.
  func statusBarDiagnostics() -> [String: Any] {
    func opacity(_ layer: CALayer) -> Double {
      Double(layer.presentation()?.opacity ?? layer.opacity)
    }
    func rect(_ r: CGRect) -> [Double] {
      [Double(r.minX), Double(r.minY), Double(r.width), Double(r.height)]
    }
    let surface = primaryStatusBarSurface
    let background = surface.backgroundLayer
    let runs = surface.runDiagnostics()
    let hintSnapshot: String
    switch statusBarHintSnapshot {
    case .live: hintSnapshot = "live"
    case .held: hintSnapshot = "held"
    }
    return [
      "bar_visible": modeSurface.barVisible,
      "badge_text": modeSurface.label,
      "badge_style": String(describing: modeSurface.style),
      "hint_snapshot": hintSnapshot,
      "yields_to_native_menu_bar": statusBarYieldsToNativeMenuBar,
      "document_runs": statusBarModel.document.runs.count,
      "window": [
        "visible": statusBarWindow.isVisible,
        "occlusion_visible": statusBarWindow.occlusionState.contains(.visible),
        "on_active_space": statusBarWindow.isOnActiveSpace,
        "level": statusBarWindow.level.rawValue,
        "alpha": Double(statusBarWindow.alphaValue),
        "frame": rect(statusBarWindow.frame),
        "hosted_layers": statusBarWindow.contentLayer.sublayers?.count ?? 0,
      ],
      "background": [
        "attached": background.superlayer === statusBarWindow.contentLayer,
        "hidden": background.isHidden,
        "opacity": opacity(background),
        "frame": rect(background.frame),
      ],
      "render": [
        "visible": surface.lastRenderStats.visible,
        "changed": surface.lastRenderStats.changed,
      ],
      "runs": runs,
    ]
  }
}

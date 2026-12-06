import AppKit
import FlashCore
import QuartzCore

struct ActiveWindowBorderStyle: Equatable {
  var color: CGColor
  var lineWidth: CGFloat
  var glow: Bool
}

struct ActiveWindowBorderRenderState: Equatable {
  var targetFrame: CGRect
  var clippedTarget: CGRect
  var panelFrame: CGRect
  var style: ActiveWindowBorderStyle
  var scale: CGFloat
}

/// Active-window border ("we're focused here"). The frame is supplied by
/// `AppDelegate` from `AppMonitor`'s focused-window frame and re-painted
/// whenever AX fires a window-move/resize. The colour is not supplied: it is
/// derived from `modeSurface.style`, the same value the status-bar pill is painted
/// from, and re-derived whenever that changes, so the border and the pill can
/// never show different modes.
extension OverlayPanel {
  /// Border stroke style per badge style: a thin green stroke in normal, a thin
  /// mauve one in command, a thin violet one in hyper (the mode-badge accents),
  /// and a thicker, softly-glowing blue one in insert. Normal, command and
  /// hyper share insert's outer edge — only insert grows inward (see
  /// `activeWindowBorderLocalRect`).
  static func activeWindowBorderStyle(
    for badgeStyle: OverlayModeBadgeStyle,
    sizeOverride: Double = 0,
    colorOverride: CGColor? = nil
  ) -> ActiveWindowBorderStyle {
    var style: ActiveWindowBorderStyle
    switch badgeStyle {
    case .normal: style = .init(color: nordAuroraGreenCG, lineWidth: 1, glow: false)
    case .insert: style = .init(color: nordFrost2CG, lineWidth: 2, glow: true)
    case .command: style = .init(color: nordAuroraPurpleCG, lineWidth: 1, glow: false)
    case .hyper: style = .init(color: hyperPurpleCG, lineWidth: 1, glow: false)
    case .hold: style = .init(color: nordAuroraYellowCG, lineWidth: 1, glow: false)
    case .visual: style = .init(color: nordAuroraRedCG, lineWidth: 1, glow: false)
    case .layer: style = .init(color: nordAuroraOrangeCG, lineWidth: 1, glow: false)
    }
    // `[overlay] window_border_size` / `window_border_color` apply across
    // every mode; the defaults (0 / nil) keep the per-mode identity above.
    if sizeOverride > 0 { style.lineWidth = sizeOverride }
    if let colorOverride { style.color = colorOverride }
    return style
  }

  /// The style for the badge currently shown, with `[overlay]` overrides.
  var activeWindowBorderStyle: ActiveWindowBorderStyle {
    Self.activeWindowBorderStyle(
      for: modeSurface.style, sizeOverride: overlayConfig.windowBorderSize,
      colorOverride: currentResolvedPalette().windowBorderColorOverride)
  }

  /// Record the status bar bands just painted (screen coordinates; empty
  /// while the bar is hidden) and re-stroke a shown border that must now
  /// clear a different band.
  func setStatusBarPaintedBands(_ bands: [CGRect]) {
    guard bands != statusBarPaintedBands else { return }
    statusBarPaintedBands = bands
    restyleActiveWindowBorder()
  }

  /// Re-stroke a shown border after the badge style or border config changed.
  func restyleActiveWindowBorder() {
    guard let activeWindowBorderFrame else { return }
    setActiveWindowBorder(around: activeWindowBorderFrame)
  }

  /// Update the focus border layer's geometry and stroke in place for
  /// `panelFrame`, without mutating `contentLayer.sublayers` or ordering the
  /// window (called by `renderModeSurface` / `renderPersistentContent` right
  /// before they attach the layer and order the panel once).
  func syncActiveWindowBorderStyle(panelFrame: CGRect) {
    guard let targetFrame = activeWindowBorderFrame else { return }
    let state = activeWindowBorderRenderState(for: targetFrame, panelFrame: panelFrame)
    guard lastActiveWindowBorderState != state || activeWindowBorderLayer.path == nil else {
      return
    }
    applyActiveWindowBorderGeometry(state: state)
  }

  private func activeWindowBorderRenderState(
    for targetFrame: CGRect, panelFrame: CGRect
  ) -> ActiveWindowBorderRenderState {
    ActiveWindowBorderRenderState(
      targetFrame: targetFrame,
      clippedTarget: Self.activeWindowBorderTarget(targetFrame, clearing: statusBarPaintedBands),
      panelFrame: panelFrame,
      style: activeWindowBorderStyle,
      scale: Self.scaleForScreen(containing: targetFrame))
  }

  private func applyActiveWindowBorderGeometry(state: ActiveWindowBorderRenderState) {
    let color = state.style.color
    let lineWidth = state.style.lineWidth
    let local = Self.activeWindowBorderLocalRect(
      targetFrame: state.clippedTarget,
      panelFrame: state.panelFrame,
      lineWidth: lineWidth)
    // Snap to the pixel grid of the screen the window is actually on. Using the
    // main screen's scale mis-snaps a window on a secondary display with a
    // different backing scale, producing a blurry / half-pixel border.
    let snapped = Self.snap(local, scale: state.scale)
    let path = CGMutablePath()
    path.addRoundedRect(in: snapped, cornerWidth: 4, cornerHeight: 4)
    activeWindowBorderLayer.frame = contentLayer.bounds
    activeWindowBorderLayer.path = path
    activeWindowBorderLayer.strokeColor = color
    activeWindowBorderLayer.fillColor = NSColor.clear.cgColor
    activeWindowBorderLayer.lineWidth = lineWidth
    // Soft, static glow (insert mode): a zero-offset shadow tinted with the
    // stroke color makes the border read as gently lit, without animating.
    if state.style.glow {
      activeWindowBorderLayer.shadowColor = color
      activeWindowBorderLayer.shadowOffset = .zero
      activeWindowBorderLayer.shadowRadius = 2
      activeWindowBorderLayer.shadowOpacity = 0.3
    } else {
      activeWindowBorderLayer.shadowOpacity = 0
    }
    lastActiveWindowBorderState = state
    activeWindowBorderRenderCount &+= 1
  }

  func setActiveWindowBorder(around targetFrame: CGRect?) {
    guard let targetFrame, !targetFrame.isNull, targetFrame.width > 0, targetFrame.height > 0 else {
      guard
        activeWindowBorderFrame != nil || lastActiveWindowBorderState != nil
          || activeWindowBorderLayer.path != nil || activeWindowBorderLayer.superlayer != nil
      else { return }
      activeWindowBorderToken &+= 1
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      defer { CATransaction.commit() }
      activeWindowBorderFrame = nil
      lastActiveWindowBorderState = nil
      activeWindowBorderLayer.path = nil
      var sublayers = contentLayer.sublayers ?? []
      sublayers.removeAll { $0 === activeWindowBorderLayer }
      contentLayer.sublayers = sublayers
      orderOutIfNoPersistentContent()
      return
    }

    let panelFrame = ensurePanelFrame()
    let state = activeWindowBorderRenderState(for: targetFrame, panelFrame: panelFrame)
    let stateMatches = lastActiveWindowBorderState == state && activeWindowBorderLayer.path != nil
    let attachedAtBottom = contentLayer.sublayers?.first === activeWindowBorderLayer
    if stateMatches && attachedAtBottom && isVisible {
      return
    }

    activeWindowBorderToken &+= 1
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    activeWindowBorderFrame = targetFrame
    if !stateMatches {
      applyActiveWindowBorderGeometry(state: state)
    }

    if !attachedAtBottom {
      var sublayers = contentLayer.sublayers ?? []
      // The focus stroke is background chrome. Keep every transient Flash
      // surface (command prompt, candidates, alerts, status bar) above it so a
      // target-window edge that crosses one of those surfaces never paints
      // through the foreground UI.
      sublayers.removeAll { $0 === activeWindowBorderLayer }
      sublayers.insert(activeWindowBorderLayer, at: 0)
      contentLayer.sublayers = sublayers
    }
    if !isVisible {
      orderFrontRegardless()
    }
  }

  /// Re-attach the active-window border behind a freshly rebuilt sublayer stack
  /// when it's currently shown (`path != nil`). Transient overlays (hints,
  /// `displayAlert`, `displayBanner`) rebuild `contentLayer.sublayers` from
  /// scratch, so without this a toast blanks the colored focus border until the
  /// next window move re-draws it. Inserting at index zero is the z-order
  /// contract: Flash's interactive/transient UI must always remain fully above
  /// the window-focus chrome.
  func appendActiveWindowBorderLayerIfNeeded(to sublayers: inout [CALayer]) {
    guard activeWindowBorderFrame != nil else { return }
    sublayers.removeAll { $0 === activeWindowBorderLayer }
    sublayers.insert(activeWindowBorderLayer, at: 0)
  }

  /// Position the stroke fully *inside* the target window so the border reads as
  /// painted ON the window rather than wrapped AROUND it.
  ///
  /// The stroke is centered on the path, so the OUTER edge sits at
  /// `pathInset − lineWidth/2`. To keep that outer edge at a fixed `outerInset`
  /// inside the window edge — identical in normal (1px) and insert (3px) — while
  /// only the INNER edge grows with `lineWidth`, the path inset is
  /// `outerInset + lineWidth/2`. (For the historical 2px width this equals the
  /// old `inset = lineWidth`.) The outer inset also keeps the border from
  /// spilling onto an adjacent display when the window is flush to a boundary.
  static func activeWindowBorderLocalRect(
    targetFrame: CGRect,
    panelFrame: CGRect,
    lineWidth: CGFloat,
    outerInset: CGFloat = 1
  ) -> CGRect {
    let inset = outerInset + lineWidth / 2
    return CGRect(
      x: targetFrame.minX - panelFrame.minX + inset,
      y: targetFrame.minY - panelFrame.minY + inset,
      width: max(0, targetFrame.width - inset * 2),
      height: max(0, targetFrame.height - inset * 2))
  }

  /// The part of a window the border outlines: its frame, cut off at the
  /// bottom of any status bar band it runs under, so the stroke (drawn inside
  /// the outline) is never covered by the bar painted above it. A window flush
  /// with a band's bottom edge, or clear of it, is outlined whole; one wholly
  /// under a band has nothing left to outline.
  static func activeWindowBorderTarget(_ frame: CGRect, clearing bands: [CGRect]) -> CGRect {
    var target = frame
    for band in bands
    where band.minX < target.maxX && band.maxX > target.minX && band.minY < target.maxY
      && band.maxY > target.minY
    {
      target.size.height = max(0, band.minY - target.minY)
    }
    return target
  }

  /// Backing scale of the screen the window sits on (by center, then by largest
  /// overlap), so the border snaps to the right pixel grid on multi-display
  /// setups with mixed backing scales. Falls back to the main screen's scale.
  static func scaleForScreen(containing frame: CGRect) -> CGFloat {
    let snapshot = currentScreenSnapshot()
    let center = CGPoint(x: frame.midX, y: frame.midY)
    if let screen = snapshot.screens.first(where: { $0.frame.contains(center) }) {
      return screen.scale
    }
    var bestScale = snapshot.mainScale
    var bestOverlap: CGFloat = 0
    for screen in snapshot.screens {
      let intersection = screen.frame.intersection(frame)
      let overlap = intersection.isNull ? 0 : intersection.width * intersection.height
      if overlap > bestOverlap {
        bestOverlap = overlap
        bestScale = screen.scale
      }
    }
    return bestScale
  }
}

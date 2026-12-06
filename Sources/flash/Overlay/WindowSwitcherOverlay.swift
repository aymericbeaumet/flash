import AppKit
import QuartzCore

/// What the window switcher draws: one row per window, resolved from its
/// state on main. No thumbnails: Flash reads no pixels (hard constraint 5),
/// so a row is the app's icon, its name, the window's title and a badge.
struct WindowSwitcherDisplay {
  struct Row {
    /// Uppercase, as hint chips draw labels.
    let label: String
    let app: String
    let title: String
    let badge: String?
    let icon: CGImage?
  }

  let rows: [Row]
  let selection: Int
  /// The label prefix typed so far, uppercase.
  let typed: String
  /// A point on the display to draw on: the focused window's centre, else
  /// the pointer.
  let anchor: CGPoint?
  /// The which-key palette lists keys to type, with no row to choose.
  var highlightsSelection = true
}

/// Where the switcher's box and rows go: pure geometry, so the layout is
/// tested without drawing.
struct WindowSwitcherLayout: Equatable {
  static let padding: CGFloat = 10
  static let gap: CGFloat = 8
  static let iconSize: CGFloat = 20
  static let minimumWidth: CGFloat = 320
  /// Share of the display the box may cover.
  static let maximumWidthFraction: CGFloat = 0.6
  static let maximumHeightFraction: CGFloat = 0.7
  /// The app column never takes more than this, so long names truncate
  /// before titles do.
  static let maximumAppColumn: CGFloat = 200

  let box: CGRect
  let rowHeight: CGFloat
  /// The rows shown, following the selection when they do not all fit.
  let visible: Range<Int>
  let chipWidth: CGFloat
  let appColumn: CGFloat
  let titleColumn: CGFloat
  let badgeColumn: CGFloat
  let rowsPerColumn: Int
  let columnWidth: CGFloat
  let hiddenRowCount: Int

  /// `screen` is the display's visible frame; widths are the widest label
  /// chip, app name, title and badge of the rows.
  static func make(
    screen: CGRect, rowCount: Int, selection: Int, rowHeight: CGFloat, chipWidth: CGFloat,
    appWidth: CGFloat, titleWidth: CGFloat, badgeWidth: CGFloat, showsAllRows: Bool = false,
    minimumChipWidth: CGFloat = 0
  ) -> WindowSwitcherLayout {
    if showsAllRows {
      return palette(
        screen: screen, rowCount: rowCount, rowHeight: rowHeight,
        chipWidth: chipWidth, titleWidth: titleWidth, minimumChipWidth: minimumChipWidth)
    }
    let visible = visibleRows(
      screenHeight: screen.height, rowCount: rowCount, selection: selection,
      rowHeight: rowHeight)
    let appColumn = min(ceil(appWidth), maximumAppColumn)
    let badgeColumn = ceil(badgeWidth)
    let fixed =
      padding * 2 + chipWidth + gap + iconSize + gap + appColumn + gap
      + (badgeColumn > 0 ? gap + badgeColumn : 0)
    let width = min(
      max(fixed + ceil(titleWidth), minimumWidth),
      max(minimumWidth, screen.width * maximumWidthFraction))
    let height = padding * 2 + CGFloat(visible.count) * rowHeight
    let box = CGRect(
      x: (screen.midX - width / 2).rounded(), y: (screen.midY - height / 2).rounded(),
      width: width, height: height)
    return WindowSwitcherLayout(
      box: box, rowHeight: rowHeight, visible: visible, chipWidth: chipWidth,
      appColumn: appColumn, titleColumn: max(0, width - fixed), badgeColumn: badgeColumn,
      rowsPerColumn: max(1, visible.count), columnWidth: width, hiddenRowCount: 0)
  }

  /// A key palette has no selection to scroll with. Fit columns on screen;
  /// an unusually large configured table gets an explicit overflow footer.
  private static func palette(
    screen: CGRect, rowCount: Int, rowHeight: CGFloat, chipWidth: CGFloat, titleWidth: CGFloat,
    minimumChipWidth: CGFloat
  ) -> WindowSwitcherLayout {
    let maximumWidth = max(1, screen.width * 0.9)
    let maximumRows = max(1, Int((screen.height * maximumHeightFraction - padding * 2) / rowHeight))
    let minimumColumnWidth = max(100, padding * 2 + minimumChipWidth + gap + 32)
    let maximumColumns = max(1, Int(maximumWidth / minimumColumnWidth))
    let overflows = rowCount > maximumRows * maximumColumns
    let rowsPerColumn = max(1, maximumRows - (overflows ? 1 : 0))
    let visibleCount = min(rowCount, rowsPerColumn * maximumColumns)
    let columns = max(1, (visibleCount + rowsPerColumn - 1) / rowsPerColumn)
    let columnWidth = min(
      max(padding * 2 + chipWidth + gap + ceil(titleWidth), minimumWidth),
      maximumWidth / CGFloat(columns))
    let chip = max(
      minimumChipWidth, min(chipWidth, max(1, columnWidth - padding * 2 - gap) * 0.45))
    let width = columnWidth * CGFloat(columns)
    let height =
      padding * 2 + CGFloat(min(visibleCount, rowsPerColumn) + (overflows ? 1 : 0)) * rowHeight
    return WindowSwitcherLayout(
      box: CGRect(
        x: screen.midX - width / 2, y: screen.midY - height / 2, width: width, height: height),
      rowHeight: rowHeight, visible: 0..<visibleCount, chipWidth: chip, appColumn: 0,
      titleColumn: max(0, columnWidth - padding * 2 - chip - gap), badgeColumn: 0,
      rowsPerColumn: rowsPerColumn, columnWidth: columnWidth,
      hiddenRowCount: rowCount - visibleCount)
  }

  /// The rows that fit in the box's share of the display, following the
  /// selection. Only these are measured and drawn.
  static func visibleRows(
    screenHeight: CGFloat, rowCount: Int, selection: Int, rowHeight: CGFloat
  ) -> Range<Int> {
    let maximumRows = max(
      1, Int(((screenHeight * maximumHeightFraction) - padding * 2) / rowHeight))
    return CandidateFinder.displayWindow(
      count: rowCount, selectedIndex: selection, windowSize: maximumRows)
  }

  /// Row `index` of the visible slice, in the box's own coordinates (Y up,
  /// the first row on top).
  func rowFrame(_ index: Int) -> CGRect {
    let offset = index - visible.lowerBound
    let column = offset / rowsPerColumn
    let position = CGFloat(offset % rowsPerColumn)
    return CGRect(
      x: CGFloat(column) * columnWidth + Self.padding / 2,
      y: box.height - Self.padding - (position + 1) * rowHeight,
      width: columnWidth - Self.padding,
      height: rowHeight)
  }
}

/// Reusable layer pool and font-width cache for `displayWindowSwitcher` and
/// the which-key mapping palette. Preserves the layer-type layout while
/// avoiding fresh `CALayer` / `CATextLayer` allocations and repeated
/// `NSString.size(withAttributes:)` measurements on every redraw.
final class WindowSwitcherLayerPool {
  enum FontKind: Hashable {
    case chip
    case app
    case title
    case badge
  }

  private struct WidthKey: Hashable {
    var fontKind: FontKind
    var text: String
  }

  private static let maxWidthCacheEntries = 512

  static let boxBackgroundCG = NSColor.black.withAlphaComponent(0.82).cgColor
  static let boxBorderCG = NSColor.white.withAlphaComponent(0.25).cgColor
  static let appTextCG = NSColor.white.cgColor
  static let titleTextCG = NSColor.white.withAlphaComponent(0.85).cgColor
  static let badgeTextCG = NSColor.white.withAlphaComponent(0.55).cgColor

  let boxLayer: CALayer
  let highlightLayer: CALayer
  let overflowLayer: CATextLayer
  private(set) var rowChips: [(chip: CAGradientLayer, label: CATextLayer)] = []
  private(set) var rowIcons: [CALayer] = []
  private(set) var textLayers: [CATextLayer] = []
  private var widthCache: [WidthKey: CGFloat] = [:]
  private var widthCacheFontSize: CGFloat?
  private(set) var widthMeasureCount: UInt64 = 0

  init() {
    let box = CALayer()
    box.actions = OverlayPanel.noActions
    box.backgroundColor = Self.boxBackgroundCG
    box.borderColor = Self.boxBorderCG
    box.borderWidth = 1
    box.cornerRadius = 10
    box.masksToBounds = true
    boxLayer = box

    let highlight = CALayer()
    highlight.actions = OverlayPanel.noActions
    highlight.borderWidth = 1
    highlight.cornerRadius = 5
    highlightLayer = highlight

    let overflow = CATextLayer()
    overflow.actions = OverlayPanel.noActions
    overflow.foregroundColor = Self.appTextCG
    overflow.alignmentMode = .center
    overflow.truncationMode = .end
    overflowLayer = overflow
  }

  func invalidateWidthCache() {
    widthCacheFontSize = nil
    widthCache.removeAll(keepingCapacity: true)
  }

  func recycle() {
    boxLayer.sublayers = nil
    for icon in rowIcons {
      icon.contents = nil
    }
  }

  func measureWidth(
    _ text: String,
    kind: FontKind,
    font: NSFont,
    palette: OverlayPanel.ResolvedOverlayPalette
  ) -> CGFloat {
    guard !text.isEmpty else { return 0 }
    if kind == .chip, text.utf8.allSatisfy({ $0 < 0x80 }) {
      return ceil(CGFloat(text.utf8.count) * palette.chipMonospaceAdvance)
    }
    if widthCacheFontSize != palette.fontSize {
      widthCacheFontSize = palette.fontSize
      widthCache.removeAll(keepingCapacity: true)
    }
    let key = WidthKey(fontKind: kind, text: text)
    if let cached = widthCache[key] { return cached }
    widthMeasureCount &+= 1
    let measured = ceil((text as NSString).size(withAttributes: [.font: font]).width)
    if widthCache.count >= Self.maxWidthCacheEntries {
      widthCache.removeAll(keepingCapacity: true)
    }
    widthCache[key] = measured
    return measured
  }

  func measureChipSuffixWidth(
    _ suffix: String,
    hasTypedPrefix: Bool,
    palette: OverlayPanel.ResolvedOverlayPalette
  ) -> CGFloat {
    if suffix.utf8.allSatisfy({ $0 < 0x80 }) {
      let base = CGFloat(suffix.utf8.count) * palette.chipMonospaceAdvance
      let extra = hasTypedPrefix ? palette.chipEllipsisWidth : 0
      return ceil(base + extra)
    }
    let combined = hasTypedPrefix ? suffix + "…" : suffix
    return measureWidth(combined, kind: .chip, font: palette.labelFont, palette: palette)
  }

  func chipPair(at index: Int, makeChip: () -> CAGradientLayer, makeLabel: () -> CATextLayer)
    -> (chip: CAGradientLayer, label: CATextLayer)
  {
    while rowChips.count <= index {
      let chip = makeChip()
      let label = makeLabel()
      label.truncationMode = .start
      chip.sublayers = [label]
      rowChips.append((chip, label))
    }
    return rowChips[index]
  }

  func iconLayer(at index: Int) -> CALayer {
    while rowIcons.count <= index {
      let icon = CALayer()
      icon.actions = OverlayPanel.noActions
      icon.contentsGravity = .resizeAspect
      rowIcons.append(icon)
    }
    return rowIcons[index]
  }

  func textLayer(at index: Int) -> CATextLayer {
    while textLayers.count <= index {
      let layer = CATextLayer()
      layer.actions = OverlayPanel.noActions
      layer.alignmentMode = .left
      layer.truncationMode = .end
      textLayers.append(layer)
    }
    return textLayers[index]
  }
}

extension OverlayPanel {
  /// Draw the switcher, centred on the display holding `display.anchor`,
  /// in the overlay panel like hint chips: the tap keeps routing keys and
  /// the focused app stays active until a window is chosen.
  func displayWindowSwitcher(_ display: WindowSwitcherDisplay) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer {
      CATransaction.commit()
      captureKeyboardInput()
    }
    let snapshot = OverlayPanel.currentScreenSnapshot()
    let panelFrame = snapshot.unionFrame
    applyPanelFrame(panelFrame)
    recycleAll()
    hideSelectionMarker()
    transientContentVisible = true
    commandPromptVisible = false

    var sublayers: [CALayer] = []
    syncStatusBarForTransientRender(appendingPromptLayersTo: &sublayers, panelFrame: panelFrame)
    let screen =
      display.anchor.flatMap { point in snapshot.screens.first { $0.frame.contains(point) } }
      ?? snapshot.screens.first { $0.frame == snapshot.mainFrame } ?? snapshot.screens.first
    if let screen, !display.rows.isEmpty {
      sublayers.append(
        windowSwitcherBox(
          display, screen: screen.visibleFrame, scale: screen.scale, panelFrame: panelFrame))
    }
    // Which-key describes mappings for the window that still owns focus.
    if !display.highlightsSelection {
      appendActiveWindowBorderLayerIfNeeded(to: &sublayers)
    }
    appendToastLayerIfNeeded(to: &sublayers)
    contentLayer.sublayers = sublayers
  }

  private func windowSwitcherBox(
    _ display: WindowSwitcherDisplay, screen: CGRect, scale: CGFloat, panelFrame: CGRect
  ) -> CALayer {
    let palette = currentResolvedPalette()
    let pool = windowSwitcherPool
    let chipFontSize = palette.fontSize
    let chipFont = palette.labelFont
    let appFont = palette.switcherAppFont
    let titleFont = palette.switcherTitleFont
    let badgeFont = palette.switcherBadgeFont
    let chipHeight = palette.chipHeight
    let lineHeight = palette.switcherLineHeight
    let rowHeight = palette.switcherRowHeight
    let hasTyped = !display.typed.isEmpty
    let typedUTF16 = (display.typed as NSString).length

    // Measured over the rows that fit, not every window: a redraw per key
    // stays a frame however many windows are open.
    let shown = display.rows[
      display.highlightsSelection
        ? WindowSwitcherLayout.visibleRows(
          screenHeight: screen.height, rowCount: display.rows.count,
          selection: display.selection, rowHeight: rowHeight)
        : 0..<display.rows.count]
    let longestLabel = display.rows.map(\.label.count).max() ?? 1
    var minimumChipWidth: CGFloat = 0
    var maxAppWidth: CGFloat = 0
    var maxTitleWidth: CGFloat = 0
    var maxBadgeWidth: CGFloat = 0
    for row in shown {
      let suffix = String(row.label.dropFirst(display.typed.count))
      minimumChipWidth = max(
        minimumChipWidth,
        pool.measureChipSuffixWidth(suffix, hasTypedPrefix: hasTyped, palette: palette) + 6)
      if display.highlightsSelection {
        maxAppWidth = max(
          maxAppWidth, pool.measureWidth(row.app, kind: .app, font: appFont, palette: palette))
      }
      maxTitleWidth = max(
        maxTitleWidth,
        pool.measureWidth(row.title, kind: .title, font: titleFont, palette: palette))
      if let badge = row.badge {
        maxBadgeWidth = max(
          maxBadgeWidth, pool.measureWidth(badge, kind: .badge, font: badgeFont, palette: palette))
      }
    }
    let layout = WindowSwitcherLayout.make(
      screen: CGRect(
        x: screen.minX - panelFrame.minX, y: screen.minY - panelFrame.minY,
        width: screen.width, height: screen.height),
      rowCount: display.rows.count, selection: display.selection, rowHeight: rowHeight,
      chipWidth: palette.chipWidth(forLength: longestLabel),
      appWidth: maxAppWidth,
      titleWidth: maxTitleWidth,
      badgeWidth: maxBadgeWidth,
      showsAllRows: !display.highlightsSelection, minimumChipWidth: minimumChipWidth)

    let box = pool.boxLayer
    box.frame = layout.box

    var layers: [CALayer] = []
    layers.reserveCapacity(layout.visible.count * 4 + 2)
    var rowOffset = 0
    var iconIndex = 0
    var textIndex = 0
    for index in layout.visible {
      let row = display.rows[index]
      let frame = layout.rowFrame(index)
      let matches = row.label.hasPrefix(display.typed)
      let rowOpacity: Float = matches ? 1 : 0.35
      if display.highlightsSelection, index == display.selection {
        let highlight = pool.highlightLayer
        highlight.frame = frame
        highlight.backgroundColor = palette.switcherHighlightBG
        highlight.borderColor = palette.switcherHighlightBorder
        layers.append(highlight)
      }
      var x = frame.minX + WindowSwitcherLayout.padding / 2
      let (chip, label) = pool.chipPair(
        at: rowOffset, makeChip: makeChipLayer, makeLabel: makeLabelLayer)
      rowOffset += 1
      chip.frame = Self.snap(
        CGRect(
          x: x, y: frame.midY - chipHeight / 2, width: layout.chipWidth, height: chipHeight),
        scale: scale)
      chip.colors = palette.gradientCGColors
      chip.borderColor = palette.borderCG
      chip.contentsScale = scale
      chip.opacity = rowOpacity
      label.font = chipFont
      label.fontSize = chipFontSize
      label.foregroundColor = palette.fgCG
      if matches, typedUTF16 > 0 {
        label.string = Self.windowSwitcherLabel(
          row.label, typed: typedUTF16, font: chipFont, color: palette.fgNS,
          fadedColor: palette.fgFadedNS)
      } else {
        label.string = row.label
      }
      label.contentsScale = scale
      label.frame = CGRect(
        x: 0, y: palette.labelYOffset, width: layout.chipWidth,
        height: palette.labelHeight)
      layers.append(chip)
      x += layout.chipWidth + WindowSwitcherLayout.gap

      if let icon = row.icon {
        let image = pool.iconLayer(at: iconIndex)
        iconIndex += 1
        image.contents = icon
        image.frame = CGRect(
          x: x, y: frame.midY - WindowSwitcherLayout.iconSize / 2,
          width: WindowSwitcherLayout.iconSize, height: WindowSwitcherLayout.iconSize)
        image.opacity = rowOpacity
        layers.append(image)
      }
      if display.highlightsSelection {
        x += WindowSwitcherLayout.iconSize + WindowSwitcherLayout.gap
      }

      let appendText = {
        (string: String, font: NSFont, color: CGColor, x: CGFloat, width: CGFloat) in
        let layer = pool.textLayer(at: textIndex)
        textIndex += 1
        layer.string = string
        layer.font = font
        layer.fontSize = font.pointSize
        layer.foregroundColor = color
        layer.contentsScale = scale
        layer.opacity = rowOpacity
        layer.frame = CGRect(
          x: x, y: (frame.midY - lineHeight / 2).rounded(), width: width, height: lineHeight)
        layers.append(layer)
      }
      if display.highlightsSelection {
        appendText(row.app, appFont, WindowSwitcherLayerPool.appTextCG, x, layout.appColumn)
        x += layout.appColumn + WindowSwitcherLayout.gap
      }
      appendText(row.title, titleFont, WindowSwitcherLayerPool.titleTextCG, x, layout.titleColumn)
      if let badge = row.badge {
        x += layout.titleColumn + WindowSwitcherLayout.gap
        appendText(badge, badgeFont, WindowSwitcherLayerPool.badgeTextCG, x, layout.badgeColumn)
      }
    }
    if layout.hiddenRowCount > 0 {
      let overflow = pool.overflowLayer
      overflow.string = "\(layout.hiddenRowCount) more — see :mappings"
      overflow.font = titleFont
      overflow.fontSize = palette.switcherTextSize
      overflow.contentsScale = scale
      overflow.frame = CGRect(
        x: WindowSwitcherLayout.padding, y: WindowSwitcherLayout.padding,
        width: layout.box.width - WindowSwitcherLayout.padding * 2, height: rowHeight)
      layers.append(overflow)
    }
    box.sublayers = layers
    return box
  }

  /// A chip label with its typed prefix faded, as hint chips draw it.
  private static func windowSwitcherLabel(
    _ label: String, typed: Int, font: NSFont, color: NSColor, fadedColor: NSColor
  ) -> NSAttributedString {
    let string = NSMutableAttributedString(
      string: label,
      attributes: [
        .font: font, .foregroundColor: color, .paragraphStyle: centeredParagraphStyle,
      ])
    let faded = min(typed, (label as NSString).length)
    if faded > 0 {
      string.addAttribute(
        .foregroundColor, value: fadedColor,
        range: NSRange(location: 0, length: faded))
    }
    return string
  }
}

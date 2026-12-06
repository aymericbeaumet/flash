import AppKit
import QuartzCore

/// Minimal click-through dictation indicator pill drawn inside `OverlayPanel`'s
/// existing overlay window (`dictationLayer`), with zero new `NSWindow`/`NSPanel`
/// subclasses. Shown only while dictation is active (and suppressed when the
/// visible status bar already displays `#{flash.dictation}`).
extension OverlayPanel {
  static let dictationPillHeight: CGFloat = 28
  static let dictationPillTopGap: CGFloat = 12
  static let dictationBarCount = DictationSnapshot.barCount

  private static let dictationFillCG = nordPolarNight0.withAlphaComponent(0.94).cgColor
  private static let dictationRecordingBorderCG = nordAuroraRed.withAlphaComponent(0.8).cgColor
  private static let dictationProcessingBorderCG = nordFrost2.withAlphaComponent(0.75).cgColor
  private static let dictationBarIdleCG = nordSnowStorm1.withAlphaComponent(0.42).cgColor
  private static let dictationElapsedFont = NSFont.monospacedSystemFont(
    ofSize: 12, weight: .medium)

  /// Configures the reusable `dictationLayer` hierarchy once during `OverlayPanel.init`.
  func configureDictationPillLayers() {
    dictationLayer.actions = Self.noActions
    dictationLayer.isHidden = true
    dictationLayer.cornerRadius = Self.dictationPillHeight / 2
    dictationLayer.borderWidth = 1
    dictationLayer.backgroundColor = Self.dictationFillCG
    dictationLayer.borderColor = Self.dictationRecordingBorderCG
    dictationLayer.masksToBounds = false
    dictationLayer.shadowColor = NSColor.black.cgColor
    dictationLayer.shadowOpacity = 0.35
    dictationLayer.shadowRadius = 10
    dictationLayer.shadowOffset = CGSize(width: 0, height: -4)

    dictationDotLayer.actions = Self.noActions
    dictationDotLayer.cornerRadius = 4
    dictationDotLayer.backgroundColor = Self.nordAuroraRedCG

    dictationLabelLayer.actions = Self.noActions
    dictationLabelLayer.alignmentMode = .left
    dictationLabelLayer.truncationMode = .end
    dictationLabelLayer.foregroundColor = Self.nordSnowStorm2CG
    dictationLabelLayer.fontSize = 12

    var bars: [CALayer] = []
    bars.reserveCapacity(Self.dictationBarCount)
    for _ in 0..<Self.dictationBarCount {
      let bar = CALayer()
      bar.actions = Self.noActions
      bar.cornerRadius = 1.5
      bar.backgroundColor = Self.dictationBarIdleCG
      bars.append(bar)
    }
    dictationBarLayers = bars
    dictationLayer.sublayers = [dictationDotLayer] + bars + [dictationLabelLayer]
    dictationContainerLayer.addSublayer(dictationLayer)
  }

  /// Updates (or hides) the floating dictation pill for `snapshot`.
  func updateDictationPill(_ snapshot: DictationSnapshot, suppressedByStatusBar: Bool) {
    guard snapshot.state != .idle, !suppressedByStatusBar else {
      hideDictationPill()
      return
    }

    let panelFrame = ensurePanelFrame()
    let screenSnapshot = Self.currentScreenSnapshot()
    let screenFrame = screenSnapshot.mainFrame ?? screenSnapshot.unionFrame
    let scale = screenSnapshot.mainScale

    let pillHeight = Self.dictationPillHeight
    let horizontalPad: CGFloat = 11
    let dotSize: CGFloat = 8
    let gap: CGFloat = 8

    let labelText: String
    let labelFont: NSFont
    let showsBars: Bool
    switch snapshot.state {
    case .recording:
      labelText = DictationStatusFormatter.formattedElapsed(snapshot.elapsedSeconds)
      labelFont = Self.dictationElapsedFont
      showsBars = true
    case .transcribing:
      let spinner = DictationStatusFormatter.loadingSpinnerGlyph(
        for: .transcribing, frame: snapshot.animationFrame)
      labelText = "\(spinner) Transcribing"
      labelFont = Self.dictationElapsedFont
      showsBars = false
    case .enhancing:
      let spinner = DictationStatusFormatter.loadingSpinnerGlyph(
        for: .enhancing, frame: snapshot.animationFrame)
      labelText = "\(spinner) Enhancing"
      labelFont = Self.dictationElapsedFont
      showsBars = false
    case .idle:
      hideDictationPill()
      return
    }

    let measuredLabel = ceil(
      (labelText as NSString).size(withAttributes: [.font: labelFont]).width)
    let labelWidth = showsBars ? max(measuredLabel, 32) : max(measuredLabel, 84)

    let barWidth: CGFloat = 3
    let barGap: CGFloat = 3
    let barsTotalWidth =
      CGFloat(Self.dictationBarCount) * barWidth
      + CGFloat(max(0, Self.dictationBarCount - 1)) * barGap

    let pillWidth: CGFloat =
      showsBars
      ? horizontalPad + dotSize + gap + barsTotalWidth + gap + labelWidth + horizontalPad
      : horizontalPad + dotSize + gap + labelWidth + horizontalPad + 1

    let topInset: CGFloat
    if modeSurface.barVisible {
      topInset = screenSnapshot.statusBarHeight(forScreenFrame: screenFrame)
    } else {
      let visibleTop = screenSnapshot.mainVisibleFrame.maxY
      topInset = max(0, screenFrame.maxY - visibleTop)
    }

    let pillX = screenFrame.midX - panelFrame.minX - pillWidth / 2
    let pillY =
      (screenFrame.maxY - topInset - Self.dictationPillTopGap - pillHeight)
      - panelFrame.minY
    let pillFrame = Self.snap(
      CGRect(x: pillX, y: pillY, width: pillWidth, height: pillHeight),
      scale: scale)

    CATransaction.begin()
    CATransaction.setDisableActions(true)

    dictationContainerLayer.frame = contentView?.bounds ?? .zero
    dictationLayer.frame = pillFrame
    dictationLayer.contentsScale = scale
    dictationLayer.borderColor =
      showsBars ? Self.dictationRecordingBorderCG : Self.dictationProcessingBorderCG
    dictationLayer.shadowPath = CGPath(
      roundedRect: dictationLayer.bounds,
      cornerWidth: dictationLayer.cornerRadius,
      cornerHeight: dictationLayer.cornerRadius,
      transform: nil)
    dictationLayer.isHidden = false

    dictationDotLayer.frame = CGRect(
      x: horizontalPad,
      y: (pillHeight - dotSize) / 2,
      width: dotSize,
      height: dotSize)
    dictationDotLayer.contentsScale = scale
    switch snapshot.state {
    case .recording:
      dictationDotLayer.backgroundColor = Self.nordAuroraRedCG
      dictationDotLayer.opacity = 1
    case .transcribing:
      dictationDotLayer.backgroundColor = Self.nordFrost2CG
      dictationDotLayer.opacity = Float(
        0.65 + 0.35 * (0.5 + 0.5 * cos(Double(snapshot.animationFrame) * 0.55)))
    case .enhancing:
      dictationDotLayer.backgroundColor = Self.nordAuroraPurpleCG
      dictationDotLayer.opacity = Float(
        0.65 + 0.35 * (0.5 + 0.5 * cos(Double(snapshot.animationFrame) * 0.55)))
    case .idle:
      break
    }

    var cursorX = horizontalPad + dotSize + gap
    if showsBars {
      let displayBars = DictationStatusFormatter.displayBars(for: snapshot)
      let minBarHeight: CGFloat = 4
      let maxBarHeight: CGFloat = 16
      for (index, barLayer) in dictationBarLayers.enumerated() {
        let level: Float = index < displayBars.count ? displayBars[index] : 0
        let clamped = CGFloat(min(max(level, 0), 1))
        let height = Self.snap(
          CGRect(
            x: 0, y: 0, width: barWidth,
            height: minBarHeight + (maxBarHeight - minBarHeight) * clamped),
          scale: scale
        ).height
        barLayer.isHidden = false
        barLayer.contentsScale = scale
        barLayer.frame = CGRect(
          x: cursorX,
          y: (pillHeight - height) / 2,
          width: barWidth,
          height: height)
        let alpha = DictationStatusFormatter.barAlpha(level: level)
        barLayer.backgroundColor =
          Self.nordSnowStorm2.withAlphaComponent(alpha).cgColor
        cursorX += barWidth + barGap
      }
      cursorX += gap - barGap
    } else {
      for barLayer in dictationBarLayers {
        barLayer.isHidden = true
      }
    }

    let labelHeight: CGFloat = 15
    dictationLabelLayer.frame = CGRect(
      x: cursorX,
      y: (pillHeight - labelHeight) / 2,
      width: labelWidth + 2,
      height: labelHeight)
    dictationLabelLayer.font = labelFont
    dictationLabelLayer.fontSize = 12
    dictationLabelLayer.string = labelText
    dictationLabelLayer.contentsScale = scale

    CATransaction.commit()

    refreshWindowLevelForCurrentContent()
    if !isVisible { orderFrontRegardless() }
  }

  /// Hides the dictation pill and orders the overlay out if nothing else is shown.
  func hideDictationPill() {
    guard !dictationLayer.isHidden else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    dictationLayer.isHidden = true
    dictationLabelLayer.string = ""
    for barLayer in dictationBarLayers {
      barLayer.isHidden = true
    }
    CATransaction.commit()
    refreshWindowLevelForCurrentContent()
    orderOutIfNoPersistentContent()
  }
}

import AppKit
import CoreText
import QuartzCore

/// Draws positioned status runs into dirty-checked CoreText canvas layers
/// (one per lane on the status bar, one per row on desktop widgets) plus tiny
/// pooled overlay layers only for actively animated (`blink` / `breathing` /
/// `cyc` sliding) spans. Shared by `NativeStatusBarSurface` and `WidgetSurface`.
final class StatusRunRenderer {
  /// Visual-only subset of `FlashStatusTextSegment` so metadata-only updates
  /// (`popupContent`, `link`, `origin`, etc.) never dirty a canvas layer.
  struct PaintStyle: Equatable {
    var text: String
    var foreground: FlashStatusTextColor
    var background: FlashStatusTextColor
    var bold: Bool
    var italics: Bool
    var underline: Bool
    var underlineStyle: StatusFormatUnderline
    var underlineColor: FlashStatusTextColor
    var dim: Bool
    var reverse: Bool
    var strikethrough: Bool
    var hidden: Bool
    var overline: Bool

    init(_ segment: FlashStatusTextSegment) {
      text = segment.text
      foreground = segment.foreground
      background = segment.background
      bold = segment.bold
      italics = segment.italics
      underline = segment.underline
      underlineStyle = segment.underlineStyle
      underlineColor = segment.underlineColor
      dim = segment.dim
      reverse = segment.reverse
      strikethrough = segment.strikethrough
      hidden = segment.hidden
      overline = segment.overline
    }
  }

  /// Resolved visual properties of a mode pill, value-compared so unchanged
  /// pills skip redraws.
  struct PillDrawSpec: Equatable {
    var topCG: CGColor
    var bottomCG: CGColor
    var foregroundCG: CGColor
    var borderCG: CGColor
    var borderWidth: CGFloat
    var cornerRadius: CGFloat = 4
  }

  /// One resolved run to paint into a canvas or animated overlay layer.
  struct PaintedItem: Equatable {
    var style: PaintStyle
    var frame: CGRect
    var textRect: CGRect
    var pill: PillDrawSpec?
    var dictationVisual: ModePillDictationVisual = .none
    var paintBackground: Bool
    var paintText: Bool
  }

  /// Complete immutable value drawn by one `StatusRunPaintLayer`.
  struct PaintSnapshot: Equatable {
    var origin: CGPoint
    var size: CGSize
    var scale: CGFloat
    var font: NSFont
    var cellWidth: CGFloat
    var items: [PaintedItem]
  }

  /// Custom `CALayer` that paints a `PaintSnapshot` directly with CoreText
  /// (`CTFontDrawGlyphs` for cached ASCII/monospaced glyphs, `CTLineDraw`
  /// fallback for non-ASCII/emoji clusters and centered pill labels).
  final class StatusRunPaintLayer: CALayer {
    var snapshot: PaintSnapshot?
    private(set) var drawInvalidationCount = 0

    override init() {
      super.init()
      actions = OverlayPanel.noActions
      isOpaque = false
    }

    override init(layer: Any) {
      super.init(layer: layer)
      if let other = layer as? StatusRunPaintLayer {
        snapshot = other.snapshot
      }
    }

    required init?(coder: NSCoder) {
      super.init(coder: coder)
    }

    override func setNeedsDisplay() {
      drawInvalidationCount += 1
      super.setNeedsDisplay()
    }

    override func draw(in context: CGContext) {
      guard let snapshot else { return }
      StatusRunRenderer.paint(snapshot, in: context)
    }
  }

  /// One pooled clipping container for a contiguous `#[cyc]` carousel group
  /// (title, domain, arrow) so the whole article slides vertically in lockstep.
  final class CycleGroupLayer {
    let container = CALayer()
    let incoming = StatusRunPaintLayer()
    private(set) var existingOutgoing: StatusRunPaintLayer?
    private(set) var existingEffect: StatusRunPaintLayer?
    var effectBlink = false
    var effectBreathing = false

    init() {
      container.actions = OverlayPanel.noActions
      container.masksToBounds = true
      container.isHidden = true
      container.addSublayer(incoming)
    }

    /// Holds the previous article snapshot while a slide push plays. Its model
    /// opacity stays 0; only the explicit cycle animation reveals it.
    var outgoing: StatusRunPaintLayer {
      if let existingOutgoing { return existingOutgoing }
      let layer = StatusRunPaintLayer()
      layer.opacity = 0
      container.insertSublayer(layer, at: 0)
      existingOutgoing = layer
      return layer
    }

    /// Animated (`blink` / `breathing`) foreground runs inside a carousel.
    var effect: StatusRunPaintLayer {
      if let existingEffect { return existingEffect }
      let layer = StatusRunPaintLayer()
      layer.isHidden = true
      container.addSublayer(layer)
      existingEffect = layer
      return layer
    }

    func removeAllAnimations() {
      container.removeAllAnimations()
      incoming.removeAllAnimations()
      existingOutgoing?.removeAllAnimations()
      existingEffect?.removeAllAnimations()
    }
  }

  /// One pooled overlay layer for a non-cycle `blink` or `breathing` run.
  final class EffectRunLayer {
    let layer = StatusRunPaintLayer()
    var blink = false
    var breathing = false

    init() {
      layer.isHidden = true
    }
  }

  /// A run to draw: its cells, its frame in the host layer, the text band
  /// inside that frame, and the dirty-check group (lane or widget row).
  struct Item {
    var run: StatusFormatLayout.PositionedRun
    var frame: CGRect
    var textRect: CGRect
    var group: Int = 0
  }

  /// The bar's mode pill. Without one (a widget), `#[pill]` draws as text.
  struct Pill {
    var palette: OverlayPanel.ModeBadgePalette
    var modeStyle: OverlayModeBadgeStyle
    /// Pill texts padded to the reserved cells, and the label each shows.
    var labels: [(padded: String, label: String)]
    var dictationVisual: ModePillDictationVisual = .none
  }

  /// What the last `render` had to touch, for the render trace.
  struct RenderStats: Equatable {
    var visible = 0
    var changed = 0
    var crossfades = 0
    var cycles = 0
  }

  // MARK: - Cached font metrics and CoreText glyph tables

  private enum CachedGlyph {
    case blank
    case glyph(CTFont, CGGlyph)
    case line
  }

  private final class FontVariant {
    let ctFont: CTFont
    /// Lock-free ASCII glyph table populated once at init.
    let ascii: [CachedGlyph]
    private let lock = NSLock()
    private var scalars: [UInt32: CachedGlyph] = [:]
    private var lines: [String: (line: CTLine, width: CGFloat)] = [:]
    private static let scalarLimit = 2048
    private static let lineLimit = 512

    init(_ font: NSFont) {
      let ct = font as CTFont
      ctFont = ct
      var chars = (0..<128).map { UniChar($0) }
      var glyphs = [CGGlyph](repeating: 0, count: 128)
      CTFontGetGlyphsForCharacters(ct, &chars, &glyphs, 128)
      ascii = (0..<128).map { index in
        if index <= 0x20 || index == 0x7F { return .blank }
        return glyphs[index] != 0 ? .glyph(ct, glyphs[index]) : .line
      }
    }

    func glyph(for scalar: UInt32) -> CachedGlyph {
      if scalar < 128 { return ascii[Int(scalar)] }
      lock.lock()
      if let cached = scalars[scalar] {
        lock.unlock()
        return cached
      }
      lock.unlock()
      let resolved = resolve(scalar)
      lock.lock()
      if scalars.count >= Self.scalarLimit { scalars.removeAll(keepingCapacity: true) }
      scalars[scalar] = resolved
      lock.unlock()
      return resolved
    }

    func ctLine(for text: String) -> (line: CTLine, width: CGFloat) {
      lock.lock()
      if let cached = lines[text] {
        lock.unlock()
        return cached
      }
      lock.unlock()
      let attributed = NSAttributedString(
        string: text,
        attributes: [
          .font: ctFont,
          kCTForegroundColorFromContextAttributeName as NSAttributedString.Key: true,
        ])
      let line = CTLineCreateWithAttributedString(attributed)
      let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
      let entry = (line: line, width: width)
      lock.lock()
      if lines.count >= Self.lineLimit { lines.removeAll(keepingCapacity: true) }
      lines[text] = entry
      lock.unlock()
      return entry
    }

    private func resolve(_ value: UInt32) -> CachedGlyph {
      guard let scalar = Unicode.Scalar(value) else { return .line }
      if scalar.properties.isWhitespace { return .blank }
      let text = String(scalar)
      var chars = Array(text.utf16)
      var glyphs = [CGGlyph](repeating: 0, count: chars.count)
      if CTFontGetGlyphsForCharacters(ctFont, &chars, &glyphs, chars.count), glyphs[0] != 0 {
        return .glyph(ctFont, glyphs[0])
      }
      let fallback = CTFontCreateForString(
        ctFont, text as CFString, CFRange(location: 0, length: chars.count))
      if CTFontGetGlyphsForCharacters(fallback, &chars, &glyphs, chars.count), glyphs[0] != 0 {
        return .glyph(fallback, glyphs[0])
      }
      return .line
    }
  }

  private final class FontMetrics {
    let cellWidth: CGFloat
    let lineHeight: CGFloat
    let ascender: CGFloat
    let descender: CGFloat
    /// Indexed by `(bold ? 1 : 0) | (italics ? 2 : 0)`.
    let variants: [FontVariant]

    init(font: NSFont) {
      cellWidth = ("M" as NSString).size(withAttributes: [.font: font]).width
      ascender = font.ascender
      descender = font.descender
      lineHeight = max(font.pointSize + 4, ceil(font.ascender - font.descender + font.leading))
      let manager = NSFontManager.shared
      let isSystemMono =
        font == NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .medium)
        || font == NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
      let bold =
        isSystemMono
        ? NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .bold)
        : manager.convert(font, toHaveTrait: .boldFontMask)
      let italic = manager.convert(font, toHaveTrait: .italicFontMask)
      let boldItalic =
        isSystemMono
        ? manager.convert(bold, toHaveTrait: .italicFontMask)
        : manager.convert(font, toHaveTrait: [.boldFontMask, .italicFontMask])
      variants = [font, bold, italic, boldItalic].map(FontVariant.init)
    }
  }

  private static let fontCacheLock = NSLock()
  private static var fontCache: [NSFont: FontMetrics] = [:]
  private static let srgbColorSpace =
    CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

  private static func fontMetrics(for font: NSFont) -> FontMetrics {
    fontCacheLock.lock()
    if let cached = fontCache[font] {
      fontCacheLock.unlock()
      return cached
    }
    fontCacheLock.unlock()
    let built = FontMetrics(font: font)
    fontCacheLock.lock()
    if let raced = fontCache[font] {
      fontCacheLock.unlock()
      return raced
    }
    if fontCache.count >= 64 { fontCache.removeAll(keepingCapacity: true) }
    fontCache[font] = built
    fontCacheLock.unlock()
    return built
  }

  /// Cached monospaced cell width ("M" advance) for `font`.
  static func cellWidth(for font: NSFont) -> CGFloat { fontMetrics(for: font).cellWidth }

  /// Cached line height for `font`.
  static func lineHeight(for font: NSFont) -> CGFloat { fontMetrics(for: font).lineHeight }

  // MARK: - Renderer state

  private(set) var canvasLayers: [Int: StatusRunPaintLayer] = [:]
  private(set) var cycleLayers: [CycleGroupLayer] = []
  private(set) var effectLayers: [EffectRunLayer] = []
  private(set) var renderedItems: [PaintedItem] = []
  private(set) var lastRenderStats = RenderStats()

  private var previousCycleGroups: [[StatusFormatLayout.PositionedRun]] = []
  private var previousRenderedItems: [PaintedItem] = []
  private var previousFont: NSFont?
  private var previousScale: CGFloat = 0

  /// Maps each item index from the last `render` to the `(container, drawLayer)`
  /// that paints it, for `runDiagnostics(in:)`.
  private var itemLayerMap: [(container: CALayer, drawLayer: CALayer)] = []

  /// Total currently visible Core Animation layers owned by this renderer.
  var activeLayerCount: Int {
    var count = canvasLayers.values.filter { !$0.isHidden }.count
    for cycle in cycleLayers where !cycle.container.isHidden {
      count += 2  // container + incoming
      if let outgoing = cycle.existingOutgoing, outgoing.animationKeys()?.isEmpty == false {
        count += 1
      }
      if let effect = cycle.existingEffect, !effect.isHidden { count += 1 }
    }
    count += effectLayers.filter { !$0.layer.isHidden }.count
    return count
  }

  static let cycleAnimationKey = "flashCycle"
  static let effectAnimationKey = "flashEffect"
  static let cycleTransitionDuration: CFTimeInterval = 0.45

  /// Forget every cached snapshot so the next `render` repaints all visible
  /// canvases and overlays.
  func invalidateDrawnRuns() {
    for layer in canvasLayers.values { layer.snapshot = nil }
    for cycle in cycleLayers {
      cycle.incoming.snapshot = nil
      cycle.existingEffect?.snapshot = nil
    }
    for effect in effectLayers { effect.layer.snapshot = nil }
    previousRenderedItems = []
    previousFont = nil
    previousScale = 0
  }

  func render(
    _ items: [Item], in host: CALayer, font: NSFont, scale: CGFloat, pill: Pill? = nil
  ) {
    let metrics = Self.fontMetrics(for: font)
    let cellWidth = metrics.cellWidth
    let cycleStartedAt = host.convertTime(CACurrentMediaTime(), from: nil)
    var stats = RenderStats(visible: items.count)

    // Resolve each item's visual PaintStyle and PillDrawSpec once.
    var resolved: [(item: Item, painted: PaintedItem, animated: Bool, allowsCycle: Bool)] = []
    resolved.reserveCapacity(items.count)
    for item in items {
      let isPill = pill != nil && item.run.segment.pill
      var segment = item.run.segment
      var pillSpec: PillDrawSpec?
      if let pill, isPill {
        segment.text =
          pill.labels.first { $0.padded == segment.text }?.label
          ?? segment.text.trimmingCharacters(in: .whitespaces)
        segment.bold = true
        segment.foreground = .defaultForeground
        segment.background = .defaultBackground
        segment.reverse = false
        let borderWidth: CGFloat = pill.modeStyle == .normal ? 1 : 0
        let borderCG =
          pill.modeStyle == .normal ? OverlayPanel.statusModeNormalBorderCG : pill.palette.borderCG
        pillSpec = PillDrawSpec(
          topCG: pill.palette.topCG,
          bottomCG: pill.palette.bottomCG,
          foregroundCG: pill.palette.foregroundCG,
          borderCG: borderCG,
          borderWidth: borderWidth)
      }
      let animated = !isPill && (segment.blink || segment.breathing)
      let allowsCycle = !isPill && !segment.isModeLabel && segment.cycle
      let painted = PaintedItem(
        style: PaintStyle(segment),
        frame: item.frame,
        textRect: item.textRect,
        pill: pillSpec,
        dictationVisual: (isPill && segment.isModeLabel) ? (pill?.dictationVisual ?? .none) : .none,
        paintBackground: true,
        paintText: !animated)
      resolved.append((item, painted, animated, allowsCycle))
    }

    // Partition contiguous carousel (`#[cyc]`) groups.
    var nextCycleRanges: [Range<Int>] = []
    var cycleMembership = Array(repeating: -1, count: resolved.count)
    for index in resolved.indices where resolved[index].allowsCycle {
      if let last = nextCycleRanges.last, last.upperBound == index,
        resolved[last.lowerBound].item.run.segment.alignment
          == resolved[index].item.run.segment.alignment
      {
        nextCycleRanges[nextCycleRanges.count - 1] = last.lowerBound..<(index + 1)
      } else {
        nextCycleRanges.append(index..<(index + 1))
      }
      cycleMembership[index] = nextCycleRanges.count - 1
    }
    let nextCycleGroups = nextCycleRanges.map { range in
      resolved[range].map(\.item.run)
    }
    let transitioningGroups = Self.changedCycleGroups(
      previous: previousCycleGroups, next: nextCycleGroups)
    previousCycleGroups = nextCycleGroups

    // Group non-cycle static items by lane/row `group`.
    var staticGroups: [Int: [PaintedItem]] = [:]
    var staticOrder: [Int] = []
    var effectEntries: [(index: Int, painted: PaintedItem, blink: Bool, breathing: Bool)] = []
    for index in resolved.indices where cycleMembership[index] == -1 {
      let entry = resolved[index]
      let group = entry.item.group
      if entry.animated {
        // Keep opaque cell backgrounds in the static canvas while foreground
        // text/decorations ride the pooled effect overlay.
        let seg = entry.item.run.segment
        let bg = seg.reverse ? seg.foreground : seg.background
        if seg.reverse || bg != .defaultBackground {
          if staticGroups[group] == nil { staticOrder.append(group) }
          staticGroups[group, default: []].append(entry.painted)
        }
        var effectPainted = entry.painted
        effectPainted.paintBackground = false
        effectPainted.paintText = true
        effectEntries.append((index, effectPainted, seg.blink, seg.breathing))
      } else {
        if staticGroups[group] == nil { staticOrder.append(group) }
        staticGroups[group, default: []].append(entry.painted)
      }
    }

    // 1. Update dirty-checked static canvas layers (one per active lane/row).
    var activeCanvasGroups = Set<Int>()
    for group in staticOrder {
      guard let groupItems = staticGroups[group], !groupItems.isEmpty else { continue }
      activeCanvasGroups.insert(group)
      let union = Self.unionFrame(of: groupItems)
      let layer: StatusRunPaintLayer
      if let existing = canvasLayers[group] {
        layer = existing
      } else {
        let created = StatusRunPaintLayer()
        canvasLayers[group] = created
        host.addSublayer(created)
        layer = created
      }
      let nextSnapshot = PaintSnapshot(
        origin: union.origin, size: union.size, scale: scale, font: font, cellWidth: cellWidth,
        items: groupItems)
      if layer.frame != union { layer.frame = union }
      if layer.contentsScale != scale { layer.contentsScale = scale }
      if layer.isHidden { layer.isHidden = false }
      if layer.snapshot != nextSnapshot {
        layer.snapshot = nextSnapshot
        layer.setNeedsDisplay()
      }
    }
    for (group, layer) in canvasLayers where !activeCanvasGroups.contains(group) {
      if !layer.isHidden { layer.isHidden = true }
      layer.snapshot = nil
    }

    // 2. Update pooled carousel (`#[cyc]`) group layers.
    for (groupIndex, range) in nextCycleRanges.enumerated() {
      if groupIndex == cycleLayers.count {
        let groupLayer = CycleGroupLayer()
        cycleLayers.append(groupLayer)
        host.addSublayer(groupLayer.container)
      }
      let groupLayer = cycleLayers[groupIndex]
      let wasHidden = groupLayer.container.isHidden
      let groupItems = resolved[range].map(\.painted)
      let union = Self.unionFrame(of: groupItems)
      let localBounds = CGRect(origin: .zero, size: union.size)
      let previousSnapshot = groupLayer.incoming.snapshot
      let incomingSnapshot = PaintSnapshot(
        origin: union.origin, size: union.size, scale: scale, font: font, cellWidth: cellWidth,
        items: groupItems)
      let animatedInGroup = resolved[range].filter(\.animated)
      let hasAnimated = !animatedInGroup.isEmpty
      let cycles = !wasHidden && transitioningGroups.contains(groupIndex)

      if groupLayer.container.frame != union { groupLayer.container.frame = union }
      if groupLayer.container.contentsScale != scale { groupLayer.container.contentsScale = scale }
      if groupLayer.container.isHidden { groupLayer.container.isHidden = false }
      if groupLayer.incoming.frame != localBounds { groupLayer.incoming.frame = localBounds }
      if groupLayer.incoming.contentsScale != scale { groupLayer.incoming.contentsScale = scale }

      let incomingChanged = groupLayer.incoming.snapshot != incomingSnapshot || cycles
      if incomingChanged {
        groupLayer.incoming.snapshot = incomingSnapshot
        groupLayer.incoming.setNeedsDisplay()
      }

      if hasAnimated {
        let effectItems = animatedInGroup.map { entry -> PaintedItem in
          var painted = entry.painted
          painted.paintBackground = false
          painted.paintText = true
          return painted
        }
        let effectLayer = groupLayer.effect
        let effectSnapshot = PaintSnapshot(
          origin: union.origin, size: union.size, scale: scale, font: font, cellWidth: cellWidth,
          items: effectItems)
        if effectLayer.frame != localBounds { effectLayer.frame = localBounds }
        if effectLayer.contentsScale != scale { effectLayer.contentsScale = scale }
        if effectLayer.isHidden { effectLayer.isHidden = false }
        if effectLayer.snapshot != effectSnapshot {
          effectLayer.snapshot = effectSnapshot
          effectLayer.setNeedsDisplay()
        }
        let blink = animatedInGroup.contains { $0.item.run.segment.blink }
        let breathing = animatedInGroup.contains { $0.item.run.segment.breathing }
        if groupLayer.effectBlink != blink || groupLayer.effectBreathing != breathing
          || effectLayer.animation(forKey: Self.effectAnimationKey) == nil
        {
          groupLayer.effectBlink = blink
          groupLayer.effectBreathing = breathing
          effectLayer.add(
            FlashStatusBarRenderer.effectOpacityAnimation(
              blink: blink, breathing: breathing, anchoredTo: effectLayer),
            forKey: Self.effectAnimationKey)
        }
      } else if let existingEffect = groupLayer.existingEffect {
        if !existingEffect.isHidden { existingEffect.isHidden = true }
        existingEffect.removeAnimation(forKey: Self.effectAnimationKey)
        existingEffect.snapshot = nil
      }

      if wasHidden {
        groupLayer.removeAllAnimations()
      } else if cycles {
        stats.cycles += 1
        let backward = resolved[range].contains { $0.item.run.segment.cycleBackward }
        Self.runCycleTransition(
          groupLayer, previous: previousSnapshot, nextOrigin: union.origin, travel: union.height,
          scale: scale, backward: backward, startedAt: cycleStartedAt, host: host)
      }
    }
    for groupLayer in cycleLayers.dropFirst(nextCycleRanges.count) {
      if !groupLayer.container.isHidden { groupLayer.container.isHidden = true }
      groupLayer.removeAllAnimations()
      groupLayer.incoming.snapshot = nil
      groupLayer.existingOutgoing?.snapshot = nil
      groupLayer.existingEffect?.snapshot = nil
    }

    // 3. Update pooled `blink` / `breathing` overlay layers.
    var effectIndexByItem: [Int: Int] = [:]
    for (effectIndex, entry) in effectEntries.enumerated() {
      effectIndexByItem[entry.index] = effectIndex
      if effectIndex == effectLayers.count {
        let created = EffectRunLayer()
        effectLayers.append(created)
        host.addSublayer(created.layer)
      }
      let effectLayer = effectLayers[effectIndex]
      let layer = effectLayer.layer
      let frame = entry.painted.frame
      let nextSnapshot = PaintSnapshot(
        origin: frame.origin, size: frame.size, scale: scale, font: font, cellWidth: cellWidth,
        items: [entry.painted])
      if layer.frame != frame { layer.frame = frame }
      if layer.contentsScale != scale { layer.contentsScale = scale }
      if layer.isHidden { layer.isHidden = false }
      if layer.snapshot != nextSnapshot {
        layer.snapshot = nextSnapshot
        layer.setNeedsDisplay()
      }
      if effectLayer.blink != entry.blink || effectLayer.breathing != entry.breathing
        || layer.animation(forKey: Self.effectAnimationKey) == nil
      {
        effectLayer.blink = entry.blink
        effectLayer.breathing = entry.breathing
        layer.add(
          FlashStatusBarRenderer.effectOpacityAnimation(
            blink: entry.blink, breathing: entry.breathing, anchoredTo: layer),
          forKey: Self.effectAnimationKey)
      }
    }
    for effectLayer in effectLayers.dropFirst(effectEntries.count) {
      if !effectLayer.layer.isHidden { effectLayer.layer.isHidden = true }
      effectLayer.layer.removeAllAnimations()
      effectLayer.layer.snapshot = nil
    }

    // Record per-item diagnostics mapping and compute changed-run count.
    let newRendered = resolved.map(\.painted)
    let fontOrScaleChanged = previousFont != font || previousScale != scale
    if fontOrScaleChanged || newRendered.count != previousRenderedItems.count {
      stats.changed = newRendered.count
    } else {
      for index in newRendered.indices where newRendered[index] != previousRenderedItems[index] {
        stats.changed += 1
      }
    }
    renderedItems = newRendered
    previousRenderedItems = newRendered
    previousFont = font
    previousScale = scale
    itemLayerMap = resolved.indices.map { index in
      let cycleGroup = cycleMembership[index]
      if cycleGroup >= 0 {
        let group = cycleLayers[cycleGroup]
        let draw: CALayer =
          resolved[index].animated ? (group.existingEffect ?? group.incoming) : group.incoming
        return (group.container, draw)
      }
      if let effectIndex = effectIndexByItem[index] {
        let layer = effectLayers[effectIndex].layer
        return (layer, layer)
      }
      let canvas = canvasLayers[resolved[index].item.group] ?? host
      return (canvas, canvas)
    }
    lastRenderStats = stats
  }

  /// Produces the Inspector schema's per-run diagnostics from the actual
  /// CoreText canvas and animated overlay layers.
  func runDiagnostics(in host: CALayer) -> [[String: Any]] {
    func opacity(_ layer: CALayer) -> Double {
      Double(layer.presentation()?.opacity ?? layer.opacity)
    }
    func rect(_ r: CGRect) -> [Double] {
      [Double(r.minX), Double(r.minY), Double(r.width), Double(r.height)]
    }
    return zip(renderedItems, itemLayerMap).map { item, layers in
      [
        "text": String(item.style.text.prefix(24)),
        "container_hidden": layers.container.isHidden,
        "container_attached": layers.container.superlayer === host,
        "container_frame": rect(item.frame),
        "container_opacity": opacity(layers.container),
        "text_hidden": layers.drawLayer.isHidden,
        "text_drawn": layers.drawLayer.contents != nil,
        "text_string_empty": item.style.text.isEmpty,
        "text_opacity": opacity(layers.drawLayer),
        "text_frame": rect(item.textRect),
        "text_animations": layers.drawLayer.animationKeys() ?? [],
      ]
    }
  }

  // MARK: - CoreText Painting

  /// Paints `snapshot` into `context` (y-up layer coordinates, Retina-scaled).
  static func paint(_ snapshot: PaintSnapshot, in context: CGContext) {
    guard !snapshot.items.isEmpty else { return }
    let metrics = fontMetrics(for: snapshot.font)
    let origin = snapshot.origin
    let scale = max(1, snapshot.scale)
    let hairline = 1 / scale

    context.saveGState()
    defer { context.restoreGState() }
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    context.setAllowsFontSmoothing(true)
    context.setShouldSmoothFonts(false)
    context.setAllowsFontSubpixelPositioning(true)
    context.setShouldSubpixelPositionFonts(true)
    context.textMatrix = .identity

    // Pass 1: cell backgrounds and mode pills.
    for item in snapshot.items where item.paintBackground {
      let localFrame = item.frame.offsetBy(dx: -origin.x, dy: -origin.y)
      if let pill = item.pill {
        let pillRect = item.textRect.offsetBy(dx: localFrame.minX, dy: localFrame.minY)
        let radius = min(pill.cornerRadius, min(pillRect.width, pillRect.height) / 2)
        let path = CGPath(
          roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.saveGState()
        context.addPath(path)
        context.clip()
        if let gradient = CGGradient(
          colorsSpace: srgbColorSpace,
          colors: [pill.bottomCG, pill.topCG] as CFArray,
          locations: [0, 1])
        {
          context.drawLinearGradient(
            gradient,
            start: CGPoint(x: pillRect.minX, y: pillRect.minY),
            end: CGPoint(x: pillRect.minX, y: pillRect.maxY),
            options: [])
        }
        context.restoreGState()
        if pill.borderWidth > 0 {
          let inset = pill.borderWidth / 2
          let borderRect = pillRect.insetBy(dx: inset, dy: inset)
          let borderRadius = max(0, radius - inset)
          let borderPath = CGPath(
            roundedRect: borderRect, cornerWidth: borderRadius, cornerHeight: borderRadius,
            transform: nil)
          context.saveGState()
          context.setStrokeColor(pill.borderCG)
          context.setLineWidth(pill.borderWidth)
          context.addPath(borderPath)
          context.strokePath()
          context.restoreGState()
        }
      } else {
        let cellBackground = item.style.reverse ? item.style.foreground : item.style.background
        if item.style.reverse || cellBackground != .defaultBackground {
          context.setFillColor(FlashStatusTextColor.cgColor(cellBackground))
          context.fill(localFrame)
        }
      }
    }

    // Pass 2: glyphs and decorations.
    var glyphs: [CGGlyph] = []
    var positions: [CGPoint] = []
    var fallbackGlyphs: [(font: CTFont, glyph: CGGlyph, point: CGPoint, clip: CGRect)] = []
    var lineDraws: [(line: CTLine, point: CGPoint, clip: CGRect)] = []

    for item in snapshot.items where item.paintText && !item.style.hidden {
      let localFrame = item.frame.offsetBy(dx: -origin.x, dy: -origin.y)
      let localText = item.textRect.offsetBy(dx: localFrame.minX, dy: localFrame.minY)
      let rawBaseline =
        localText.minY + (localText.height - (metrics.ascender - metrics.descender)) / 2
        - metrics.descender
      let baseline = floor(rawBaseline * scale + 0.5) / scale
      let fgColor: CGColor
      if let pill = item.pill {
        fgColor = pill.foregroundCG
      } else {
        let fg = item.style.reverse ? item.style.background : item.style.foreground
        fgColor = FlashStatusTextColor.cgColor(fg, dim: item.style.dim)
      }
      let variantIndex = (item.style.bold ? 1 : 0) | (item.style.italics ? 2 : 0)
      let variant = metrics.variants[variantIndex]

      if item.pill != nil {
        if !item.style.text.isEmpty {
          context.saveGState()
          context.clip(to: localText)
          context.textMatrix = .identity
          switch item.dictationVisual {
          case .none:
            let (line, width) = variant.ctLine(for: item.style.text)
            let startX = floor((localText.midX - width / 2) * scale + 0.5) / scale
            context.setFillColor(fgColor)
            context.textPosition = CGPoint(x: startX, y: baseline)
            CTLineDraw(line, context)
          case .levelBars(let levels):
            let characters = Array(item.style.text)
            let glyphLines = characters.map { variant.ctLine(for: String($0)) }
            let totalWidth = glyphLines.reduce(CGFloat(0)) { $0 + $1.width }
            var cursorX = floor((localText.midX - totalWidth / 2) * scale + 0.5) / scale
            let baseAlpha = fgColor.alpha
            for (index, entry) in glyphLines.enumerated() {
              let level = index < levels.count ? levels[index] : 0
              let alpha = baseAlpha * DictationStatusFormatter.barAlpha(level: level)
              context.setFillColor(fgColor.copy(alpha: alpha) ?? fgColor)
              context.textPosition = CGPoint(x: cursorX, y: baseline)
              CTLineDraw(entry.line, context)
              cursorX += entry.width
            }
          case .loadingSpinner(let phase, let eightDot):
            let (line, width) = variant.ctLine(for: item.style.text)
            let startX = floor((localText.midX - width / 2) * scale + 0.5) / scale
            // Vertically center using the full 6-dot (`⠿`) or 8-dot (`⣿`) cell bounds
            // so the ring sits dead-center in the pill without jumping between frames.
            let referenceCell = eightDot ? "⣿" : "⠿"
            let refBounds = CTLineGetImageBounds(variant.ctLine(for: referenceCell).line, nil)
            let spinnerBaseline =
              refBounds.isNull || refBounds.isEmpty
              ? baseline
              : floor((localText.midY - refBounds.midY) * scale + 0.5) / scale
            let alpha = fgColor.alpha * DictationStatusFormatter.spinnerAlpha(phase: phase)
            context.setFillColor(fgColor.copy(alpha: alpha) ?? fgColor)
            context.textPosition = CGPoint(x: startX, y: spinnerBaseline)
            CTLineDraw(line, context)
          }
          context.textMatrix = .identity
          context.restoreGState()
        }
        continue
      }

      let text = item.style.text
      if !text.isEmpty {
        glyphs.removeAll(keepingCapacity: true)
        positions.removeAll(keepingCapacity: true)
        fallbackGlyphs.removeAll(keepingCapacity: true)
        lineDraws.removeAll(keepingCapacity: true)

        var isASCII = true
        var col = 0
        for byte in text.utf8 {
          if byte >= 128 {
            isASCII = false
            break
          }
          switch variant.ascii[Int(byte)] {
          case .blank:
            break
          case .glyph(_, let gid):
            glyphs.append(gid)
            positions.append(
              CGPoint(x: localFrame.minX + CGFloat(col) * snapshot.cellWidth, y: baseline))
          case .line:
            isASCII = false
          }
          if !isASCII { break }
          col += 1
        }

        if !isASCII {
          glyphs.removeAll(keepingCapacity: true)
          positions.removeAll(keepingCapacity: true)
          col = 0
          for character in text {
            let scalars = character.unicodeScalars
            let cellSpan: Int
            if scalars.count == 1, let scalar = scalars.first {
              cellSpan = StatusFormatCells.scalarWidth(scalar)
              let x = localFrame.minX + CGFloat(col) * snapshot.cellWidth
              let clip = CGRect(
                x: x, y: localText.minY, width: CGFloat(max(1, cellSpan)) * snapshot.cellWidth,
                height: localText.height)
              switch variant.glyph(for: scalar.value) {
              case .blank:
                break
              case .glyph(let ct, let gid) where ct === variant.ctFont:
                glyphs.append(gid)
                positions.append(CGPoint(x: x, y: baseline))
              case .glyph(let fallback, let gid):
                fallbackGlyphs.append((fallback, gid, CGPoint(x: x, y: baseline), clip))
              case .line:
                let (line, _) = variant.ctLine(for: String(character))
                lineDraws.append((line, CGPoint(x: x, y: baseline), clip))
              }
            } else {
              let str = String(character)
              cellSpan = StatusFormatCells.width(str, styles: false)
              if cellSpan > 0 {
                let x = localFrame.minX + CGFloat(col) * snapshot.cellWidth
                let clip = CGRect(
                  x: x, y: localText.minY, width: CGFloat(cellSpan) * snapshot.cellWidth,
                  height: localText.height)
                let (line, _) = variant.ctLine(for: str)
                lineDraws.append((line, CGPoint(x: x, y: baseline), clip))
              }
            }
            col += cellSpan
          }
        }

        if !glyphs.isEmpty {
          context.textMatrix = .identity
          context.setFillColor(fgColor)
          glyphs.withUnsafeBufferPointer { gBuf in
            positions.withUnsafeBufferPointer { pBuf in
              CTFontDrawGlyphs(
                variant.ctFont, gBuf.baseAddress!, pBuf.baseAddress!, gBuf.count, context)
            }
          }
        }
        for fb in fallbackGlyphs {
          context.saveGState()
          context.clip(to: fb.clip)
          context.textMatrix = .identity
          context.setFillColor(fgColor)
          var gid = fb.glyph
          var pt = fb.point
          CTFontDrawGlyphs(fb.font, &gid, &pt, 1, context)
          context.restoreGState()
        }
        for draw in lineDraws {
          context.saveGState()
          context.clip(to: draw.clip)
          context.setFillColor(fgColor)
          context.textMatrix = .identity
          context.textPosition = draw.point
          CTLineDraw(draw.line, context)
          context.textMatrix = .identity
          context.restoreGState()
        }
      }

      // Decorations: drawn only when active.
      if item.style.overline {
        context.setFillColor(fgColor)
        context.fill(
          CGRect(
            x: localFrame.minX, y: localText.maxY - 1, width: localFrame.width, height: hairline)
        )
      }
      if item.style.strikethrough {
        let y = floor((baseline + metrics.ascender * 0.35) * scale + 0.5) / scale
        context.setFillColor(fgColor)
        context.fill(CGRect(x: localFrame.minX, y: y, width: localFrame.width, height: hairline))
      }
      if item.style.underline {
        let uColor =
          item.style.underlineColor == .defaultForeground
          ? fgColor : FlashStatusTextColor.cgColor(item.style.underlineColor)
        context.saveGState()
        context.setStrokeColor(uColor)
        context.setLineWidth(hairline)
        switch item.style.underlineStyle {
        case .curly:
          let baseY = localText.minY + 2
          let path = CGMutablePath()
          path.move(to: CGPoint(x: localFrame.minX, y: baseY))
          var x = localFrame.minX
          let endX = localFrame.maxX
          while x < endX {
            path.addQuadCurve(
              to: CGPoint(x: x + 2, y: baseY), control: CGPoint(x: x + 1, y: baseY + 2))
            path.addQuadCurve(
              to: CGPoint(x: x + 4, y: baseY), control: CGPoint(x: x + 3, y: baseY - 2))
            x += 4
          }
          context.addPath(path)
          context.strokePath()
        case .single:
          let y = max(localText.minY + hairline, floor((baseline - 2) * scale + 0.5) / scale)
          context.move(to: CGPoint(x: localFrame.minX, y: y))
          context.addLine(to: CGPoint(x: localFrame.maxX, y: y))
          context.strokePath()
        case .double:
          let y1 = max(localText.minY + hairline, floor((baseline - 1.5) * scale + 0.5) / scale)
          let y2 = max(localText.minY + hairline, floor((baseline - 3.5) * scale + 0.5) / scale)
          context.move(to: CGPoint(x: localFrame.minX, y: y1))
          context.addLine(to: CGPoint(x: localFrame.maxX, y: y1))
          context.move(to: CGPoint(x: localFrame.minX, y: y2))
          context.addLine(to: CGPoint(x: localFrame.maxX, y: y2))
          context.strokePath()
        case .dotted:
          let y = max(localText.minY + hairline, floor((baseline - 2) * scale + 0.5) / scale)
          context.setLineDash(phase: 0, lengths: [1, 2])
          context.move(to: CGPoint(x: localFrame.minX, y: y))
          context.addLine(to: CGPoint(x: localFrame.maxX, y: y))
          context.strokePath()
        case .dashed:
          let y = max(localText.minY + hairline, floor((baseline - 2) * scale + 0.5) / scale)
          context.setLineDash(phase: 0, lengths: [4, 2])
          context.move(to: CGPoint(x: localFrame.minX, y: y))
          context.addLine(to: CGPoint(x: localFrame.maxX, y: y))
          context.strokePath()
        }
        context.restoreGState()
      }
    }
  }

  // MARK: - Carousel transitions

  private static func unionFrame(of items: [PaintedItem]) -> CGRect {
    items.reduce(CGRect.null) { $0.union($1.frame) }
  }

  private static func basic(_ keyPath: String, from: CGFloat, to: CGFloat) -> CABasicAnimation {
    let animation = CABasicAnimation(keyPath: keyPath)
    animation.fromValue = from
    animation.toValue = to
    return animation
  }

  /// Carousel article change as one vertical push: the old line travels the
  /// full container height up (`travel`) and fades out while the new line
  /// rises the same distance from below and fades in. `backward` plays the
  /// same push mirrored, down from above.
  private static func runCycleTransition(
    _ groupLayer: CycleGroupLayer, previous: PaintSnapshot?, nextOrigin: CGPoint, travel: CGFloat,
    scale: CGFloat, backward: Bool, startedAt: CFTimeInterval, host: CALayer
  ) {
    let distance = travel * (backward ? -1 : 1)
    let beginTime = groupLayer.incoming.convertTime(startedAt, from: host)
    let curve = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
    let incoming = CAAnimationGroup()
    incoming.animations = [
      basic("opacity", from: 0, to: 1),
      basic("transform.translation.y", from: -distance, to: 0),
    ]
    incoming.duration = cycleTransitionDuration
    incoming.beginTime = beginTime
    incoming.fillMode = .backwards
    incoming.timingFunction = curve
    groupLayer.incoming.add(incoming, forKey: cycleAnimationKey)
    groupLayer.existingEffect?.add(incoming, forKey: cycleAnimationKey)
    groupLayer.container.removeAnimation(forKey: cycleAnimationKey)
    guard let previous else { return }
    let outgoing = groupLayer.outgoing
    let outgoingFrame = CGRect(
      x: previous.origin.x - nextOrigin.x, y: previous.origin.y - nextOrigin.y,
      width: previous.size.width, height: previous.size.height)
    if outgoing.frame != outgoingFrame { outgoing.frame = outgoingFrame }
    if outgoing.contentsScale != scale { outgoing.contentsScale = scale }
    outgoing.snapshot = previous
    outgoing.setNeedsDisplay()
    let leaving = CAAnimationGroup()
    leaving.animations = [
      basic("opacity", from: 1, to: 0),
      basic("transform.translation.y", from: 0, to: distance),
    ]
    leaving.duration = cycleTransitionDuration
    leaving.beginTime = beginTime
    leaving.fillMode = .backwards
    leaving.timingFunction = curve
    outgoing.add(leaving, forKey: cycleAnimationKey)
  }

  private static func changedCycleGroups(
    previous: [[StatusFormatLayout.PositionedRun]], next: [[StatusFormatLayout.PositionedRun]]
  ) -> Set<Int> {
    var changed = Set<Int>()
    for (index, (old, new)) in zip(previous, next).enumerated() {
      let sameArticle = zip(old, new).allSatisfy { before, after in
        sameCarouselArticle(before.segment, after.segment)
      }
      if !sameArticle { changed.insert(index) }
    }
    return changed
  }

  static func sameCarouselArticle(_ lhs: FlashStatusTextSegment, _ rhs: FlashStatusTextSegment)
    -> Bool
  {
    guard lhs.link == rhs.link, lhs.popup == rhs.popup, lhs.popupContent == rhs.popupContent
    else { return false }
    return truncationEquivalent(lhs.text, rhs.text)
  }

  /// True when a re-budget only moved where an overflow cut falls. The left
  /// and the centre mark that cut with a trailing `…`; the right marks it
  /// with a leading `…`. Either way the texts are truncation-equivalent.
  static func onlyCutMoved(_ lhs: String, _ rhs: String) -> Bool {
    let marked =
      lhs.hasSuffix("…") || rhs.hasSuffix("…") || lhs.hasPrefix("…") || rhs.hasPrefix("…")
    return marked && truncationEquivalent(lhs, rhs)
  }

  /// True when one text is the other cut short (with or without the `…`
  /// marker), i.e. they differ only by elastic contraction or lane clamping.
  /// A trailing cut keeps a prefix; a leading cut, used by the right segment,
  /// keeps a suffix. A leading space is real text and is not stripped.
  static func truncationEquivalent(_ lhs: String, _ rhs: String) -> Bool {
    func core(_ text: String) -> (value: Substring, leadingCut: Bool) {
      var value = Substring(text)
      while let last = value.last, last == "…" || last == " " { value = value.dropLast() }
      let leadingCut = value.first == "…"
      if leadingCut { value = value.dropFirst() }
      return (value, leadingCut)
    }
    let left = core(lhs)
    let right = core(rhs)
    if left.value.hasPrefix(right.value) || right.value.hasPrefix(left.value) { return true }
    guard left.leadingCut || right.leadingCut else { return false }
    return left.value.hasSuffix(right.value) || right.value.hasSuffix(left.value)
  }
}

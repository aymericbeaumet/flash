import AppKit
import FlashCore
import QuartzCore
import UniformTypeIdentifiers

/// Bounded `NSCache`-backed icon cache for Flashlight rows that open or target
/// a macOS app or file. Main-thread affine (AppKit `NSRunningApplication.icon` /
/// `NSWorkspace.shared.icon(forFile:)`).
/// `@unchecked Sendable`: `NSCache` is thread-safe and all icon resolution runs
/// on the main thread.
final class FlashlightIconCache: @unchecked Sendable {
  static let shared = FlashlightIconCache()

  private final class Box: NSObject {
    let image: CGImage?
    init(_ image: CGImage?) { self.image = image }
  }

  private let cache: NSCache<NSString, Box> = {
    let c = NSCache<NSString, Box>()
    c.countLimit = 256
    return c
  }()

  static let defaultInternalNavigationSchemes: Set<String> = ["tmux", "flash", "window"]

  func icon(
    for candidate: Candidate,
    defaultIcon: CandidateIcon? = nil,
    internalSchemes: Set<String> = FlashlightIconCache.defaultInternalNavigationSchemes,
    switcherIcon: (pid_t) -> CGImage? = { _ in nil }
  ) -> CGImage? {
    if candidate.kind == CandidateFinder.sourceKind || candidate.kind == CandidateFinder.answerKind
    {
      return nil
    }

    if let explicit = candidate.icon {
      return resolveDeclarativeIcon(explicit, switcherIcon: switcherIcon)
    }

    if let pid = candidate.pid {
      if let fromSwitcher = switcherIcon(pid) { return fromSwitcher }
      if let img = runningAppIcon(for: pid, requireGUIOrBundle: false) { return img }
    }

    let bundleID = candidate.bundleIdentifier
    if !bundleID.isEmpty, let img = bundleIcon(for: bundleID) {
      return img
    }

    if let url = candidate.url {
      if url.isFileURL {
        return fileIcon(for: url)
      }
      if let scheme = url.scheme?.lowercased(), !scheme.isEmpty,
        !internalSchemes.contains(scheme)
      {
        return schemeIcon(for: scheme)
      }
    }

    if let fallback = defaultIcon {
      return resolveDeclarativeIcon(fallback, switcherIcon: switcherIcon)
    }

    return nil
  }

  private func resolveDeclarativeIcon(
    _ icon: CandidateIcon,
    switcherIcon: (pid_t) -> CGImage?
  ) -> CGImage? {
    switch icon {
    case .bundle(let bundleID, let fallbackScheme):
      if let img = bundleIcon(for: bundleID) { return img }
      if let fallbackScheme { return schemeIcon(for: fallbackScheme) }
      return nil
    case .bundles(let bundleIDs, let fallbackScheme):
      for bundleID in bundleIDs {
        if let img = bundleIcon(for: bundleID) { return img }
      }
      if let fallbackScheme { return schemeIcon(for: fallbackScheme) }
      return nil
    case .pid(let pid, let guiOnly):
      if !guiOnly, let fromSwitcher = switcherIcon(pid) { return fromSwitcher }
      return runningAppIcon(for: pid, requireGUIOrBundle: guiOnly)
    case .file(let path):
      return fileIcon(for: URL(fileURLWithPath: path))
    case .scheme(let scheme):
      return schemeIcon(for: scheme)
    case .terminal:
      return fallbackTerminalIcon()
    case .hidden:
      return nil
    }
  }

  /// AOT pre-warm of frequently displayed icons (running regular apps, `https`
  /// default browser, and fallback terminal) so the first Flashlight frame
  /// renders entirely from `NSCache` without LaunchServices IPC.
  func prewarmCommonIcons(runningApplications: [NSRunningApplication]) {
    _ = schemeIcon(for: "https")
    _ = fallbackTerminalIcon()
    for app in runningApplications where app.activationPolicy == .regular && !app.isTerminated {
      if let bundleID = app.bundleIdentifier, !bundleID.isEmpty {
        let key = "bundle:\(bundleID)" as NSString
        if cache.object(forKey: key) == nil, let cg = Self.rasterize(app.icon) {
          cache.setObject(Box(cg), forKey: key)
        }
      }
      let pathKey =
        (app.bundleURL?.path ?? app.bundleIdentifier ?? "pid:\(app.processIdentifier)")
        as NSString
      if cache.object(forKey: pathKey) == nil, let cg = Self.rasterize(app.icon) {
        cache.setObject(Box(cg), forKey: pathKey)
      }
    }
  }

  /// Invalidate cached fallback terminal icon when running applications change.
  func invalidateDynamicIcons() {
    cache.removeObject(forKey: "fallback:terminal" as NSString)
  }

  private func runningAppIcon(for pid: pid_t, requireGUIOrBundle: Bool) -> CGImage? {
    guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
      return nil
    }
    if requireGUIOrBundle, app.activationPolicy == .prohibited && app.bundleURL == nil {
      return nil
    }
    let key = (app.bundleURL?.path ?? app.bundleIdentifier ?? "pid:\(pid)") as NSString
    if let boxed = cache.object(forKey: key) { return boxed.image }
    let cg = Self.rasterize(app.icon)
    cache.setObject(Box(cg), forKey: key)
    return cg
  }

  private func bundleIcon(for bundleID: String) -> CGImage? {
    let key = "bundle:\(bundleID)" as NSString
    if let boxed = cache.object(forKey: key) { return boxed.image }
    let cg: CGImage?
    if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
      cg = Self.rasterize(NSWorkspace.shared.icon(forFile: appURL.path))
    } else {
      cg = nil
    }
    cache.setObject(Box(cg), forKey: key)
    return cg
  }

  private func fileIcon(for url: URL) -> CGImage? {
    let ext = url.pathExtension.lowercased()
    let isBundleOrDir = ext == "app" || ext.isEmpty || url.hasDirectoryPath
    if !isBundleOrDir, let utType = UTType(filenameExtension: ext) {
      let key = "uttype:\(utType.identifier)" as NSString
      if let boxed = cache.object(forKey: key) { return boxed.image }
      let cg = Self.rasterize(NSWorkspace.shared.icon(for: utType))
      cache.setObject(Box(cg), forKey: key)
      return cg
    }
    let key = url.path as NSString
    if let boxed = cache.object(forKey: key) { return boxed.image }
    let cg = Self.rasterize(NSWorkspace.shared.icon(forFile: url.path))
    cache.setObject(Box(cg), forKey: key)
    return cg
  }

  private func schemeIcon(for rawScheme: String) -> CGImage? {
    let normalized = rawScheme == "http" ? "https" : rawScheme
    let key = "scheme:\(normalized)" as NSString
    if let boxed = cache.object(forKey: key) { return boxed.image }
    let cg: CGImage?
    if let probe = URL(string: "\(normalized)://"),
      let appURL = NSWorkspace.shared.urlForApplication(toOpen: probe)
    {
      cg = Self.rasterize(NSWorkspace.shared.icon(forFile: appURL.path))
    } else {
      cg = nil
    }
    cache.setObject(Box(cg), forKey: key)
    return cg
  }

  private func fallbackTerminalIcon() -> CGImage? {
    let key = "fallback:terminal" as NSString
    if let boxed = cache.object(forKey: key) { return boxed.image }
    let declared = TerminalEmulators.declared.all
    var resolved: CGImage?
    if !declared.isEmpty {
      for app in NSWorkspace.shared.runningApplications where !app.isTerminated {
        if let bundleID = app.bundleIdentifier, declared.contains(bundleID),
          let img = bundleIcon(for: bundleID)
        {
          resolved = img
          break
        }
      }
    }
    let cg = resolved ?? bundleIcon(for: "com.apple.Terminal")
    cache.setObject(Box(cg), forKey: key)
    return cg
  }

  private static func rasterize(_ image: NSImage?) -> CGImage? {
    guard let image else { return nil }
    var rect = CGRect(x: 0, y: 0, width: 32, height: 32)
    return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
  }

  func removeAll() {
    cache.removeAllObjects()
  }
}

/// Candidate finder results panel: the list of `:flashlight` matches that
/// appears below the centered command-line prompt.
/// Renders one `CATextLayer` per visible row. A single multi-line layer was
/// cheaper for plain text but expensive for emoji searches because CoreText
/// had to resolve fallback fonts across the whole list on every keystroke.
extension OverlayPanel {
  static let candidateFinderIconSize: CGFloat = 16
  static let candidateFinderIconGap: CGFloat = 6

  func clearCandidateFinderResults() {
    candidateFinderResultsVisible = false
    candidateFinderResultsItems = []
    candidateFinderResultsShowsEmptyMessage = false
    for index in candidateFinderResultRowLayers.indices {
      let layer = candidateFinderResultRowLayers[index]
      layer.isHidden = true
      layer.string = nil
      if index < candidateFinderRenderedSlots.count {
        candidateFinderRenderedSlots[index] = nil
      }
    }
    for layer in candidateFinderResultIconLayers {
      layer.isHidden = true
      layer.contents = nil
    }
    candidateFinderLastSublayerIDs.removeAll(keepingCapacity: true)
  }

  func setCandidateFinderResults(items: [CandidateDisplayItem], emptyText: String) {
    if items.isEmpty {
      candidateFinderResultsItems = [
        CandidateDisplayItem(title: emptyText, highlightedRanges: [], isSelected: false)
      ]
      candidateFinderResultsShowsEmptyMessage = true
      candidateFinderResultsVisible = true
      return
    }
    // Text draws top-to-bottom; the highest-ranked row appears first, closest
    // to the prompt.
    candidateFinderResultsItems = items
    candidateFinderResultsShowsEmptyMessage = false
    candidateFinderResultsVisible = true
  }

  func configureCandidateFinderResults(panelFrame: CGRect) {
    guard candidateFinderResultsVisible else { return }
    let resolved = currentResolvedPalette()
    let fontSize = resolved.candidateFinderFontSize
    let labelFont = resolved.candidateFinderBaseFont
    let boldFont = resolved.candidateFinderBoldFont
    let snapshot = OverlayPanel.currentScreenSnapshot()
    let visible = snapshot.mainVisibleFrame
    let scale = snapshot.mainScale
    let rowItems = candidateFinderResultsItems
    let rowHeight = resolved.candidateFinderRowHeight
    let minimumY = visible.minY - panelFrame.minY + 10
    // Clamp the row count to what physically fits between the prompt and
    // the screen bottom. `candidateFinderResultsY` clamps only the panel's
    // origin, so without this an oversized list (e.g. a large configured
    // suggestion count) grows taller than the available band and draws up
    // across the prompt itself.
    let maxRows = Self.candidateFinderMaxVisibleRows(
      commandPromptFrame: commandPromptLayer.frame,
      minimumY: minimumY,
      rowHeight: rowHeight,
      lineSpacing: Self.candidateFinderLineSpacing,
      verticalPadding: Self.candidateFinderVerticalPadding)
    let rowCount = max(1, min(rowItems.count, maxRows))
    let x = commandPromptLayer.frame.minX
    let maxWidth = max(180, visible.maxX - panelFrame.minX - x - 10)
    let width = Self.candidateFinderResultsWidth(
      commandPromptWidth: commandPromptLayer.frame.width,
      longestLineCharacterCount: 0,
      fontSize: fontSize,
      maximumWidth: maxWidth)
    let labelWidth = max(1, width - Self.candidateFinderHorizontalPadding * 2)
    // Compute height from the exact visible row count. The row layers below
    // fill this height directly, so there is no trailing multi-line text
    // fragment slack after the final candidate.
    let gaps = CGFloat(max(0, rowCount - 1)) * Self.candidateFinderLineSpacing
    let labelHeight = CGFloat(rowCount) * rowHeight + gaps
    let height = labelHeight + Self.candidateFinderVerticalPadding * 2
    let y = Self.candidateFinderResultsY(
      commandPromptFrame: commandPromptLayer.frame,
      height: height,
      minimumY: minimumY)

    let targetFrame = Self.snap(
      CGRect(x: x, y: y, width: width, height: height),
      scale: scale)
    if candidateFinderResultsLayer.frame != targetFrame {
      candidateFinderResultsLayer.frame = targetFrame
    }
    if candidateFinderResultsLayer.contentsScale != scale {
      candidateFinderResultsLayer.contentsScale = scale
    }
    let palette = commandInputPalette()
    candidateFinderResultsLayer.colors = [palette.bottomCG, palette.topCG]
    candidateFinderResultsLayer.borderColor = palette.borderCG

    ensureCandidateFinderResultRowLayerCount(rowCount)
    let visibleSlice = rowItems.prefix(rowCount)
    let showsIconColumn =
      !candidateFinderResultsShowsEmptyMessage && visibleSlice.contains { $0.icon != nil }
    let iconSize = min(Self.candidateFinderIconSize, rowHeight)
    let iconInset = showsIconColumn ? iconSize + Self.candidateFinderIconGap : 0
    let textLabelWidth = max(1, labelWidth - iconInset)

    var sublayers: [CALayer] = []
    sublayers.reserveCapacity(rowCount * (showsIconColumn ? 2 : 1))
    var sublayerIDs: [ObjectIdentifier] = []
    sublayerIDs.reserveCapacity(rowCount * (showsIconColumn ? 2 : 1))

    for (index, layer) in candidateFinderResultRowLayers.enumerated() {
      let iconLayer = candidateFinderResultIconLayers[index]
      guard index < rowCount else {
        if !layer.isHidden {
          layer.isHidden = true
          layer.string = nil
        }
        candidateFinderRenderedSlots[index] = nil
        if !iconLayer.isHidden {
          iconLayer.isHidden = true
          iconLayer.contents = nil
        }
        continue
      }
      let item = rowItems[index]
      let topIndex = rowCount - 1 - index
      let rowY =
        Self.candidateFinderVerticalPadding
        + CGFloat(topIndex) * (rowHeight + Self.candidateFinderLineSpacing)
      if showsIconColumn, let icon = item.icon {
        let iconFrame = Self.snap(
          CGRect(
            x: Self.candidateFinderHorizontalPadding,
            y: rowY + (rowHeight - iconSize) / 2,
            width: iconSize,
            height: iconSize),
          scale: scale)
        if iconLayer.frame != iconFrame { iconLayer.frame = iconFrame }
        if iconLayer.contentsScale != scale { iconLayer.contentsScale = scale }
        if (iconLayer.contents as AnyObject?) !== (icon as AnyObject) {
          iconLayer.contents = icon
        }
        if iconLayer.isHidden { iconLayer.isHidden = false }
        sublayers.append(iconLayer)
        sublayerIDs.append(ObjectIdentifier(iconLayer))
      } else if !iconLayer.isHidden {
        iconLayer.isHidden = true
        iconLayer.contents = nil
      }
      let textFrame = CGRect(
        x: Self.candidateFinderHorizontalPadding + iconInset,
        y: rowY,
        width: textLabelWidth,
        height: rowHeight)
      if layer.frame != textFrame { layer.frame = textFrame }
      if layer.contentsScale != scale { layer.contentsScale = scale }
      if layer.isHidden { layer.isHidden = false }

      let slot = RenderedCandidateRowSlot(
        title: item.title,
        detail: item.detail,
        highlightedRanges: item.highlightedRanges,
        isSelected: item.isSelected,
        fontSize: fontSize,
        emptyMessage: candidateFinderResultsShowsEmptyMessage)
      if candidateFinderRenderedSlots[index] != slot {
        candidateFinderRenderedSlots[index] = slot
        candidateFinderRowTypesetCount &+= 1
        let marker = candidateFinderResultsShowsEmptyMessage ? "" : (item.isSelected ? "> " : "  ")
        layer.font = labelFont
        layer.fontSize = fontSize
        layer.foregroundColor = Self.nordSnowStorm1CG
        layer.alignmentMode = .left
        layer.isWrapped = false
        layer.string = Self.candidateFinderResultAttributedLine(
          item: item,
          marker: marker,
          fontSize: fontSize,
          baseFont: labelFont,
          boldFont: boldFont,
          emptyMessage: candidateFinderResultsShowsEmptyMessage)
      }
      sublayers.append(layer)
      sublayerIDs.append(ObjectIdentifier(layer))
    }
    if candidateFinderLastSublayerIDs != sublayerIDs {
      candidateFinderLastSublayerIDs = sublayerIDs
      candidateFinderResultsLayer.sublayers = sublayers
    }
  }

  private func ensureCandidateFinderResultRowLayerCount(_ count: Int) {
    while candidateFinderResultRowLayers.count < count {
      let layer = CATextLayer()
      layer.alignmentMode = .left
      layer.isWrapped = false
      layer.truncationMode = .end
      layer.actions = OverlayPanel.noActions
      candidateFinderResultRowLayers.append(layer)
    }
    while candidateFinderRenderedSlots.count < candidateFinderResultRowLayers.count {
      candidateFinderRenderedSlots.append(nil)
    }
    while candidateFinderResultIconLayers.count < count {
      let icon = CALayer()
      icon.actions = OverlayPanel.noActions
      icon.contentsGravity = .resizeAspect
      icon.isHidden = true
      candidateFinderResultIconLayers.append(icon)
    }
  }

  /// Exact-fit height for `lineCount` rows of `font`, with `lineSpacing`
  /// gaps between them (no trailing gap). Replaces the previous
  /// `boundingRect`-based measurement which left an empty band below the
  /// last candidate row.
  static func candidateFinderResultsHeight(
    lineCount: Int,
    font: NSFont,
    lineSpacing: CGFloat
  ) -> CGFloat {
    let fontLineHeight = candidateFinderResultRowHeight(font: font)
    guard lineCount > 0 else { return fontLineHeight }
    let gaps = CGFloat(max(0, lineCount - 1)) * lineSpacing
    return CGFloat(lineCount) * fontLineHeight + gaps
  }

  static func candidateFinderResultRowHeight(font: NSFont) -> CGFloat {
    var height = ceil(font.ascender - font.descender + font.leading)
    if let emojiFont = CandidateEmojiSupport.emojiFont(forCandidateFontSize: font.pointSize) {
      height = max(height, ceil(emojiFont.ascender - emojiFont.descender + emojiFont.leading))
    }
    return height
  }

  static func candidateFinderFontSize(overlayFontSize: CGFloat) -> CGFloat {
    max(overlayFontSize + 1, 12)
  }

  static func candidateFinderResultAttributedLine(
    item: CandidateDisplayItem,
    marker: String,
    fontSize: CGFloat,
    baseFont: NSFont? = nil,
    boldFont: NSFont? = nil,
    emptyMessage: Bool = false
  ) -> NSAttributedString {
    let detail = candidateDetailSuffix(item)
    let line = marker + item.title + detail
    let baseFont = baseFont ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
    let boldFont = boldFont ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
    let baseColor = emptyMessage ? Self.nordSnowStorm0 : Self.nordSnowStorm1
    let selectedColor = Self.nordSnowStorm2
    let highlightColor = Self.nordAuroraYellow
    let markerColor = Self.nordAuroraPurple
    let attributed = NSMutableAttributedString(
      string: line,
      attributes: [
        .font: item.isSelected ? boldFont : baseFont,
        .foregroundColor: item.isSelected ? selectedColor : baseColor,
      ])
    if item.isSelected, !marker.isEmpty {
      attributed.addAttribute(
        .foregroundColor,
        value: markerColor,
        range: NSRange(location: 0, length: min(1, attributed.length)))
    }
    if !detail.isEmpty {
      // What an ex command runs, dimmed after its name.
      let length = (detail as NSString).length
      attributed.addAttributes(
        [.foregroundColor: Self.nordSnowStorm0, .font: baseFont],
        range: NSRange(location: attributed.length - length, length: length))
    }
    if !item.highlightedRanges.isEmpty {
      let titleCount = item.title.count
      let titleStart = line.index(line.startIndex, offsetBy: marker.count)
      var cursorOffset = 0
      var cursorIndex = titleStart
      for range in item.highlightedRanges {
        guard range.lowerBound >= 0, range.upperBound <= titleCount,
          range.lowerBound < range.upperBound
        else { continue }
        let lower: String.Index
        if range.lowerBound >= cursorOffset {
          guard
            let moved = line.index(
              cursorIndex, offsetBy: range.lowerBound - cursorOffset, limitedBy: line.endIndex)
          else { continue }
          lower = moved
        } else {
          guard
            let moved = line.index(titleStart, offsetBy: range.lowerBound, limitedBy: line.endIndex)
          else { continue }
          lower = moved
        }
        guard
          let upper = line.index(
            lower, offsetBy: range.upperBound - range.lowerBound, limitedBy: line.endIndex)
        else { continue }
        cursorOffset = range.upperBound
        cursorIndex = upper
        attributed.addAttributes(
          [.foregroundColor: highlightColor, .font: boldFont],
          range: NSRange(lower..<upper, in: line))
      }
    }
    CandidateEmojiSupport.applyEmojiFont(to: attributed, line: line, fontSize: fontSize)
    return attributed
  }

  /// The row text after the title: two spaces and the detail, or nothing.
  static func candidateDetailSuffix(_ item: CandidateDisplayItem) -> String {
    guard let detail = item.detail, !detail.isEmpty else { return "" }
    return "  " + detail
  }

  static func candidateFinderResultsWidth(
    commandPromptWidth: CGFloat,
    longestLineCharacterCount _: Int,
    fontSize _: CGFloat,
    maximumWidth _: CGFloat
  ) -> CGFloat {
    // Exactly the prompt's width: the two boxes share a left edge, so
    // matching the width makes their borders line up as one stacked
    // surface. The prompt is already clamped to the visible region, so its
    // width never bleeds off-screen. A single long candidate title still
    // doesn't widen the panel — the result rows truncate at their own edge.
    commandPromptWidth
  }

  static func candidateFinderResultsY(
    commandPromptFrame: CGRect,
    height: CGFloat,
    minimumY: CGFloat
  ) -> CGFloat {
    max(minimumY, commandPromptFrame.minY - candidateFinderPromptGap - height)
  }

  /// How many result rows fit between the command prompt's bottom edge and
  /// the screen's bottom margin (`minimumY`). Always at least 1 so a
  /// degenerate geometry still shows the top match / empty message.
  static func candidateFinderMaxVisibleRows(
    commandPromptFrame: CGRect,
    minimumY: CGFloat,
    rowHeight: CGFloat,
    lineSpacing: CGFloat,
    verticalPadding: CGFloat
  ) -> Int {
    guard rowHeight > 0 else { return 1 }
    let available =
      commandPromptFrame.minY - candidateFinderPromptGap - minimumY - verticalPadding * 2
    let rows = Int((available + lineSpacing) / (rowHeight + lineSpacing))
    return max(1, rows)
  }
}

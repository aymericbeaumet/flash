import AppKit
import XCTest

@testable import flash

final class NativeStatusBarSurfaceTests: XCTestCase {
  private let cycleKey = NativeStatusBarSurface.cycleAnimationKey
  private let effectKey = NativeStatusBarSurface.effectAnimationKey

  func testStaticValuesSnapWithoutCrossfadeAndUnchangedLanesSkipRedraw() throws {
    let surface = render("LEFT #[align=right]CPU #[fg=yellow]10%#[default] END", columns: 40)
    let leftCanvas = try XCTUnwrap(surface.canvasLayers[StatusBarOverflow.Lane.left.rawValue])
    let rightCanvas = try XCTUnwrap(surface.canvasLayers[StatusBarOverflow.Lane.right.rawValue])
    let leftDrawsBefore = leftCanvas.drawInvalidationCount
    let rightDrawsBefore = rightCanvas.drawInvalidationCount

    redraw(surface, "LEFT #[align=right]CPU #[fg=yellow]11%#[default] END", columns: 40)
    XCTAssertEqual(surface.lastRenderStats.crossfades, 0)
    XCTAssertNil(rightCanvas.animationKeys())
    XCTAssertNil(leftCanvas.animationKeys())
    XCTAssertEqual(
      leftCanvas.drawInvalidationCount, leftDrawsBefore,
      "unchanged left lane canvas must skip setNeedsDisplay on right-lane metric ticks")
    XCTAssertEqual(
      rightCanvas.drawInvalidationCount, rightDrawsBefore + 1,
      "changed right lane canvas redraws once")
    XCTAssertTrue(surface.renderedItems.contains { $0.style.text == "11%" })
  }

  func testTransitionFromCarouselToModePillClearsAnimationsAndPaintsPill() throws {
    let surface = render("#[cyc]first#[nocyc]", columns: 30)
    redraw(surface, "#[cyc]second#[nocyc]", columns: 30)
    let cycle = try XCTUnwrap(surface.cycleLayers.first)
    XCTAssertNotNil(cycle.incoming.animation(forKey: cycleKey))
    XCTAssertNotNil(cycle.existingOutgoing?.animation(forKey: cycleKey))

    redraw(surface, "#[pill]NORMAL#[nopill]", columns: 30)

    XCTAssertTrue(cycle.container.isHidden)
    XCTAssertNil(cycle.incoming.animation(forKey: cycleKey))
    XCTAssertNil(cycle.existingOutgoing?.animation(forKey: cycleKey))
    let item = try XCTUnwrap(surface.renderedItems.first)
    XCTAssertEqual(item.style.text, "NORMAL")
    XCTAssertNotNil(item.pill)
  }

  func testLiveModeTextResolvesBeforePillSizingAndPreservesLiteralText() {
    var mode = FlashStatusTextSegment(text: "N", foreground: .red)
    mode.isModeLabel = true
    mode.pill = true
    var literal = mode
    literal.isModeLabel = false
    let document = StatusFormatDocument(runs: [
      mode, FlashStatusTextSegment(text: " N ", foreground: .defaultForeground), literal,
    ])
    let surface = NativeStatusBarSurface()
    redraw(
      surface, document: document, columns: 80,
      labels: .init(normal: "N", insert: "I", command: "C"), style: .insert,
      modeText: "LONG MODE")

    XCTAssertEqual(
      surface.renderedItems.prefix(3).map(\.style.text),
      ["LONG MODE", " N ", "N"])
    XCTAssertEqual(surface.runFrames[0].width, CGFloat(9) * 13 * 0.66 + 16, accuracy: 0.001)
    XCTAssertEqual(surface.runFrames[1].minX, surface.runFrames[0].maxX, accuracy: 0.001)
    XCTAssertEqual(document.runs[0].text, "N", "Rendering must not rewrite a published model")
  }

  /// A layer's label is transient, like HYPER's: entering the layer must
  /// not widen the pill and shift the bar.
  func testALayerLabelDoesNotWidenTheModePill() {
    var mode = FlashStatusTextSegment(text: "N", foreground: .defaultForeground)
    mode.isModeLabel = true
    mode.pill = true
    let document = StatusFormatDocument(runs: [
      mode, FlashStatusTextSegment(text: " tail", foreground: .defaultForeground),
    ])
    let labels = Config.Mode.Labels(normal: "NORMAL", insert: "INSERT", command: "COMMAND")
    let base = NativeStatusBarSurface()
    redraw(
      base, document: document, columns: 80, labels: labels, style: .normal, modeText: "NORMAL")
    let layer = NativeStatusBarSurface()
    redraw(
      layer, document: document, columns: 80, labels: labels, style: .layer,
      modeText: "RESIZE-WINDOWS")
    XCTAssertEqual(layer.runFrames[0].width, base.runFrames[0].width, accuracy: 0.001)
    XCTAssertEqual(layer.runFrames[1].minX, base.runFrames[1].minX, accuracy: 0.001)
  }

  func testLiveModeTextOutsidePillChangesImmediately() {
    var mode = FlashStatusTextSegment(text: "STALE", foreground: .defaultForeground)
    mode.isModeLabel = true
    let document = StatusFormatDocument(runs: [mode])
    let surface = NativeStatusBarSurface()
    redraw(surface, document: document, columns: 40, modeText: "NORMAL")
    redraw(surface, document: document, columns: 40, style: .insert, modeText: "INSERT")

    XCTAssertEqual(surface.renderedItems.first?.style.text, "INSERT")
    XCTAssertEqual(surface.lastRenderStats.crossfades, 0)
    XCTAssertTrue(surface.canvasLayers.values.allSatisfy { $0.animationKeys()?.isEmpty != false })
  }

  func testLiveModePillPreservesEmptyPlaceholderAcrossLabelChanges() throws {
    var mode = FlashStatusTextSegment(text: "", foreground: .defaultForeground)
    mode.isModeLabel = true
    mode.pill = true
    let document = StatusFormatDocument(runs: [mode])
    let surface = NativeStatusBarSurface()
    for (input, expected) in [(" INSERT ", "INSERT"), (" \t ", ""), ("NORMAL", "NORMAL")] {
      redraw(surface, document: document, columns: 40, modeText: input)
      let item = try XCTUnwrap(surface.renderedItems.first)
      XCTAssertNotNil(item.pill)
      XCTAssertEqual(item.style.text, expected)
      XCTAssertTrue(surface.canvasLayers.values.allSatisfy { $0.animationKeys()?.isEmpty != false })
    }
  }

  func testHoverWashUpdatesImmediatelyAndBarDrawsHairlineUnderTransparentRuns() throws {
    let surface = render("A #[fg=red]B#[default] C", columns: 10)
    let first = try XCTUnwrap(surface.visibleRuns.firstIndex { $0.segment.text == "A " })
    let second = try XCTUnwrap(surface.visibleRuns.firstIndex { $0.segment.text == "B" })
    XCTAssertEqual(surface.hoverHighlight.opacity, 0)
    surface.setHoverHighlight(surface.runFrames[first])
    XCTAssertEqual(surface.hoverHighlight.opacity, 1)
    XCTAssertTrue(surface.hoverHighlight.animationKeys()?.isEmpty != false)
    surface.setHoverHighlight(surface.runFrames[second])
    XCTAssertEqual(surface.hoverHighlight.frame.minX, surface.runFrames[second].minX - 5)
    XCTAssertEqual(surface.hoverHighlight.frame.width, surface.runFrames[second].width + 10)
    XCTAssertTrue(surface.hoverHighlight.animationKeys()?.isEmpty != false)
    surface.setHoverHighlight(nil)
    XCTAssertEqual(surface.hoverHighlight.opacity, 0)
    XCTAssertTrue(surface.hoverHighlight.animationKeys()?.isEmpty != false)
    let sublayers = surface.backgroundLayer.sublayers ?? []
    XCTAssertTrue(sublayers.first === surface.hairline)
    XCTAssertTrue(sublayers.dropFirst().first === surface.centreNotch)
    XCTAssertTrue(sublayers.dropFirst(2).first === surface.hoverHighlight)
    XCTAssertTrue(surface.canvasLayers.values.allSatisfy { $0.backgroundColor == nil })
    XCTAssertEqual(surface.hairline.frame.height, 0.5)
    XCTAssertEqual(surface.backgroundLayer.colors?.count, 2)
  }

  func testHoverWashFitsFeedLabelWithoutItsLinkedSeparatorSpace() throws {
    let archive = "https://aggr.example"
    let surface = render(
      "#[pill]NORMAL#[nopill] · #[link=\(archive),popup=feed,fg=yellow]AGGR"
        + "#[fg=white] #[link=https://article.example]Article#[nolink,nopopup]",
      columns: 50)
    let label = try XCTUnwrap(surface.visibleRuns.firstIndex { $0.segment.text == "AGGR" })
    let link = try XCTUnwrap(
      surface.interactionRects(panelFrame: .zero, popupTexts: [:], popupDocuments: [:])
        .links.first { $0.url.absoluteString == archive })
    XCTAssertEqual(link.rect.minX, surface.runFrames[label].minX, accuracy: 0.001)
    XCTAssertEqual(link.rect.width, surface.cellWidth * 5, accuracy: 0.001)
    surface.setHoverHighlight(link.rect)
    XCTAssertEqual(surface.hoverHighlight.frame.minX, surface.runFrames[label].minX - 5)
    XCTAssertEqual(
      surface.hoverHighlight.frame.maxX, surface.runFrames[label].maxX + 5, accuracy: 0.001)
  }

  /// The user's AI-usage segment, rendered: each link's hint sits at the
  /// centre of its own text (the bounds its hover wash hugs), and the popup
  /// wrapping both adds no hint on the space between them.
  func testStatusHintsTargetEachLinkInAPopupAtItsWashedText() throws {
    let claude = "https://claude.ai/new#settings/usage"
    let codex = "https://chatgpt.com/settings/usage?tab=overview"
    let surface = render(
      "#[popup=ai-usage]#[link=\(claude)]Cld 91%↻6d#[nolink] "
        + "#[link=\(codex)]Cdx 26%↻6d#[nolink]#[nopopup] #[popup=cpu]CPU 3%#[nopopup]",
      columns: 50)
    let hits = surface.interactionRects(
      panelFrame: .zero, popupTexts: ["ai-usage": "usage", "cpu": "CPU"], popupDocuments: [:])
    let popup = try XCTUnwrap(hits.popups.first { $0.name == "ai-usage" })
    XCTAssertEqual(hits.hints.count, 3)
    for (hint, url) in zip(hits.hints.prefix(2), [claude, codex]) {
      let link = try XCTUnwrap(hits.links.first { $0.url.absoluteString == url })
      XCTAssertEqual(hint.action, .click(link.url))
      XCTAssertEqual(hint.popup?.name, "ai-usage")
      surface.setHoverHighlight(link.rect)
      let wash = surface.hoverHighlight.frame.insetBy(
        dx: NativeStatusBarSurface.hoverWashHorizontalPadding, dy: 0)
      XCTAssertEqual(hint.point.x, wash.midX, accuracy: 0.001)
      XCTAssertTrue(link.rect.contains(hint.point))
    }
    let gap = hits.hints[1].rect.minX - hits.hints[0].rect.maxX
    XCTAssertEqual(gap, surface.cellWidth, accuracy: 0.001)
    XCTAssertFalse(
      hits.hints.contains {
        $0.point.x > hits.hints[0].rect.maxX && $0.point.x < hits.hints[1].rect.minX
      })
    XCTAssertNotEqual(hits.hints[0].point.x, popup.rect.midX, accuracy: 1)
    // A popup-only span is still one hint, on its text.
    let cpu = try XCTUnwrap(hits.popups.first { $0.name == "cpu" })
    XCTAssertEqual(hits.hints[2].action, .hover(cpu))
    XCTAssertEqual(hits.hints[2].textBounds, cpu.textBounds)
  }

  func testHeadlinePopupCarriesTheArticleLinkAndTheNamePopupDoesNot() throws {
    let surface = render(
      "#[popup=feed]#[link=https://aggr.example]aggr#[nolink]#[nopopup] "
        + "#[popup=feed-article]#[link=https://article.example/a]Headline#[nopopup]",
      columns: 40)
    let hits = surface.interactionRects(
      panelFrame: .zero, popupTexts: ["feed": "", "feed-article": ""], popupDocuments: [:])
    let name = try XCTUnwrap(hits.popups.first { $0.name == "feed" })
    let headline = try XCTUnwrap(hits.popups.first { $0.name == "feed-article" })
    XCTAssertEqual(name.link, "https://aggr.example")
    XCTAssertEqual(headline.link, "https://article.example/a")
    XCTAssertGreaterThan(headline.rect.minX, name.rect.maxX)
  }

  func testWideHoverWashRemainsSubtle() {
    let title = String(repeating: "a", count: NativeStatusBarSurface.wideHoverCells + 1)
    let surface = render(title, columns: 40)
    surface.setHoverHighlight(surface.runFrames[0])
    XCTAssertEqual(surface.hoverHighlight.opacity, NativeStatusBarSurface.wideHoverOpacity)
  }

  func testHoverWashTrimsOnlyOuterWhitespaceAndPreservesUnicodeCellGeometry() throws {
    let surface = render("L#[link=https://example.com]  A界 B  #[nolink]R", columns: 20)
    let link = try XCTUnwrap(
      surface.interactionRects(panelFrame: .zero, popupTexts: [:], popupDocuments: [:]).links.first)
    surface.setHoverHighlight(link.rect)
    XCTAssertEqual(
      surface.hoverHighlight.frame.minX, link.rect.minX + 2 * surface.cellWidth - 5,
      accuracy: 0.001)
    XCTAssertEqual(surface.hoverHighlight.frame.width, 5 * surface.cellWidth + 10, accuracy: 0.001)
  }

  func testFirstModelPopulatesPreviouslyEmptySurfaceWithoutFocusOrModeChange() throws {
    let surface = render("", columns: 40)
    XCTAssertTrue(surface.layout.text.trimmingCharacters(in: .whitespaces).isEmpty)
    redraw(surface, "#[pill]NORMAL#[nopill] Firefox", columns: 40)
    XCTAssertFalse(surface.visibleRuns.isEmpty)
    let item = try XCTUnwrap(surface.renderedItems.first)
    let pill = try XCTUnwrap(item.pill)
    XCTAssertEqual(item.style.text, "NORMAL")
    XCTAssertEqual(pill.bottomCG, OverlayPanel.normalPalette.bottomCG)
    XCTAssertEqual(pill.topCG, OverlayPanel.normalPalette.topCG)
    XCTAssertEqual(pill.borderWidth, 1)
    let canvas = try XCTUnwrap(surface.canvasLayers[StatusBarOverflow.Lane.left.rawValue])
    XCTAssertTrue(canvas.superlayer === surface.backgroundLayer)
    XCTAssertFalse(canvas.isHidden)
  }

  func testPooledLayersDrawNativeListsFillAndNotchAtCellPositions() {
    for source in [
      "#[align=left,list=on]012345#[list=focus]678#[list=on]9ABCDEF"
        + "#[list=left-marker]<#[list=right-marker]>#[nolist]",
      "LLLL#[align=centre]CC#[align=right]RRRR#[align=notch]AB",
      "A#[fill=red]",
    ] {
      let surface = render(source, columns: 10)
      let native = StatusFormatLayout.layout(StatusFormatDocument.parse(source), columns: 10)
      XCTAssertEqual(surface.layout, native)
      XCTAssertEqual(surface.visibleRuns.map(\.segment.text).joined(), native.text)
      for (run, item) in zip(surface.visibleRuns, surface.renderedItems) {
        XCTAssertEqual(
          item.frame.minX,
          OverlayPanel.statusBarEdgePadding + CGFloat(run.column) * surface.cellWidth,
          accuracy: 0.01)
        XCTAssertEqual(
          item.frame.width, CGFloat(run.columns) * surface.cellWidth, accuracy: 0.001)
        XCTAssertEqual(item.style.text, run.segment.text)
      }
    }
    let fill = render("A#[fill=red]", columns: 10)
    // Default-background cells stay transparent so the bar fill shows through.
    XCTAssertTrue(fill.canvasLayers.values.allSatisfy { $0.backgroundColor == nil })
    XCTAssertEqual(
      fill.backgroundLayer.backgroundColor, FlashStatusTextColor.nsColor(.palette(1)).cgColor)
  }

  func testExplicitModePillReservesConfiguredWidthAndPlainLeftTextRemainsPlain() {
    let normal = render("#[pill]N#[nopill] tail", columns: 40)
    let command = render("#[pill]COMMAND#[nopill] tail", columns: 40)
    XCTAssertEqual(normal.visibleRuns.first?.columns, command.visibleRuns.first?.columns)
    XCTAssertNotNil(normal.renderedItems.first?.pill)
    let plain = render("N tail", columns: 40)
    XCTAssertTrue(plain.renderedItems.allSatisfy { $0.pill == nil })
    XCTAssertEqual(plain.layout.text.trimmingCharacters(in: .whitespaces), "N tail")
  }

  func testModePillKeepsLegacyPointWidthCenteredLabelAndRetinaOutline() throws {
    let labels = Config.Mode.Labels(normal: "NORMAL", insert: "INSERT", command: "COMMAND")
    let expectedWidth = CGFloat(7) * 13 * 0.66 + 16
    for (label, style) in [
      ("NORMAL", OverlayModeBadgeStyle.normal), ("INSERT", .insert), ("TERMINAL", .normal),
    ] {
      let surface = NativeStatusBarSurface()
      redraw(surface, "#[pill]\(label)#[nopill] tail", columns: 40, labels: labels, style: style)
      let item = try XCTUnwrap(surface.renderedItems.first)
      let pill = try XCTUnwrap(item.pill)
      XCTAssertEqual(item.frame.width, expectedWidth, accuracy: 0.001)
      XCTAssertEqual(item.textRect.width, expectedWidth, accuracy: 0.001)
      XCTAssertEqual(pill.cornerRadius, 4)
      XCTAssertEqual(pill.borderWidth, style == .normal ? 1 : 0)
      XCTAssertEqual(item.style.text, label)
      XCTAssertEqual(item.textRect.midX, expectedWidth / 2, accuracy: 0.001)
      XCTAssertEqual(
        surface.renderedItems[1].frame.minX,
        OverlayPanel.statusBarEdgePadding + expectedWidth, accuracy: 0.001)
      let canvas = try XCTUnwrap(surface.canvasLayers[StatusBarOverflow.Lane.left.rawValue])
      XCTAssertEqual(canvas.contentsScale, 2)
    }
  }

  func testPillInteractionBoundsUseTheSamePointSpacingAsDrawnText() {
    let surface = render("#[pill]N#[nopill,link=https://example.com]tail", columns: 40)
    let link = surface.interactionRects(panelFrame: .zero, popupTexts: [:], popupDocuments: [:])
      .links[0]
    XCTAssertEqual(link.rect.minX, surface.runFrames[1].minX, accuracy: 0.001)
    XCTAssertEqual(link.rect.minX, surface.runFrames[0].maxX, accuracy: 0.001)
  }

  func testPillOnlyRemovesLayoutPaddingAndKeepsConfiguredLabelSpaces() {
    let surface = render("#[pill] N #[nopill]", columns: 40)
    XCTAssertEqual(surface.renderedItems.first?.style.text, " N ")
  }

  func testPillPointSpacingKeepsRightAnchorAndUnrelatedNotch() {
    let right = render("#[align=right,pill]N#[nopill]tail", columns: 40)
    let index = right.visibleRuns.firstIndex { $0.segment.text == "tail" }!
    XCTAssertEqual(
      right.runFrames[index].maxX,
      OverlayPanel.statusBarEdgePadding + CGFloat(right.availableColumns) * right.cellWidth,
      accuracy: 0.001)
    XCTAssertEqual(
      right.runFrames[index - 1].maxX,
      right.runFrames[index].minX, accuracy: 0.001)
    let plain = render("#[align=notch]CENTER", columns: 40)
    let pill = render("#[pill]N#[nopill] tail#[align=notch]CENTER", columns: 40)
    let plainIndex = plain.visibleRuns.firstIndex { $0.segment.text == "CENTER" }!
    let pillIndex = pill.visibleRuns.firstIndex { $0.segment.text == "CENTER" }!
    XCTAssertEqual(plain.runFrames[plainIndex], pill.runFrames[pillIndex])
  }

  func testNotchHidesTheNotchLaneAndClipsCellsOnTheHousing() {
    let notch = CGRect(x: 160, y: 0, width: 45, height: 30)
    let surface = render(
      "#[link=https://example.com]abcdefghijklmnopqrstuvwxyz0123456789"
        + "#[align=centre]HIDDEN#[align=notch]NOTCH#[align=right]RIGHT",
      columns: 50, notch: notch)
    let drawn = surface.visibleRuns.map(\.segment.text).joined()
    XCTAssertFalse(drawn.contains("NOTCH"), drawn)
    XCTAssertFalse(drawn.contains("HIDDEN"), drawn)
    XCTAssertTrue(drawn.contains("RIGHT"), drawn)
    let excluded = notch.insetBy(dx: -OverlayPanel.statusBarNotchMargin, dy: -100)
    for frame in surface.runFrames {
      XCTAssertFalse(frame.intersects(excluded))
    }
    let hits = surface.interactionRects(panelFrame: .zero, popupTexts: [:], popupDocuments: [:])
    XCTAssertFalse(hits.links.isEmpty)
    XCTAssertTrue(hits.links.allSatisfy { !$0.rect.intersects(excluded) })
  }

  func testOnlyClosedNativeRangesCreateActionsAndExplicitLinksHavePriority() {
    let source =
      "#[range=user|closed]a#[bold]b#[norange]"
      + "#[link=https://example.com,range=user|unclosed]c"
    let surface = render(source, columns: 20)
    let links = surface.interactionRects(panelFrame: .zero, popupTexts: [:], popupDocuments: [:])
      .links
    XCTAssertEqual(links.first?.url.absoluteString, "https://example.com")
    XCTAssertTrue(
      links.contains { $0.url == FlashStatusBarRenderer.rangeActionURL(name: "closed") })
    XCTAssertFalse(
      links.contains { $0.url == FlashStatusBarRenderer.rangeActionURL(name: "unclosed") })
    let closed = links.filter { $0.url == FlashStatusBarRenderer.rangeActionURL(name: "closed") }
    XCTAssertEqual(closed.count, 1)
    XCTAssertEqual(
      closed.first?.rect.width ?? 0,
      surface.cellWidth * CGFloat(surface.layout.ranges[0].columns.count), accuracy: 0.001)
  }

  func testRepeatedRenderKeepsPooledLayersAndAnimationPhaseWhileCyclesTransition() throws {
    let surface = render(
      "#[blink,overline,curly-underscore]X#[noblink,nounderscore,nooverline,cyc]one", columns: 20)
    let firstEffect = try XCTUnwrap(surface.effectLayers.first)
    let animation = firstEffect.layer.animation(forKey: effectKey)
    XCTAssertNotNil(animation)
    let firstItem = try XCTUnwrap(firstEffect.layer.snapshot?.items.first)
    XCTAssertTrue(firstItem.style.overline)
    XCTAssertTrue(firstItem.style.underline)
    XCTAssertEqual(firstItem.style.underlineStyle, .curly)

    redraw(
      surface, "#[blink,overline,curly-underscore]X#[noblink,nounderscore,nooverline,cyc]two",
      columns: 20)
    XCTAssertTrue(surface.effectLayers.first === firstEffect)
    XCTAssertEqual(firstEffect.layer.animation(forKey: effectKey)?.beginTime, animation?.beginTime)
    let cycle = try XCTUnwrap(surface.cycleLayers.first)
    XCTAssertTrue(cycle.incoming.animation(forKey: cycleKey) is CAAnimationGroup)
  }

  /// A line reached by stepping back plays the same push mirrored: it comes
  /// down from above while the old line leaves through the bottom, on the
  /// same duration and curve.
  func testABackwardCarouselLinePushesDownFromAbove() throws {
    let surface = render("NEWS #[cyc=k]second#[nocyc] CPU 10%", columns: 40)
    redraw(surface, "NEWS #[cyc=k,cycback]first#[nocyc] CPU 10%", columns: 40)
    let article = try XCTUnwrap(surface.cycleLayers.first)
    let lineHeight = article.container.frame.height
    let incoming = article.incoming.animation(forKey: cycleKey) as? CAAnimationGroup
    let fall = incoming?.animations?.compactMap { $0 as? CABasicAnimation }
    XCTAssertEqual(fall?[1].fromValue as? CGFloat, lineHeight)
    XCTAssertEqual(fall?[1].toValue as? CGFloat, 0)
    let leaving = article.existingOutgoing?.animation(forKey: cycleKey) as? CAAnimationGroup
    let push = leaving?.animations?.compactMap { $0 as? CABasicAnimation }
    XCTAssertEqual(push?[1].fromValue as? CGFloat, 0)
    XCTAssertEqual(push?[1].toValue as? CGFloat, -lineHeight)
    XCTAssertEqual(incoming?.duration, NativeStatusBarSurface.cycleTransitionDuration)
    XCTAssertEqual(
      article.existingOutgoing?.snapshot?.items.map(\.style.text).joined(), "second")

    // The next forward change rises from below again.
    article.incoming.removeAllAnimations()
    redraw(surface, "NEWS #[cyc=k]second#[nocyc] CPU 10%", columns: 40)
    let rise = (article.incoming.animation(forKey: cycleKey) as? CAAnimationGroup)?.animations?
      .compactMap { $0 as? CABasicAnimation }
    XCTAssertEqual(rise?[1].fromValue as? CGFloat, -lineHeight)
  }

  func testCarouselSlidesUpOnlyOnArticleChangesAndClearsWhenLayerBecomesAMetric() throws {
    let surface = render("NEWS #[cyc]first#[nocyc] CPU 10%", columns: 40)
    XCTAssertTrue(surface.cycleLayers.allSatisfy { $0.incoming.animation(forKey: cycleKey) == nil })
    redraw(surface, "NEWS #[cyc]second#[nocyc] CPU 20%", columns: 40)
    let article = try XCTUnwrap(surface.cycleLayers.first)
    let incoming = article.incoming.animation(forKey: cycleKey) as? CAAnimationGroup
    let rise = incoming?.animations?.compactMap { $0 as? CABasicAnimation }
    XCTAssertEqual(rise?.map(\.keyPath), ["opacity", "transform.translation.y"])
    XCTAssertEqual(incoming?.duration, NativeStatusBarSurface.cycleTransitionDuration)
    let lineHeight = article.container.frame.height
    // The new line rises the full bar height from below while fading in ...
    XCTAssertEqual(rise?[1].fromValue as? CGFloat, -lineHeight)
    XCTAssertEqual(rise?[1].toValue as? CGFloat, 0)
    XCTAssertEqual(rise?[0].fromValue as? CGFloat, 0)
    XCTAssertEqual(rise?[0].toValue as? CGFloat, 1)
    // ... and the old line is pushed the same distance up while fading out,
    // in lockstep.
    let leaving = article.existingOutgoing?.animation(forKey: cycleKey) as? CAAnimationGroup
    let push = leaving?.animations?.compactMap { $0 as? CABasicAnimation }
    XCTAssertEqual(push?[1].fromValue as? CGFloat, 0)
    XCTAssertEqual(push?[1].toValue as? CGFloat, lineHeight)
    XCTAssertEqual(push?[0].fromValue as? CGFloat, 1)
    XCTAssertEqual(push?[0].toValue as? CGFloat, 0)
    XCTAssertEqual(leaving?.duration, incoming?.duration)
    XCTAssertEqual(leaving?.beginTime, incoming?.beginTime)
    XCTAssertEqual(article.existingOutgoing?.snapshot?.items.map(\.style.text).joined(), "first")
    XCTAssertEqual(article.existingOutgoing?.opacity, 0)
    XCTAssertTrue(
      surface.canvasLayers.values.allSatisfy { $0.animation(forKey: cycleKey) == nil })
    article.incoming.removeAllAnimations()
    article.existingEffect?.removeAllAnimations()
    redraw(surface, "NEWS #[cyc]second#[nocyc] CPU 30%", columns: 40)
    XCTAssertNil(article.incoming.animation(forKey: cycleKey))
    redraw(surface, "NEWS #[cyc]third#[nocyc] CPU 30%", columns: 40)
    XCTAssertNotNil(article.incoming.animation(forKey: cycleKey))
    redraw(surface, "NEWS #[fg=red]CPU 40%#[default] MEM 50%", columns: 40)
    XCTAssertTrue(article.container.isHidden)
    XCTAssertNil(article.incoming.animation(forKey: cycleKey))
    XCTAssertNil(article.existingEffect?.animation(forKey: cycleKey))
  }

  func testCarouselMovesUnchangedArrowAndDomainWithTheChangedArticle() throws {
    func source(
      _ title: String, url: String = "https://example.com/a", popup: String = "feed-a"
    ) -> String {
      "NEWS #[cyc,popup=\(popup),link=\(url)]\(title)#[nolink] #[fg=yellow]example.com "
        + "#[link=\(url)]↗#[nolink,nocyc,nopopup,default] CPU 10%"
    }
    let surface = render(source("first"), columns: 60)
    redraw(surface, source("other"), columns: 60)
    let cyclic = surface.visibleRuns.indices.filter { surface.visibleRuns[$0].segment.cycle }
    XCTAssertGreaterThan(cyclic.count, 2)
    XCTAssertEqual(surface.cycleLayers.filter { !$0.container.isHidden }.count, 1)
    let group = try XCTUnwrap(surface.cycleLayers.first)
    // Title, yellow domain and arrow are all painted inside the single sliding group layer.
    XCTAssertEqual(group.incoming.snapshot?.items.count, cyclic.count)
    XCTAssertNotNil(group.incoming.animation(forKey: cycleKey))
    XCTAssertEqual(
      group.existingOutgoing?.snapshot?.items.map(\.style.text).joined(),
      "first example.com ↗")
    group.removeAllAnimations()

    redraw(surface, source("other"), columns: 60)
    XCTAssertNil(group.incoming.animation(forKey: cycleKey))
    redraw(surface, source("other", url: "https://example.com/b"), columns: 60)
    XCTAssertNotNil(group.incoming.animation(forKey: cycleKey))
    XCTAssertTrue(
      surface.canvasLayers.values.allSatisfy { $0.animation(forKey: cycleKey) == nil })
    group.removeAllAnimations()

    redraw(surface, source("other", url: "https://example.com/b", popup: "feed-b"), columns: 60)
    XCTAssertNotNil(group.incoming.animation(forKey: cycleKey))
    redraw(surface, "NEWS #[fg=red]CPU 40%#[default] MEM 50%", columns: 60)
    XCTAssertTrue(group.container.isHidden)
    XCTAssertNil(group.incoming.animation(forKey: cycleKey))
    XCTAssertNil(group.existingEffect?.animation(forKey: cycleKey))
  }

  func testCarouselReBudgetByAnotherLaneDoesNotPushTheSameArticle() throws {
    func source(right: String, url: String = "https://example.com/a") -> String {
      "NEWS #[cyc,link=\(url),popup=feed]#[shrink]a long article title that overflows the lane"
        + "#[noshrink]#[nolink] (example.com) #[link=\(url)]↗#[nolink,nocyc,nopopup]"
        + "#[align=right]\(right)"
    }
    let surface = render(source(right: "CPU 9%"), columns: 50)
    let cyclic = surface.visibleRuns.indices.filter { surface.visibleRuns[$0].segment.cycle }
    XCTAssertGreaterThan(cyclic.count, 1)
    let full = surface.visibleRuns.filter(\.segment.cycle).map(\.segment.text).joined()
    XCTAssertTrue(full.contains("…"), full)
    // The two side segments share the bar. A longer right value is cut inside
    // the right segment; it does not take columns from the article, and the
    // same article does not push.
    redraw(surface, source(right: "CPU 10% MEM 40% NET 1.2MiB"), columns: 50)
    let contracted = surface.visibleRuns.filter(\.segment.cycle).map(\.segment.text).joined()
    XCTAssertEqual(contracted, full)
    XCTAssertTrue(text(surface, .right).hasPrefix("…"))
    XCTAssertTrue(surface.cycleLayers.allSatisfy { $0.incoming.animation(forKey: cycleKey) == nil })
    // A new article still pushes.
    redraw(
      surface, source(right: "CPU 10% MEM 40% NET 1.2MiB", url: "https://example.com/b"),
      columns: 50)
    XCTAssertNotNil(try XCTUnwrap(surface.cycleLayers.first).incoming.animation(forKey: cycleKey))
  }

  /// Moving an overflow cut onto a one-cell glyph swaps it for the ellipsis
  /// in the same cell without triggering any animation.
  func testCutLandingOnAGlyphSnapsWithoutAnimation() {
    let surface = render("#[shrink]éé", columns: 2)
    XCTAssertEqual(surface.visibleRuns.map(\.segment.text).joined(), "éé")
    redraw(surface, "#[shrink]éé", columns: 1)
    XCTAssertEqual(surface.visibleRuns.first?.segment.text, "…")
    XCTAssertEqual(surface.lastRenderStats.crossfades, 0)
    XCTAssertTrue(surface.canvasLayers.values.allSatisfy { $0.animationKeys()?.isEmpty != false })
  }

  /// A right segment that gains a leading ellipsis snaps cleanly without
  /// triggering any animation.
  func testRightSegmentReBudgetSnapsWithoutAnimation() {
    let surface = render("#[align=right]abcdefghij", columns: 10)
    XCTAssertEqual(text(surface, .right), "abcdefghij")
    redraw(surface, "#[align=right]abcdefghijk", columns: 10)
    XCTAssertEqual(text(surface, .right), "…cdefghijk")
    XCTAssertEqual(surface.lastRenderStats.crossfades, 0)
    XCTAssertTrue(surface.canvasLayers.values.allSatisfy { $0.animationKeys()?.isEmpty != false })
  }

  func testTruncationEquivalenceIgnoresEllipsisAndTrailingSpaceOnly() {
    XCTAssertTrue(NativeStatusBarSurface.truncationEquivalent("Hello wor…", "Hello world"))
    XCTAssertTrue(NativeStatusBarSurface.truncationEquivalent("Hello world ", "Hello"))
    XCTAssertTrue(NativeStatusBarSurface.truncationEquivalent("", "Hello"))
    XCTAssertTrue(NativeStatusBarSurface.truncationEquivalent("…fghij", "abcdefghij"))
    XCTAssertTrue(NativeStatusBarSurface.truncationEquivalent("…234567890", "AB 1234567890"))
    XCTAssertFalse(NativeStatusBarSurface.truncationEquivalent("first", "other"))
    XCTAssertFalse(NativeStatusBarSurface.truncationEquivalent("Hello…", "Help"))
    XCTAssertFalse(NativeStatusBarSurface.truncationEquivalent(" Hello", "Hello"))
    XCTAssertTrue(StatusRunRenderer.onlyCutMoved("abcdefghij", "…bcdefghij"))
    XCTAssertTrue(StatusRunRenderer.onlyCutMoved("Hello world", "Hello wor…"))
    XCTAssertFalse(StatusRunRenderer.onlyCutMoved("abcdefghij", "xyz"))
  }

  func testDrawnNotchTracesTheHousingOutline() {
    // The housing is widest flush with the top edge, flares inward through
    // the top corners rather than meeting the bezel square, runs straight
    // down its sides, and rounds its two bottom corners.
    let rect = CGRect(x: 100, y: 0, width: 185, height: 30)
    let path = NativeStatusBarSurface.centreNotchPath(in: rect, height: rect.height)
    let fillet = NativeStatusBarSurface.notchTopFilletRadius
    let radius = NativeStatusBarSurface.notchCornerRadius
    XCTAssertEqual(path.boundingBox.minX, rect.minX, accuracy: 0.001)
    XCTAssertEqual(path.boundingBox.maxX, rect.maxX, accuracy: 0.001)
    XCTAssertEqual(path.boundingBox.height, rect.height, accuracy: 0.001)

    // Full width along the top edge ...
    XCTAssertTrue(path.contains(CGPoint(x: rect.midX, y: rect.height - 0.5)))
    // ... narrowing through the top corners, so the extreme corner is cut.
    XCTAssertFalse(path.contains(CGPoint(x: rect.minX + 0.5, y: rect.height - 0.5)))
    XCTAssertFalse(path.contains(CGPoint(x: rect.maxX - 0.5, y: rect.height - 0.5)))

    // Straight sides below the fillets, inset by exactly the fillet.
    let side = rect.height - fillet - 1
    XCTAssertTrue(path.contains(CGPoint(x: rect.minX + fillet + 0.5, y: side)))
    XCTAssertFalse(path.contains(CGPoint(x: rect.minX + fillet - 0.5, y: side)))
    XCTAssertTrue(path.contains(CGPoint(x: rect.maxX - fillet - 0.5, y: side)))
    XCTAssertFalse(path.contains(CGPoint(x: rect.maxX - fillet + 0.5, y: side)))
    XCTAssertTrue(path.contains(CGPoint(x: rect.minX + fillet + 0.5, y: radius + 1)))

    // Both bottom corners are rounded away, the edge between them solid.
    XCTAssertFalse(path.contains(CGPoint(x: rect.minX + fillet + 0.5, y: 0.5)))
    XCTAssertFalse(path.contains(CGPoint(x: rect.maxX - fillet - 0.5, y: 0.5)))
    XCTAssertTrue(path.contains(CGPoint(x: rect.midX, y: 0.5)))

    // A squat bar degrades to a rounded stub, never an inverted or
    // self-intersecting path.
    let squat = NativeStatusBarSurface.centreNotchPath(
      in: CGRect(x: 0, y: 0, width: 12, height: 4), height: 4)
    XCTAssertEqual(squat.boundingBox.width, 12, accuracy: 0.001)
    XCTAssertEqual(squat.boundingBox.height, 4, accuracy: 0.001)
  }

  /// A full right lane on the 16-inch menu bar starts a fraction of a point
  /// inside a 6pt notch margin. That overlap used to discard the whole first
  /// glyph (the C of Cld). The 4pt default keeps it, still outside the housing.
  func testOnePointLessNotchMarginKeepsTheGlyphBesideTheHousing() throws {
    XCTAssertEqual(Config.StatusBar().notchMargin, 4)
    let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    let cellWidth = ("M" as NSString).size(withAttributes: [.font: font]).width
    let screenWidth: CGFloat = 1728
    let notch = CGRect(x: 771, y: 0, width: 185, height: 32)
    let padding = OverlayPanel.statusBarEdgePadding
    let columns = Int((screenWidth - padding * 2) / cellWidth)
    let previous = FlashTunables.statusBarNotchMargin
    defer { FlashTunables.statusBarNotchMargin = previous }

    let boundary = (0..<columns).first { column in
      let x = padding + CGFloat(column) * cellWidth
      let overlap = notch.maxX + 6 - x
      return overlap > 0 && overlap < 1
    }
    let column = try XCTUnwrap(
      boundary, "the 16-inch housing no longer clips a cell by under a point")
    let text = "C" + String(repeating: "x", count: columns - column - 1)
    let document = StatusFormatDocument.parse("#[align=right]\(text)")

    func paint(margin: Double) -> NativeStatusBarSurface {
      FlashTunables.statusBarNotchMargin = margin
      let surface = NativeStatusBarSurface()
      surface.render(
        document: document,
        barFrame: CGRect(x: 0, y: 0, width: screenWidth, height: 32),
        screenFrame: CGRect(x: 0, y: 0, width: screenWidth, height: 1117),
        scale: 2, notch: notch, font: font,
        labels: .init(normal: "N", insert: "INSERT", command: "COMMAND"),
        palette: OverlayPanel.normalPalette, modeStyle: .normal, modeText: "N")
      return surface
    }

    let clipped = paint(margin: 6).visibleRuns.map(\.segment.text).joined()
    XCTAssertFalse(clipped.contains("C"), clipped)

    let kept = paint(margin: 4)
    let drawn = kept.visibleRuns.map(\.segment.text).joined()
    XCTAssertTrue(drawn.contains("C"), drawn)
    let index = try XCTUnwrap(kept.visibleRuns.firstIndex { $0.segment.text.contains("C") })
    let runText = kept.visibleRuns[index].segment.text
    let mark = try XCTUnwrap(runText.firstIndex(of: "C"))
    let offset = runText.distance(from: runText.startIndex, to: mark)
    let glyphX = kept.runFrames[index].minX + CGFloat(offset) * kept.cellWidth
    XCTAssertGreaterThanOrEqual(glyphX, notch.maxX)
  }

  func testDrawnAndRealNotchesReserveTheSameClearance() {
    // A drawn recess is the real housing's width, so the lanes have to clear
    // it by the housing's margin too — otherwise the bar would lay out
    // differently on a notched Mac and on an external display.
    let previous = FlashTunables.statusBarNotchMargin
    defer { FlashTunables.statusBarNotchMargin = previous }
    for margin in [0.0, 6.0, 14.0] {
      FlashTunables.statusBarNotchMargin = margin
      let physical = CGRect(x: 771, y: 0, width: 185, height: 32)
      let real = StatusBarSegments.make(
        barWidth: 1728, cellWidth: 8, edgePadding: 13, notchMargin: CGFloat(margin),
        notchWidth: 185, gutterColumns: 2, hasLeft: true, hasRight: true, hasNotch: true,
        centreContentColumns: 6, physicalNotch: physical, minimumLaneColumns: 8)
      let drawn = StatusBarSegments.make(
        barWidth: 1728, cellWidth: 8, edgePadding: 13, notchMargin: CGFloat(margin),
        notchWidth: 185, gutterColumns: 2, hasLeft: true, hasRight: true, hasNotch: true,
        centreContentColumns: 6, physicalNotch: nil, minimumLaneColumns: 8)
      XCTAssertEqual(drawn.notch.minX - drawn.left.maxX, CGFloat(margin), accuracy: 0.001)
      XCTAssertEqual(drawn.right.minX - drawn.notch.maxX, CGFloat(margin), accuracy: 0.001)
      XCTAssertEqual(real.notch.minX - real.left.maxX, CGFloat(margin), accuracy: 0.001)
      XCTAssertEqual(real.right.minX - real.notch.maxX, CGFloat(margin), accuracy: 0.001)
    }
  }

  func testNotchDrawsARecessedNotchOfTheRealHousingWidth() throws {
    let columns = 60
    let notchWidth: CGFloat = 185
    let source =
      String(repeating: "L", count: 40) + "#[align=notch]CENTRE#[align=right]"
      + String(repeating: "R", count: 40)
    let surface = render(source, columns: columns, notchWidth: notchWidth)
    XCTAssertFalse(surface.centreNotch.isHidden)
    let notch = try XCTUnwrap(surface.centreNotch.path).boundingBox
    let bar = surface.backgroundLayer.frame
    let margin = OverlayPanel.statusBarNotchMargin
    let edge = OverlayPanel.statusBarEdgePadding
    XCTAssertEqual(notch.width, notchWidth, accuracy: 0.51)
    XCTAssertEqual(notch.midX, bar.midX, accuracy: 0.51)
    XCTAssertEqual(notch.height, bar.height, accuracy: 0.001)
    let centre = try XCTUnwrap(surface.visibleRuns.firstIndex { $0.segment.text == "CENTRE" })
    XCTAssertTrue(notch.contains(surface.runFrames[centre]))
    let left = try glyphSpan(surface, alignments: [.left, .default])
    let right = try glyphSpan(surface, alignments: [.right])
    XCTAssertEqual(left.minX, edge, accuracy: 0.01)
    // The fixture bar is a fraction over an integral column grid. The right
    // segment ends on that requested edge; the background layer is snapped.
    let requested = surface.cellWidth * CGFloat(columns) + edge * 2 + 0.001
    XCTAssertEqual(right.maxX, requested - edge, accuracy: 0.01)
    let leftGap = notch.minX - left.maxX
    let rightGap = right.minX - notch.maxX
    XCTAssertGreaterThanOrEqual(leftGap, margin - 0.51)
    XCTAssertGreaterThanOrEqual(rightGap, margin - 0.51)
    XCTAssertEqual(leftGap, rightGap, accuracy: 0.51, "the two notch gaps differ")
    for (index, run) in surface.visibleRuns.enumerated()
    where run.segment.alignment != .notch && !run.segment.text.allSatisfy(\.isWhitespace) {
      let frame = surface.runFrames[index]
      XCTAssertTrue(
        frame.maxX <= notch.minX - margin + 0.51 || frame.minX >= notch.maxX + margin - 0.51,
        "run '\(run.segment.text)' frame=\(frame) crowds the notch \(notch)")
    }
    XCTAssertEqual(
      surface.centreNotch.fillColor,
      OverlayPanel.sunken(OverlayPanel.nordPolarNight0, by: OverlayPanel.statusBarNotchSink).cgColor
    )
    // The recess sits under the hover wash and the run containers.
    let sublayers = try XCTUnwrap(surface.backgroundLayer.sublayers)
    let notchIndex = try XCTUnwrap(sublayers.firstIndex { $0 === surface.centreNotch })
    let washIndex = try XCTUnwrap(sublayers.firstIndex { $0 === surface.hoverHighlight })
    XCTAssertLessThan(notchIndex, washIndex)
    let renderedSublayers = Set(
      surface.canvasLayers.values.map(ObjectIdentifier.init)
        + surface.cycleLayers.map { ObjectIdentifier($0.container) }
        + surface.effectLayers.map { ObjectIdentifier($0.layer) })
    XCTAssertTrue(
      sublayers.suffix(from: washIndex + 1).allSatisfy {
        renderedSublayers.contains(ObjectIdentifier($0))
      })
    // A longer centre label is cut inside the housing. The recess stays the
    // housing width.
    let notchPathBefore = surface.centreNotch.path
    redraw(
      surface,
      source.replacingOccurrences(
        of: "CENTRE", with: "A MUCH LONGER CENTRE LABEL THAT CANNOT FIT THE HOUSING"),
      columns: columns, notchWidth: notchWidth)
    let fixed = try XCTUnwrap(surface.centreNotch.path).boundingBox
    XCTAssertEqual(fixed.width, notch.width, accuracy: 0.001)
    XCTAssertTrue(
      surface.centreNotch.path === notchPathBefore,
      "unchanged notch geometry must not rebuild centreNotch.path")
    let clipped = surface.visibleRuns.filter { $0.segment.alignment == .notch }
    XCTAssertTrue(clipped.contains { $0.segment.text.hasSuffix("…") })
    let interior =
      notchWidth
      - CGFloat(NativeStatusBarSurface.centreGutterColumns * 2) * surface.cellWidth
    XCTAssertLessThanOrEqual(
      clipped.reduce(0) { $0 + $1.columns },
      Int(floor(interior / surface.cellWidth)))
    // No centre, or a physical notch (which hides the centre): no recess.
    redraw(surface, "LEFT#[align=right]RIGHT", columns: columns, notchWidth: notchWidth)
    XCTAssertTrue(surface.centreNotch.isHidden)
    redraw(
      surface, source, columns: columns, notch: CGRect(x: 200, y: 0, width: 45, height: 30),
      notchWidth: notchWidth)
    XCTAssertTrue(surface.centreNotch.isHidden)
  }

  func testFeedLabelTitleAndDomainSlideAsOneArticle() throws {
    func line(_ title: String, _ domain: String, _ url: String) -> String {
      "#[fg=#EBCB8B]AGGR#[fg=colour245] #[cyc]#[link=\(url)]#[shrink]\(title)"
        + "#[noshrink] (\(domain))#[nolink]#[nocyc]"
    }
    let surface = render(
      line("Hi café", "one.example", "https://aggr.example/1"), columns: 80)
    let articleRuns = surface.visibleRuns.filter(\.segment.cycle)
    XCTAssertEqual(articleRuns.map(\.segment.text), ["Hi café (one.example)"])
    redraw(
      surface, line("A much longer headline", "two.example", "https://aggr.example/2"), columns: 80)
    let article = try XCTUnwrap(
      surface.visibleRuns.enumerated().first {
        $0.element.segment.cycle && $0.element.segment.text.contains("two.example")
      })
    XCTAssertTrue(article.element.segment.text.contains("A much longer headline"))
    XCTAssertEqual(surface.visibleRuns.filter(\.segment.cycle).count, 1)
    let group = try XCTUnwrap(surface.cycleLayers.first)
    let motion = try XCTUnwrap(group.incoming.animation(forKey: cycleKey) as? CAAnimationGroup)
    let paths = (motion.animations ?? []).compactMap { ($0 as? CABasicAnimation)?.keyPath }
    XCTAssertTrue(paths.contains("transform.translation.y"))
    XCTAssertFalse(paths.contains("transform.translation.x"))
    XCTAssertNil(group.container.animation(forKey: cycleKey))
    let outgoing = group.existingOutgoing?.snapshot?.items.map(\.style.text).joined() ?? ""
    XCTAssertTrue(outgoing.contains("Hi café"))
    XCTAssertTrue(outgoing.contains("one.example"))
  }

  func testIndependentCarouselGroupsDoNotAnimateEachOther() throws {
    let surface = render("A #[cyc]one#[nocyc] B #[cyc]two#[nocyc]", columns: 40)
    redraw(surface, "A #[cyc]new#[nocyc] B #[cyc]two#[nocyc]", columns: 40)
    XCTAssertEqual(surface.cycleLayers.filter { !$0.container.isHidden }.count, 2)
    XCTAssertNotNil(surface.cycleLayers[0].incoming.animation(forKey: cycleKey))
    XCTAssertNil(surface.cycleLayers[1].incoming.animation(forKey: cycleKey))
  }

  func testUnicodeClustersMergeWithoutLayerExplosionAndKeepNativeCellColumns() throws {
    let surface = render("#[link=https://example.com]👩‍💻🇫🇷A", columns: 20)
    XCTAssertEqual(
      surface.activeLayerCount, 1, "Unicode clusters must not explode into per-char layers")
    let run = try XCTUnwrap(surface.visibleRuns.first)
    XCTAssertEqual(run.segment.text, "👩‍💻🇫🇷A")
    XCTAssertEqual(run.columns, 5)
    XCTAssertEqual(
      surface.runFrames[0].width, CGFloat(5) * surface.cellWidth, accuracy: 0.001)
    let link = try XCTUnwrap(
      surface.interactionRects(panelFrame: .zero, popupTexts: [:], popupDocuments: [:]).links.first)
    XCTAssertEqual(link.rect.width, CGFloat(5) * surface.cellWidth, accuracy: 0.001)
  }

  func testBusyUnicodeStatusBarUsesAtMostFiveLayersAndPaintsNonEmptyPixels() throws {
    let source =
      "#[align=left]#[pill]NORMAL#[nopill] · #[fg=#EBCB8B]aggr#[default] "
      + "#[cyc]Headline 👩‍💻 🇫🇷 ↗#[nocyc]"
      + "#[align=centre]Firefox"
      + "#[align=right]Cld 91%↻6d Cdx 26%↻6d · CPU 12% MEM 54% · Mon Nov 30 14:27"
    let surface = render(source, columns: 140, notchWidth: 185)
    XCTAssertLessThanOrEqual(
      surface.activeLayerCount, 5,
      "left/centre/right canvases + 1 carousel group must stay <= 5 layers, not 30-80 CATextLayers")
    // Verify the CoreText canvas actually paints visible pixels into a Retina CGContext.
    let leftCanvas = try XCTUnwrap(surface.canvasLayers[StatusBarOverflow.Lane.left.rawValue])
    let width = max(1, Int(ceil(leftCanvas.bounds.width * 2)))
    let height = max(1, Int(ceil(leftCanvas.bounds.height * 2)))
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let ctx = try XCTUnwrap(
      CGContext(
        data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.scaleBy(x: 2, y: 2)
    leftCanvas.draw(in: ctx)
    XCTAssertTrue(bytes.contains { $0 != 0 }, "CoreText canvas must paint non-transparent pixels")
  }

  func testShrinkSpanGivesWayBeforeTheSectionTail() {
    let surface = render("HN #[shrink]abcdefghijklmnopqrstuvwxyz#[noshrink] END", columns: 14)
    XCTAssertEqual(surface.layout.text, "HN abcdef… END")
    // Unmarked text used to fall to tmux's silent clip ("abcdefghijklmn");
    // a section with no `#[shrink]` span now loses its own tail with an
    // ellipsis, the default truncation point.
    let unmarked = render("abcdefghijklmnopqrstuvwxyz END", columns: 14)
    XCTAssertEqual(unmarked.layout.text, "abcdefghijklm…")
  }

  /// Each segment is cut to its own width. An unmarked right segment starts
  /// with an ellipsis; a shrink span elsewhere does not spend the right
  /// segment's budget.
  func testUnmarkedRightSegmentStartsWithEllipsisInsideItsOwnWidth() {
    let right = "CPU 10% MEM 20% 12:34"
    let columns = 30
    let surface = render(
      "HN #[shrink]" + String(repeating: "a", count: 30) + "#[noshrink]#[align=right]" + right,
      columns: columns)
    XCTAssertTrue(text(surface, .left).hasSuffix("…"))
    XCTAssertTrue(text(surface, .left).hasPrefix("HN a"))
    XCTAssertTrue(text(surface, .right).hasPrefix("…"))
    XCTAssertTrue(text(surface, .right).hasSuffix("12:34"))
    XCTAssertFalse(text(surface, .right).contains(right))
  }

  /// A centred name stays inside the housing. A long one ends with an ellipsis;
  /// the recess keeps the housing width for a short name too.
  func testLongCentredLabelStaysInsideTheHousing() throws {
    let columns = 200
    let housing = housingWidth(columns: 24)
    let label = "Microsoft Visual Studio Code — flash (ab/dev)"
    XCTAssertEqual(label.count, 45)
    func source(_ label: String) -> String {
      "#[pill]N#[nopill] FEED#[align=notch]#[shrink]\(label)#[noshrink]"
        + "#[align=right]CPU 10% 12:34"
    }
    let surface = render(source(label), columns: columns, notchWidth: housing)
    XCTAssertTrue(text(surface, .notch).hasSuffix("…"))
    XCTAssertFalse(text(surface, .notch).contains(label))
    let recess = try XCTUnwrap(surface.centreNotch.path).boundingBox
    XCTAssertEqual(recess.width, housing, accuracy: 0.51)
    let centre = surface.visibleRuns.indices.filter {
      surface.visibleRuns[$0].segment.alignment == .notch
    }.map { surface.runFrames[$0] }.reduce(CGRect.null) { $0.union($1) }
    let gutter = CGFloat(NativeStatusBarSurface.centreGutterColumns) * surface.cellWidth
    XCTAssertGreaterThanOrEqual(centre.minX - recess.minX, gutter - 0.51)
    XCTAssertGreaterThanOrEqual(recess.maxX - centre.maxX, gutter - 0.51)
    XCTAssertEqual(centre.minX - recess.minX, recess.maxX - centre.maxX, accuracy: 0.51)

    redraw(surface, source("Finder"), columns: columns, notchWidth: housing)
    XCTAssertEqual(text(surface, .notch), "Finder")
    XCTAssertEqual(
      try XCTUnwrap(surface.centreNotch.path).boundingBox.width, housing, accuracy: 0.51)
  }

  /// A centred label longer than the housing ends with an ellipsis. Side
  /// segments that fit their own width are not cut to make the centre room.
  func testCentredLabelEndsWithEllipsisWithoutCuttingSideSegments() throws {
    let lane = 20
    let surface = render(
      String(repeating: "L", count: lane) + "#[align=notch]#[shrink]"
        + String(repeating: "c", count: 40) + "#[noshrink]#[align=right]"
        + String(repeating: "R", count: lane),
      columns: 120, notchWidth: housingWidth(columns: 24))
    XCTAssertEqual(text(surface, .left), String(repeating: "L", count: lane))
    XCTAssertEqual(text(surface, .right), String(repeating: "R", count: lane))
    XCTAssertTrue(text(surface, .notch).hasSuffix("…"))
    XCTAssertLessThan(text(surface, .notch).count, 40)
    try assertLanesClearTheRecess(surface)
  }

  /// A centre label that fits the housing stays whole while a side segment's
  /// last shrink span takes that segment's ellipsis.
  func testAFittingCentreStaysIntactWhileTheLaneShrinkIsCut() throws {
    let label = "Finder"
    let surface = render(
      "FEED #[shrink]" + String(repeating: "t", count: 80)
        + "#[noshrink]#[align=notch]\(label)#[align=right]CPU 10%",
      columns: 100, notchWidth: housingWidth(columns: 24))
    XCTAssertEqual(text(surface, .notch), label)
    XCTAssertTrue(text(surface, .left).hasPrefix("FEED t"))
    XCTAssertTrue(text(surface, .left).hasSuffix("…"))
    XCTAssertEqual(text(surface, .right), "CPU 10%")
    try assertLanesClearTheRecess(surface)
  }

  /// Two shrink spans in one segment: only the last one is cut. The other
  /// segment is cut to its own budget, not by whichever span is widest.
  func testOnlyTheLastShrinkInASegmentIsCut() {
    let surface = render(
      "F #[shrink]KEEP#[noshrink] #[shrink]" + String(repeating: "t", count: 80)
        + "#[noshrink] END#[align=notch]#[shrink]"
        + String(repeating: "a", count: 40)
        + "#[noshrink]#[align=right]" + String(repeating: "R", count: 12),
      columns: 140, notchWidth: housingWidth(columns: 24))
    let left = text(surface, .left)
    XCTAssertTrue(left.contains("KEEP"), left)
    XCTAssertTrue(left.hasSuffix("END") || left.contains("… END"), left)
    XCTAssertTrue(left.contains("…"), left)
    XCTAssertFalse(left.contains(String(repeating: "t", count: 80)), left)
    XCTAssertTrue(text(surface, .notch).hasSuffix("…"))
    XCTAssertEqual(text(surface, .right), String(repeating: "R", count: 12))
  }

  /// The absolute centre owns its columns plus a gutter: side lanes with
  /// nothing elastic in them lose characters rather than reaching it.
  func testSideLanesTruncateBeforeReachingTheReservedCentre() throws {
    let columns = 60
    let surface = render(
      String(repeating: "L", count: 40)
        + "#[align=notch]CENTRE"
        + "#[align=right]" + String(repeating: "R", count: 40),
      columns: columns)
    let recess = try XCTUnwrap(surface.centreNotch.path).boundingBox
    XCTAssertEqual(
      recess.width,
      CGFloat(6 + NativeStatusBarSurface.centreGutterColumns * 2) * surface.cellWidth,
      accuracy: 0.51)
    let centre = try XCTUnwrap(surface.visibleRuns.firstIndex { $0.segment.text == "CENTRE" })
    let centreFrame = surface.runFrames[centre]
    for (index, run) in surface.visibleRuns.enumerated() where index != centre {
      let text = run.segment.text
      guard let first = text.firstIndex(where: { !$0.isWhitespace }),
        let last = text.lastIndex(where: { !$0.isWhitespace })
      else { continue }
      let frame = surface.runFrames[index]
      let minX =
        frame.minX + CGFloat(text.distance(from: text.startIndex, to: first)) * surface.cellWidth
      let maxX =
        frame.minX + CGFloat(text.distance(from: text.startIndex, to: last) + 1) * surface.cellWidth
      XCTAssertTrue(
        maxX <= centreFrame.minX || minX >= centreFrame.maxX,
        "run \(text) overlaps the reserved centre")
    }
    XCTAssertTrue(surface.layout.text.contains("CENTRE"))
  }

  /// With nothing marked, the left and the centre lose their ends and the right
  /// loses its head. A centre label inside the housing is kept.
  func testUnmarkedLanesCutAtTheirOwnEdge() {
    let document = StatusFormatDocument.parse(
      "ABCDEFGHIJ#[align=notch]C#[align=right]abcdefghij")
    func fitted(columns: Int) -> (texts: [String], notch: CGRect) {
      let cell: CGFloat = 8
      let segments = StatusBarSegments.make(
        barWidth: CGFloat(columns) * cell, cellWidth: cell, edgePadding: 0, notchMargin: 0,
        notchWidth: 8 * cell, gutterColumns: 2, hasLeft: true, hasRight: true, hasNotch: true,
        centreContentColumns: 1, physicalNotch: nil, minimumLaneColumns: 6)
      let doc = NativeStatusBarSurface.fitted(document, budgets: segments.budgets(columns: columns))
      return (doc.runs.filter { !$0.isStyleBoundary }.map(\.text), segments.notch)
    }
    let wide = fitted(columns: 30)
    XCTAssertEqual(wide.notch.width, 64)
    XCTAssertEqual(
      wide.texts, ["ABCDEFGHIJ", "C", "abcdefghij"], "lanes within budget are untouched")
    let narrow = fitted(columns: 20)
    XCTAssertEqual(narrow.notch.width, 64)
    XCTAssertEqual(
      narrow.texts, ["ABCDE…", "C", "…fghij"], "the centre within the housing is kept")
  }

  /// `#[align=centre]` reserves the same housing as `#[align=notch]`.
  func testCentreReservesTheSameHousingAsTheNotch() {
    let cell: CGFloat = 8
    let barWidth = CGFloat(50) * cell + OverlayPanel.statusBarEdgePadding * 2
    let centreDoc = StatusFormatDocument.parse("LEFT#[align=centre]MID#[align=right]RIGHT")
    let notchDoc = StatusFormatDocument.parse("LEFT#[align=notch]MID#[align=right]RIGHT")
    let centreSegs = NativeStatusBarSurface.segments(
      of: centreDoc, barWidth: barWidth, cellWidth: cell, notchWidth: 185, physicalNotch: nil)
    let notchSegs = NativeStatusBarSurface.segments(
      of: notchDoc, barWidth: barWidth, cellWidth: cell, notchWidth: 185, physicalNotch: nil)
    XCTAssertEqual(centreSegs.notch, notchSegs.notch)
    XCTAssertEqual(centreSegs.notch.width, 185, accuracy: 0.001)
    let fittedCentre = NativeStatusBarSurface.fitted(
      centreDoc, budgets: centreSegs.budgets(columns: 50))
    let fittedNotch = NativeStatusBarSurface.fitted(
      notchDoc, budgets: notchSegs.budgets(columns: 50))
    XCTAssertEqual(fittedCentre.runs.map(\.text), fittedNotch.runs.map(\.text))
  }

  /// The centred label and its recess stay at the middle of the bar. A wider
  /// right lane does not move either, and the same holds for `#[align=notch]`.
  func testTheNotchStaysAtTheMiddleWhenTheSidesDiffer() throws {
    let housing: CGFloat = 185
    for alignment in ["centre", "notch"] {
      func draw(_ right: String) -> NativeStatusBarSurface {
        render(
          "LEFT#[align=\(alignment)]APP#[align=right]\(right)",
          columns: 80, notchWidth: housing)
      }
      let balanced = draw("RIGHT")
      let heavy = draw(String(repeating: "R", count: 30))
      let lane: StatusFormatAlignment = alignment == "centre" ? .centre : .notch
      var recesses: [CGRect] = []
      for surface in [balanced, heavy] {
        XCTAssertFalse(surface.centreNotch.isHidden, alignment)
        let recess = try XCTUnwrap(surface.centreNotch.path).boundingBox
        XCTAssertEqual(recess.width, housing, accuracy: 0.51, alignment)
        XCTAssertEqual(
          recess.midX, surface.backgroundLayer.frame.midX, accuracy: 0.51, alignment)
        let label = try glyphSpan(surface, alignments: [lane])
        XCTAssertEqual(label.midX, recess.midX, accuracy: 0.51, alignment)
        XCTAssertEqual(text(surface, lane), "APP", alignment)
        try assertLanesClearTheRecess(surface)
        recesses.append(recess)
      }
      XCTAssertEqual(recesses[0].midX, recesses[1].midX, accuracy: 0.51, alignment)
      XCTAssertEqual(recesses[0].width, recesses[1].width, accuracy: 0.51, alignment)
    }
  }

  /// A bar too narrow for both lanes and the centre gives the centre up rather
  /// than erasing a lane.
  func testNarrowBarDropsTheCentreReservationInsteadOfStarvingALane() {
    let document = StatusFormatDocument.parse("L#[align=notch]CENTRE#[align=right]R")
    func notchWidth(columns: Int) -> CGFloat {
      NativeStatusBarSurface.segments(
        of: document,
        barWidth: CGFloat(columns) * 8 + OverlayPanel.statusBarEdgePadding * 2,
        cellWidth: 8, notchWidth: 0, physicalNotch: nil
      ).notch.width
    }
    XCTAssertEqual(notchWidth(columns: 16), 0)
    XCTAssertGreaterThan(notchWidth(columns: 60), 0)
  }

  private var cellWidth: CGFloat {
    ("M" as NSString).size(withAttributes: [
      .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    ]).width
  }

  /// A housing that occupies exactly `columns` cells of the test font.
  private func housingWidth(columns: Int) -> CGFloat {
    (CGFloat(columns) - 0.5) * cellWidth
  }

  /// The glyph bounds of the given alignments, ignoring the blank fill.
  private func glyphSpan(
    _ surface: NativeStatusBarSurface, alignments: [StatusFormatAlignment]
  ) throws -> CGRect {
    var span = CGRect.null
    for (index, run) in surface.visibleRuns.enumerated()
    where alignments.contains(run.segment.alignment) {
      let text = run.segment.text
      guard let first = text.firstIndex(where: { !$0.isWhitespace }),
        let last = text.lastIndex(where: { !$0.isWhitespace })
      else { continue }
      let frame = surface.runFrames[index]
      let minX =
        frame.minX + CGFloat(text.distance(from: text.startIndex, to: first)) * surface.cellWidth
      let maxX =
        frame.minX + CGFloat(text.distance(from: text.startIndex, to: last) + 1) * surface.cellWidth
      span = span.union(CGRect(x: minX, y: 0, width: maxX - minX, height: 1))
    }
    return try XCTUnwrap(span.isNull ? nil : span)
  }

  /// The drawn text of one lane; the left lane includes the default one, and
  /// the blank fill (which carries the default alignment) is trimmed away.
  private func text(_ surface: NativeStatusBarSurface, _ alignment: StatusFormatAlignment)
    -> String
  {
    surface.visibleRuns.filter {
      $0.segment.alignment == alignment
        || (alignment == .left && $0.segment.alignment == .default)
    }.map(\.segment.text).joined().trimmingCharacters(in: .whitespaces)
  }

  /// Every side-lane glyph ends at least the notch margin short of the recess.
  private func assertLanesClearTheRecess(
    _ surface: NativeStatusBarSurface, file: StaticString = #filePath, line: UInt = #line
  ) throws {
    let recess = try XCTUnwrap(surface.centreNotch.path, file: file, line: line).boundingBox
    let margin = OverlayPanel.statusBarNotchMargin
    for (index, run) in surface.visibleRuns.enumerated()
    where run.segment.alignment != .notch && run.segment.alignment != .centre {
      let text = run.segment.text
      guard let first = text.firstIndex(where: { !$0.isWhitespace }),
        let last = text.lastIndex(where: { !$0.isWhitespace })
      else { continue }
      let frame = surface.runFrames[index]
      let minX =
        frame.minX + CGFloat(text.distance(from: text.startIndex, to: first)) * surface.cellWidth
      let maxX =
        frame.minX + CGFloat(text.distance(from: text.startIndex, to: last) + 1) * surface.cellWidth
      XCTAssertTrue(
        maxX <= recess.minX - margin + 0.51 || minX >= recess.maxX + margin - 0.51,
        "'\(text)' spans \(minX)..<\(maxX) and crowds the recess \(recess)", file: file, line: line)
    }
  }

  private func render(
    _ source: String, columns: Int, notch: CGRect? = nil, notchWidth: CGFloat = 0
  ) -> NativeStatusBarSurface {
    let surface = NativeStatusBarSurface()
    redraw(surface, source, columns: columns, notch: notch, notchWidth: notchWidth)
    return surface
  }

  private func redraw(
    _ surface: NativeStatusBarSurface, _ source: String, columns: Int, notch: CGRect? = nil,
    notchWidth: CGFloat = 0,
    labels: Config.Mode.Labels = .init(normal: "N", insert: "INSERT", command: "COMMAND"),
    style: OverlayModeBadgeStyle = .normal
  ) {
    let modeText: String
    switch style {
    case .normal: modeText = labels.normal
    case .insert: modeText = labels.insert
    case .command: modeText = labels.command
    case .hyper: modeText = labels.hyper
    case .hold: modeText = labels.hold
    case .visual: modeText = labels.visual
    case .layer: modeText = "LAYER"
    }
    redraw(
      surface, document: StatusFormatDocument.parse(source), columns: columns, notch: notch,
      notchWidth: notchWidth, labels: labels, style: style, modeText: modeText)
  }

  private func redraw(
    _ surface: NativeStatusBarSurface, document: StatusFormatDocument, columns: Int,
    notch: CGRect? = nil, notchWidth: CGFloat = 0,
    labels: Config.Mode.Labels = .init(normal: "N", insert: "INSERT", command: "COMMAND"),
    style: OverlayModeBadgeStyle = .normal, modeText: String
  ) {
    let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    let width =
      ("M" as NSString).size(withAttributes: [.font: font]).width * CGFloat(columns)
      + OverlayPanel.statusBarEdgePadding * 2 + 0.001
    let palette: OverlayPanel.ModeBadgePalette
    switch style {
    case .normal: palette = OverlayPanel.normalPalette
    case .insert: palette = OverlayPanel.insertPalette
    case .command: palette = OverlayPanel.commandPaletteValue
    case .hyper: palette = OverlayPanel.hyperPalette
    case .hold: palette = OverlayPanel.holdPalette
    case .visual: palette = OverlayPanel.visualPalette
    case .layer: palette = OverlayPanel.layerPalette
    }
    surface.render(
      document: document,
      barFrame: CGRect(x: 0, y: 0, width: width, height: 26),
      screenFrame: CGRect(x: 0, y: 0, width: width, height: 900),
      scale: 2, notch: notch, font: font,
      labels: labels,
      palette: palette, modeStyle: style, modeText: modeText, notchWidth: notchWidth)
  }

  /// `CTLineDraw` leaves `CGContext.textPosition` non-zero across
  /// `saveGState`/`restoreGState`, and `CTFontDrawGlyphs` adds `textPosition`
  /// to every glyph point. Runs painted after a pill or emoji `CTLineDraw` in
  /// the same canvas must still land strictly inside their own frame and on
  /// the same baseline as an isolated canvas.
  func testRunsAfterPillAndEmojiCTLineDrawStayAlignedOnTheirOwnBaseline() throws {
    let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    let scale: CGFloat = 2
    let cellWidth = StatusRunRenderer.cellWidth(for: font)
    let barHeight: CGFloat = 33
    let textHeight = font.pointSize + 4
    let textY = (barHeight - textHeight) / 2

    func renderBitmap(_ snapshot: StatusRunRenderer.PaintSnapshot) throws -> (
      width: Int, height: Int, alpha: [UInt8]
    ) {
      let width = max(1, Int(ceil(snapshot.size.width * scale)))
      let height = max(1, Int(ceil(snapshot.size.height * scale)))
      var bytes = [UInt8](repeating: 0, count: width * height * 4)
      let ctx = try XCTUnwrap(
        CGContext(
          data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      ctx.scaleBy(x: scale, y: scale)
      StatusRunRenderer.paint(snapshot, in: ctx)
      var alpha = [UInt8](repeating: 0, count: width * height)
      for i in 0..<(width * height) { alpha[i] = bytes[i * 4 + 3] }
      return (width, height, alpha)
    }

    func inkBounds(
      in bitmap: (width: Int, height: Int, alpha: [UInt8]), xRange: Range<Int>
    ) -> (minX: Int, maxX: Int, minY: Int, maxY: Int)? {
      var minX = Int.max
      var maxX = Int.min
      var minY = Int.max
      var maxY = Int.min
      let lo = max(0, xRange.lowerBound)
      let hi = min(bitmap.width, xRange.upperBound)
      for y in 0..<bitmap.height {
        for x in lo..<hi where bitmap.alpha[y * bitmap.width + x] > 32 {
          minX = min(minX, x)
          maxX = max(maxX, x)
          minY = min(minY, y)
          maxY = max(maxY, y)
        }
      }
      return minX <= maxX ? (minX, maxX, minY, maxY) : nil
    }

    let pillFrame = CGRect(x: 0, y: 0, width: 76, height: barHeight)
    let aggrFrame = CGRect(x: 100, y: 0, width: cellWidth * 4, height: barHeight)
    let pillSpec = StatusRunRenderer.PillDrawSpec(
      topCG: OverlayPanel.insertPalette.topCG,
      bottomCG: OverlayPanel.insertPalette.bottomCG,
      foregroundCG: OverlayPanel.insertPalette.foregroundCG,
      borderCG: OverlayPanel.insertPalette.borderCG,
      borderWidth: 0)
    let pillItem = StatusRunRenderer.PaintedItem(
      style: .init(.init(text: "INSERT", foreground: .defaultForeground)),
      frame: pillFrame,
      textRect: CGRect(x: 0, y: textY, width: pillFrame.width, height: textHeight),
      pill: pillSpec, paintBackground: true, paintText: true)
    let aggrItem = StatusRunRenderer.PaintedItem(
      style: .init(.init(text: "aggr", foreground: .defaultForeground)),
      frame: aggrFrame,
      textRect: CGRect(x: 0, y: textY, width: aggrFrame.width, height: textHeight),
      pill: nil, paintBackground: true, paintText: true)

    let totalSize = CGSize(width: 240, height: barHeight)
    let combined = try renderBitmap(
      .init(
        origin: .zero, size: totalSize, scale: scale, font: font, cellWidth: cellWidth,
        items: [pillItem, aggrItem]))
    let reference = try renderBitmap(
      .init(
        origin: .zero, size: totalSize, scale: scale, font: font, cellWidth: cellWidth,
        items: [aggrItem]))

    let refBounds = try XCTUnwrap(inkBounds(in: reference, xRange: 0..<reference.width))
    let afterPillBounds = try XCTUnwrap(
      inkBounds(in: combined, xRange: Int(pillFrame.maxX * scale) + 4..<combined.width))
    XCTAssertEqual(afterPillBounds.minX, refBounds.minX, accuracy: 1, "x must not drift after pill")
    XCTAssertEqual(afterPillBounds.maxX, refBounds.maxX, accuracy: 1, "x must not drift after pill")
    XCTAssertEqual(afterPillBounds.minY, refBounds.minY, accuracy: 1, "y must not drift after pill")
    XCTAssertEqual(afterPillBounds.maxY, refBounds.maxY, accuracy: 1, "y must not drift after pill")

    // Multi-scalar emoji (`CTLineDraw`) followed by ASCII (`CTFontDrawGlyphs`).
    let emojiFrame = CGRect(x: 0, y: 0, width: cellWidth * 2, height: barHeight)
    let emojiItem = StatusRunRenderer.PaintedItem(
      style: .init(.init(text: "🇺🇸", foreground: .defaultForeground)),
      frame: emojiFrame,
      textRect: CGRect(x: 0, y: textY, width: emojiFrame.width, height: textHeight),
      pill: nil, paintBackground: true, paintText: true)
    let combinedEmoji = try renderBitmap(
      .init(
        origin: .zero, size: totalSize, scale: scale, font: font, cellWidth: cellWidth,
        items: [emojiItem, aggrItem]))
    let afterEmojiBounds = try XCTUnwrap(
      inkBounds(in: combinedEmoji, xRange: Int(emojiFrame.maxX * scale) + 4..<combinedEmoji.width))
    XCTAssertEqual(
      afterEmojiBounds.minX, refBounds.minX, accuracy: 1, "x must not drift after emoji CTLineDraw")
    XCTAssertEqual(
      afterEmojiBounds.minY, refBounds.minY, accuracy: 1, "y must not drift after emoji CTLineDraw")
    XCTAssertEqual(
      afterEmojiBounds.maxY, refBounds.maxY, accuracy: 1, "y must not drift after emoji CTLineDraw")
  }
}

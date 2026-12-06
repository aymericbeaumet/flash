import CoreGraphics
import FlashCore
import FlashProviders
import XCTest

@testable import flash

final class TargetFinalizerTests: XCTestCase {
  func testExtremeFiniteGeometryCannotOverflowSpatialBuckets() {
    let outer = candidate(
      id: "outer", frame: CGRect(x: -1.1e200, y: -1.1e200, width: 2.2e200, height: 2.2e200))
    let inner = candidate(
      id: "inner", frame: CGRect(x: -1e200, y: -1e200, width: 2e200, height: 2e200))
    let visible = [CGRect(x: -10, y: -10, width: 20, height: 20)]
    XCTAssertEqual(
      TargetFinalizer.finalize([outer, inner], visibleRegions: visible).map(\.id), ["inner"])
  }

  func testVisualRowsHaveTheSameOrderForEveryInputPermutation() {
    let targets = [
      candidate(id: "a", frame: CGRect(x: 20, y: 18, width: 2, height: 2)),
      candidate(id: "b", frame: CGRect(x: 10, y: 12, width: 2, height: 2)),
      candidate(id: "c", frame: CGRect(x: 0, y: 6, width: 2, height: 2)),
    ]
    let visible = [CGRect(x: -100, y: -100, width: 300, height: 300)]
    for order in [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
      XCTAssertEqual(
        TargetFinalizer.finalize(order.map { targets[$0] }, visibleRegions: visible)
          .map(\.id), ["b", "a", "c"], "input order: \(order)")
    }
  }

  func testFiltersInvisibleTargetsBeforeLabelsAreAssigned() {
    let visible = CGRect(x: 0, y: 0, width: 200, height: 200)
    let candidates = (0..<700).map { i in
      let frame: CGRect
      if i < 10 {
        frame = CGRect(x: CGFloat(i * 12), y: 20, width: 8, height: 8)
      } else {
        frame = CGRect(x: 1000 + CGFloat(i), y: 1000, width: 8, height: 8)
      }
      return candidate(id: "t\(i)", frame: frame)
    }

    let finalized = TargetFinalizer.finalize(candidates, visibleRegions: [visible])
    XCTAssertEqual(finalized.count, 10)

    let labels = HintAssigner.generateLabels(
      count: finalized.count,
      alphabet: Array("abcdefghijklmnopqrstuvwxyz"))
    XCTAssertEqual(labels.map(\.count).max(), 1)
  }

  func testDedupKeepsBothWhenSmallerIsMuchSmallerThanLarger() {
    let visible = CGRect(x: 0, y: 0, width: 300, height: 300)
    let large = candidate(
      id: "large",
      frame: CGRect(x: 20, y: 20, width: 120, height: 120),
      priority: 20)
    let small = candidate(
      id: "small",
      frame: CGRect(x: 30, y: 30, width: 30, height: 30),
      priority: 10)

    // A small inner control nested inside a much larger clickable
    // container is a legitimate, independent hint target (think
    // `<button><div role="button">…</div></button>` or an icon button
    // inside a wide row link). Both must survive dedup.
    let finalized = TargetFinalizer.finalize([large, small], visibleRegions: [visible])
    XCTAssertEqual(Set(finalized.map(\.id)), Set(["large", "small"]))
  }

  func testDedupCollapsesNearlyIdenticalRectsKeepingSmaller() {
    let visible = CGRect(x: 0, y: 0, width: 300, height: 300)
    let outer = candidate(
      id: "outer",
      frame: CGRect(x: 20, y: 20, width: 100, height: 40),
      priority: 10)
    let inner = candidate(
      id: "inner",
      frame: CGRect(x: 22, y: 22, width: 96, height: 36),
      priority: 10)

    // Same logical control surfaced twice (Firefox's `<a><img/></a>`
    // emitting AXLink and a near-identical AXImage). The smaller —
    // more precise — frame survives.
    let finalized = TargetFinalizer.finalize([outer, inner], visibleRegions: [visible])
    XCTAssertEqual(finalized.map(\.id), ["inner"])
  }

  func testDedupTieKeepsHigherPriorityProvider() {
    let visible = CGRect(x: 0, y: 0, width: 300, height: 300)
    let low = candidate(
      id: "low",
      frame: CGRect(x: 20, y: 20, width: 40, height: 40),
      priority: 10,
      providerOrder: 1)
    let high = candidate(
      id: "high",
      frame: CGRect(x: 20, y: 20, width: 40, height: 40),
      priority: 20,
      providerOrder: 0)

    let finalized = TargetFinalizer.finalize([low, high], visibleRegions: [visible])
    XCTAssertEqual(finalized.map(\.id), ["high"])
  }

  func testDedupCollapsesSubstantiallyOverlappingShiftedTargets() {
    let visible = CGRect(x: 0, y: 0, width: 300, height: 300)
    let first = candidate(
      id: "first",
      frame: CGRect(x: 8, y: 210, width: 100, height: 22))
    let shifted = candidate(
      id: "shifted",
      frame: CGRect(x: 28, y: 206, width: 100, height: 22))

    let finalized = TargetFinalizer.finalize([first, shifted], visibleRegions: [visible])
    XCTAssertEqual(finalized.count, 1)
  }

  func testAPressableContainerNeverDisplacesTheControlItWraps() {
    let visible = [CGRect(x: 0, y: 0, width: 1000, height: 1000)]
    // A wrapper a hair smaller than its link: area order alone keeps the wrapper.
    let link = candidate(
      id: "link", frame: CGRect(x: 10, y: 10, width: 100, height: 20), role: "AXLink")
    let wrapper = candidate(
      id: "wrapper", frame: CGRect(x: 11, y: 11, width: 98, height: 18), role: "AXGroup")
    XCTAssertEqual(
      TargetFinalizer.finalize([wrapper, link], visibleRegions: visible).map(\.id), ["link"])

    // A card around a small link adds its own target: both stay.
    let card = candidate(
      id: "card", frame: CGRect(x: 0, y: 0, width: 460, height: 92), role: "AXGroup")
    XCTAssertEqual(
      Set(TargetFinalizer.finalize([card, link], visibleRegions: visible).map(\.id)),
      ["card", "link"])
  }

  func testAUIKitTextCellNeverDisplacesTheLinkInsideIt() {
    let visible = [CGRect(x: 0, y: 0, width: 1000, height: 1000)]
    // A one-line message whose whole text is a link.
    let link = candidate(
      id: "link", frame: CGRect(x: 10, y: 10, width: 200, height: 20), role: "AXLink")
    let message = candidate(
      id: "message", frame: CGRect(x: 12, y: 12, width: 196, height: 16), role: "AXStaticText")
    XCTAssertEqual(
      TargetFinalizer.finalize([message, link], visibleRegions: visible).map(\.id), ["link"])
  }

  func testATypingSurfaceBeatsTheSameSizeControlLaidOverIt() {
    let visible = [CGRect(x: 0, y: 0, width: 1000, height: 1000)]
    let frame = CGRect(x: 297, y: 202, width: 355, height: 32)
    let overlay = candidate(id: "overlay", frame: frame, role: "AXButton")
    let search = TargetCandidate(
      target: JumpTarget(
        id: "search", frame: frame, role: "AXStaticText", isTextInput: true,
        providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 1)
    XCTAssertFalse(search.target.isGenericContainer)
    XCTAssertEqual(
      TargetFinalizer.finalize([overlay, search], visibleRegions: visible).map(\.id), ["search"])
  }

  func testPressContainersAreControlSizedNotPageRegions() {
    let window = CGRect(x: 0, y: 0, width: 1000, height: 800)
    XCTAssertTrue(
      AccessibilityProvider.pressContainerFits(
        CGRect(x: 0, y: 0, width: 460, height: 92), in: window))
    XCTAssertFalse(
      AccessibilityProvider.pressContainerFits(
        CGRect(x: 0, y: 0, width: 12, height: 40), in: window))
    XCTAssertFalse(
      AccessibilityProvider.pressContainerFits(
        CGRect(x: 0, y: 0, width: 900, height: 700), in: window),
      "a page-wide wrapper with a click listener is not a target")
  }

  func testJumpTargetGeometryHelpersAndSemanticTiers() {
    let raw = CGRect(x: 10, y: 20, width: 200, height: 40)
    let vis = CGRect(x: 10, y: 20, width: 120, height: 40)
    let anchor = CGRect(x: 40, y: 40, width: 40, height: 18)
    let target = JumpTarget(
      id: "t", frame: raw, visibleFrame: vis, anchorRect: anchor, role: "AXLink",
      providerID: "test")
    XCTAssertEqual(target.frame, raw)
    XCTAssertEqual(target.effectiveVisibleFrame, vis)
    XCTAssertEqual(target.effectiveAnchorRect, anchor)
    let toggled = target.withTextInput(true)
    XCTAssertEqual(toggled.visibleFrame, vis)
    XCTAssertEqual(toggled.anchorRect, anchor)
    XCTAssertEqual(toggled.semanticTier, 0)

    XCTAssertEqual(
      JumpTarget(id: "i", frame: raw, role: "AXStaticText", isTextInput: true, providerID: "t")
        .semanticTier, 0)
    for role in ["AXLink", "AXButton", "AXSlider", "AXCheckBox", "FlashTerminalLink", nil] {
      XCTAssertEqual(
        JumpTarget(id: "c", frame: raw, role: role, providerID: "t").semanticTier, 1,
        role ?? "nil")
    }
    XCTAssertEqual(
      JumpTarget(id: "img", frame: raw, role: "AXImage", providerID: "t").semanticTier, 2)
    XCTAssertEqual(
      JumpTarget(id: "row", frame: raw, role: "AXRow", providerID: "t").semanticTier, 3)
    XCTAssertEqual(
      JumpTarget(id: "cell", frame: raw, role: "AXCell", providerID: "t").semanticTier, 3)
    for role in ["AXGroup", "AXListItem", "AXStaticText"] {
      XCTAssertEqual(
        JumpTarget(id: "g", frame: raw, role: role, providerID: "t").semanticTier, 4, role)
    }
  }

  func testClipToVisibleRegionsClipsVisibleFrameAnchorAndAllowsPartiallyOccludedLargeOrInput() {
    // Partially occluded AXTextField whose center is covered survives if >= 12x12 remains.
    let field = JumpTarget(
      id: "field", frame: CGRect(x: 0, y: 100, width: 240, height: 30), role: "AXTextField",
      isTextInput: true, providerID: "test")
    // Floating window covers x: 0..160 (covering center x=120), leaving x: 160..240 visible.
    let regions = [CGRect(x: 160, y: 0, width: 400, height: 500)]
    let clipped = TargetFinalizer.clipToVisibleRegions(field, in: regions)
    XCTAssertEqual(clipped?.frame, field.frame, "raw frame must remain untouched")
    XCTAssertEqual(clipped?.visibleFrame, CGRect(x: 160, y: 100, width: 80, height: 30))

    // Small non-input button with center occluded is dropped.
    let smallBtn = JumpTarget(
      id: "btn", frame: CGRect(x: 110, y: 100, width: 80, height: 30), role: "AXButton",
      providerID: "test")
    XCTAssertNil(TargetFinalizer.clipToVisibleRegions(smallBtn, in: regions))

    // Multiline link whose anchorRect is occluded has anchorRect cleared while keeping visibleFrame.
    let wrapped = JumpTarget(
      id: "link",
      frame: CGRect(x: 100, y: 200, width: 300, height: 40),
      anchorRect: CGRect(x: 110, y: 222, width: 40, height: 18),
      role: "AXLink",
      providerID: "test")
    // Right half is unoccluded (contains center x=250), left half covers anchorRect (x=110..150).
    let rightRegion = [CGRect(x: 200, y: 0, width: 400, height: 500)]
    let clippedWrapped = TargetFinalizer.clipToVisibleRegions(wrapped, in: rightRegion)
    XCTAssertEqual(clippedWrapped?.frame, wrapped.frame)
    XCTAssertEqual(clippedWrapped?.visibleFrame, CGRect(x: 200, y: 200, width: 200, height: 40))
    XCTAssertNil(clippedWrapped?.anchorRect, "occluded anchorRect must be cleared")

    // Window chrome button completely outside visibleRegions (8 pt past edge) is
    // rejected; post-occlusion ±28 pt expansion never punches through occluders,
    // status bar, or screen edges.
    let chromeOutside = JumpTarget(
      id: "close-outside", frame: CGRect(x: 12, y: 508, width: 14, height: 14), role: "AXButton",
      isWindowChrome: true, providerID: "test")
    XCTAssertNil(
      TargetFinalizer.clipToVisibleRegions(
        chromeOutside, in: [CGRect(x: 0, y: 0, width: 800, height: 500)]))

    // Window chrome button overlapping an unoccluded outer edge with center within
    // 4 pt is accepted, with visibleFrame strictly inside visibleRegions.
    let chromeEdge = JumpTarget(
      id: "close-edge", frame: CGRect(x: 12, y: 496, width: 14, height: 14), role: "AXButton",
      isWindowChrome: true, providerID: "test")
    let region = CGRect(x: 0, y: 0, width: 800, height: 500)
    let clippedChrome = TargetFinalizer.clipToVisibleRegions(chromeEdge, in: [region])
    XCTAssertEqual(clippedChrome?.visibleFrame, CGRect(x: 12, y: 496, width: 14, height: 4))
    XCTAssertTrue(region.contains(clippedChrome?.effectiveVisibleFrame ?? .null))
  }

  func testCoveredPartialVisibilityThresholdsForTextInputAndLargeNonInput() {
    let region = CGRect(x: 100, y: 100, width: 400, height: 400)

    // Text input covered at center survives with >= 16x14 visible fragment, drops below.
    let okInput = JumpTarget(
      id: "in-ok", frame: CGRect(x: 0, y: 200, width: 116, height: 20),
      role: "AXTextField", isTextInput: true, providerID: "test")
    let clippedInput = TargetFinalizer.clipToVisibleRegions(okInput, in: [region])
    XCTAssertEqual(clippedInput?.visibleFrame, CGRect(x: 100, y: 200, width: 16, height: 20))
    XCTAssertTrue(region.contains(clippedInput?.effectiveVisibleFrame ?? .null))

    let narrowInput = JumpTarget(
      id: "in-narrow", frame: CGRect(x: 0, y: 200, width: 115, height: 20),
      role: "AXTextField", isTextInput: true, providerID: "test")
    XCTAssertNil(TargetFinalizer.clipToVisibleRegions(narrowInput, in: [region]))

    let shortInput = JumpTarget(
      id: "in-short", frame: CGRect(x: 0, y: 100, width: 120, height: 13),
      role: "AXTextField", isTextInput: true, providerID: "test")
    XCTAssertNil(TargetFinalizer.clipToVisibleRegions(shortInput, in: [region]))

    // Covered non-input large element (width > 200 or height > 80) requires >= 20x16
    // AND >= min(frameArea * 0.15, 1200) sq pt.
    let card = JumpTarget(
      id: "card-ok", frame: CGRect(x: -100, y: 200, width: 220, height: 100),
      role: "AXButton", providerID: "test")
    // 20x100 = 2000 >= 1200 cap, survives with strictly clipped visibleFrame.
    let clippedCard = TargetFinalizer.clipToVisibleRegions(card, in: [region])
    XCTAssertEqual(clippedCard?.visibleFrame, CGRect(x: 100, y: 200, width: 20, height: 100))
    XCTAssertTrue(region.contains(clippedCard?.effectiveVisibleFrame ?? .null))

    // 19x100 fails the >= 20 width threshold even though area is 1900 >= 1200.
    let cardTooNarrow = JumpTarget(
      id: "card-narrow", frame: CGRect(x: -100, y: 200, width: 219, height: 100),
      role: "AXButton", providerID: "test")
    XCTAssertNil(TargetFinalizer.clipToVisibleRegions(cardTooNarrow, in: [region]))

    // 25x40 = 1000 sq pt on a 250x40 (10000 sq pt, 15% = 1500 capped at 1200) fails area threshold.
    let wideBanner = JumpTarget(
      id: "banner-sliver", frame: CGRect(x: -125, y: 200, width: 250, height: 40),
      role: "AXGroup", providerID: "test")
    XCTAssertNil(TargetFinalizer.clipToVisibleRegions(wideBanner, in: [region]))

    // 39x30 = 1170 sq pt on a 250x100 card falls just below the 1200 sq pt cap and drops.
    let bigCardUnderCap = JumpTarget(
      id: "big-card-under", frame: CGRect(x: -111, y: 470, width: 250, height: 100),
      role: "AXGroup", providerID: "test")
    XCTAssertNil(TargetFinalizer.clipToVisibleRegions(bigCardUnderCap, in: [region]))

    // 40x30 = 1200 sq pt on a 250x100 card meets both 20x16 and 1200 sq pt cap.
    let bigCard = JumpTarget(
      id: "big-card-ok", frame: CGRect(x: -110, y: 470, width: 250, height: 100),
      role: "AXGroup", providerID: "test")
    let clippedBigCard = TargetFinalizer.clipToVisibleRegions(bigCard, in: [region])
    XCTAssertEqual(clippedBigCard?.visibleFrame, CGRect(x: 100, y: 470, width: 40, height: 30))
  }

  func testFiveTierDedupRanksTiersBeforeAreaAndPreservesSmallClearButtonInsideSearchField() {
    let visible = [CGRect(x: 0, y: 0, width: 1000, height: 1000)]

    // Overlay AXButton (slightly smaller) cannot delete AXTextField (tier 0 beats tier 1).
    let field = TargetCandidate(
      target: JumpTarget(
        id: "field", frame: CGRect(x: 100, y: 100, width: 220, height: 32),
        role: "AXTextField", isTextInput: true, providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 0)
    let overlayButton = candidate(
      id: "overlay-btn", frame: CGRect(x: 104, y: 102, width: 200, height: 28), role: "AXButton")
    XCTAssertEqual(
      TargetFinalizer.finalize([overlayButton, field], visibleRegions: visible).map(\.id),
      ["field"])

    // Small 16x16 clear button inside 220x28 AXSearchField (sizeRatio ~0.04) survives alongside it!
    let search = TargetCandidate(
      target: JumpTarget(
        id: "search", frame: CGRect(x: 100, y: 200, width: 220, height: 28),
        role: "AXSearchField", isTextInput: true, providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 0)
    let clearBtn = candidate(
      id: "clear", frame: CGRect(x: 298, y: 206, width: 16, height: 16), role: "AXButton")
    XCTAssertEqual(
      Set(TargetFinalizer.finalize([search, clearBtn], visibleRegions: visible).map(\.id)),
      Set(["search", "clear"]))

    // Tier 1 AXLink beats slightly smaller Tier 2 AXImage and Tier 3 AXCell.
    let link = candidate(
      id: "link", frame: CGRect(x: 100, y: 300, width: 100, height: 24), role: "AXLink")
    let image = candidate(
      id: "img", frame: CGRect(x: 104, y: 302, width: 88, height: 20), role: "AXImage")
    let cell = candidate(
      id: "cell", frame: CGRect(x: 102, y: 301, width: 92, height: 22), role: "AXCell")
    XCTAssertEqual(
      TargetFinalizer.finalize([image, cell, link], visibleRegions: visible).map(\.id), ["link"])
  }

  func testDedupProtectsDistinctSemanticControlsAndCollapsesPaddedGenericWrappers() {
    let visible = [CGRect(x: 0, y: 0, width: 1000, height: 1000)]

    // Distinct URLs on overlapping links both survive.
    let linkA = TargetCandidate(
      target: JumpTarget(
        id: "a", frame: CGRect(x: 10, y: 10, width: 100, height: 20), role: "AXLink",
        url: "https://example.com/a", providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 0)
    let linkB = TargetCandidate(
      target: JumpTarget(
        id: "b", frame: CGRect(x: 20, y: 10, width: 100, height: 20), role: "AXLink",
        url: "https://example.com/b", providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 1)
    XCTAssertEqual(
      Set(TargetFinalizer.finalize([linkA, linkB], visibleRegions: visible).map(\.id)),
      Set(["a", "b"]))

    // Distinct labels with iou < 0.80 both survive; identical rects (iou = 1.0) still collapse.
    let btn1 = TargetCandidate(
      target: JumpTarget(
        id: "btn1", frame: CGRect(x: 10, y: 60, width: 100, height: 24), role: "AXButton",
        accessibilityLabel: "Save", providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 0)
    let btn2 = TargetCandidate(
      target: JumpTarget(
        id: "btn2", frame: CGRect(x: 30, y: 60, width: 100, height: 24), role: "AXButton",
        accessibilityLabel: "Cancel", providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 1)
    XCTAssertEqual(
      Set(TargetFinalizer.finalize([btn1, btn2], visibleRegions: visible).map(\.id)),
      Set(["btn1", "btn2"]))

    // Electron <select> pair: AXPopUpButton + AXMenuItem both survive.
    let popup = candidate(
      id: "popup", frame: CGRect(x: 10, y: 120, width: 120, height: 28), role: "AXPopUpButton")
    let menuItem = candidate(
      id: "item", frame: CGRect(x: 10, y: 120, width: 120, height: 28), role: "AXMenuItem")
    XCTAssertEqual(
      Set(TargetFinalizer.finalize([popup, menuItem], visibleRegions: visible).map(\.id)),
      Set(["popup", "item"]))

    // Padded generic AXGroup (+24w, +18h) collapses into inner AXLink even when sizeRatio < 0.5.
    let innerLink = TargetCandidate(
      target: JumpTarget(
        id: "inner-link", frame: CGRect(x: 200, y: 200, width: 80, height: 18), role: "AXLink",
        accessibilityLabel: "Settings", providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 0)
    let paddedGroup = TargetCandidate(
      target: JumpTarget(
        id: "padded-group", frame: CGRect(x: 188, y: 191, width: 104, height: 36), role: "AXGroup",
        providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 1)
    XCTAssertEqual(
      TargetFinalizer.finalize([paddedGroup, innerLink], visibleRegions: visible).map(\.id),
      ["inner-link"])

    // Wide nav AXListItem sharing identical label with inner AXLink collapses when height <= 2.2x.
    let sameLabelItem = TargetCandidate(
      target: JumpTarget(
        id: "nav-item", frame: CGRect(x: 180, y: 192, width: 260, height: 36), role: "AXListItem",
        accessibilityLabel: "Settings", providerID: "test"),
      priority: 10, providerOrder: 0, ordinal: 2)
    XCTAssertEqual(
      TargetFinalizer.finalize([sameLabelItem, innerLink], visibleRegions: visible).map(\.id),
      ["inner-link"])
  }

  private func candidate(
    id: String,
    frame: CGRect,
    role: String? = nil,
    priority: Int = 10,
    providerOrder: Int = 0
  ) -> TargetCandidate {
    TargetCandidate(
      target: JumpTarget(id: id, frame: frame, role: role, pid: 42, providerID: "test"),
      priority: priority,
      providerOrder: providerOrder,
      ordinal: 0)
  }
}

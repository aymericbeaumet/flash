import CoreGraphics
import FlashCore
import FlashProviders
import XCTest

@testable import flash

/// `[overlay] hint_placement`: where a chip sits relative to its target,
/// kept on the target's screen. NSScreen coordinates (y grows upwards).
final class HintPlacementTests: XCTestCase {
  private let chip = CGSize(width: 20, height: 16)
  private let screen = CGRect(x: 0, y: 0, width: 1512, height: 945)

  func testCornerIsTheLongStandingPlacement() {
    XCTAssertEqual(Config().overlay.hintPlacement, .corner)
    for target in [
      CGRect(x: 100, y: 200, width: 300, height: 40),  // wide and tall: top-left corner
      CGRect(x: 100, y: 200, width: 300, height: 18),  // short: vertically centred
      CGRect(x: 100, y: 200, width: 22, height: 18),  // small: centred
    ] {
      XCTAssertEqual(
        HintPlacement.corner.chipFrame(target: target, size: chip, screen: screen),
        OverlayPanel.chipFrame(target: target, width: chip.width, height: chip.height), "\(target)")
    }
    XCTAssertEqual(
      HintPlacement.corner.chipFrame(
        target: CGRect(x: 100, y: 200, width: 300, height: 40), size: chip, screen: screen),
      CGRect(x: 100, y: 224, width: 20, height: 16))
  }

  func testCenterSitsOnTheTargetsMiddle() {
    XCTAssertEqual(
      HintPlacement.center.chipFrame(
        target: CGRect(x: 100, y: 200, width: 300, height: 40), size: chip, screen: screen),
      CGRect(x: 240, y: 212, width: 20, height: 16))
  }

  /// Above and below align with the target's leading edge, or centre on a
  /// target barely wider than the chip.
  func testAboveAndBelowSitOutsideTheTargetsEdges() {
    let wide = CGRect(x: 100, y: 200, width: 300, height: 40)
    XCTAssertEqual(
      HintPlacement.above.chipFrame(target: wide, size: chip, screen: screen),
      CGRect(x: 100, y: 240, width: 20, height: 16))
    XCTAssertEqual(
      HintPlacement.below.chipFrame(target: wide, size: chip, screen: screen),
      CGRect(x: 100, y: 184, width: 20, height: 16))
    let narrow = CGRect(x: 100, y: 200, width: 22, height: 18)
    XCTAssertEqual(
      HintPlacement.above.chipFrame(target: narrow, size: chip, screen: screen),
      CGRect(x: 101, y: 218, width: 20, height: 16))
    XCTAssertEqual(
      HintPlacement.below.chipFrame(target: narrow, size: chip, screen: screen),
      CGRect(x: 101, y: 184, width: 20, height: 16))
  }

  /// A chip that would leave the target's screen is pushed back onto it.
  func testChipsStayOnTheTargetsScreen() {
    let topEdge = CGRect(x: 1400, y: 905, width: 112, height: 40)
    XCTAssertEqual(
      HintPlacement.above.chipFrame(target: topEdge, size: chip, screen: screen),
      CGRect(x: 1400, y: 929, width: 20, height: 16))
    let bottomEdge = CGRect(x: 0, y: 0, width: 300, height: 30)
    XCTAssertEqual(
      HintPlacement.below.chipFrame(target: bottomEdge, size: chip, screen: screen),
      CGRect(x: 0, y: 0, width: 20, height: 16))
    let tinyAtLeftEdge = CGRect(x: 0, y: 400, width: 10, height: 10)
    XCTAssertEqual(
      HintPlacement.corner.chipFrame(target: tinyAtLeftEdge, size: chip, screen: screen),
      CGRect(x: 0, y: 397, width: 20, height: 16))
    let rightEdge = CGRect(x: 1505, y: 400, width: 7, height: 10)
    XCTAssertEqual(
      HintPlacement.center.chipFrame(target: rightEdge, size: chip, screen: screen).maxX, 1512)
  }

  /// A second display, left of and below the primary.
  func testClampingUsesTheGivenScreenInGlobalCoordinates() {
    let secondary = CGRect(x: -1920, y: -300, width: 1920, height: 1080)
    let target = CGRect(x: -1920, y: 740, width: 400, height: 40)
    XCTAssertEqual(
      HintPlacement.above.chipFrame(target: target, size: chip, screen: secondary),
      CGRect(x: -1920, y: 764, width: 20, height: 16))
  }

  func testWithoutAScreenNothingIsClamped() {
    let target = CGRect(x: 1400, y: 905, width: 112, height: 40)
    XCTAssertEqual(
      HintPlacement.above.chipFrame(target: target, size: chip, screen: nil),
      CGRect(x: 1400, y: 945, width: 20, height: 16))
  }

  /// The target's screen: the one holding its centre, else the one it
  /// overlaps most.
  func testTheTargetsScreenHoldsItsCentre() {
    let primary = CGRect(x: 0, y: 0, width: 1512, height: 945)
    let external = CGRect(x: 1512, y: 0, width: 2560, height: 1440)
    let screens = [primary, external]
    XCTAssertEqual(
      HintPlacement.screen(for: CGRect(x: 1450, y: 100, width: 200, height: 40), among: screens),
      external)
    XCTAssertEqual(
      HintPlacement.screen(for: CGRect(x: 1400, y: 100, width: 60, height: 40), among: screens),
      primary)
    XCTAssertEqual(
      HintPlacement.screen(for: CGRect(x: 1490, y: 940, width: 40, height: 20), among: screens),
      external, "centre off every screen: the largest overlap wins")
    XCTAssertNil(
      HintPlacement.screen(for: CGRect(x: 9000, y: 9000, width: 5, height: 5), among: screens))
  }

  func testConfigParsesValidatesAndResolves() throws {
    let config = ConfigLoader.parse("[overlay]\nhint_placement = \"below\"")
    XCTAssertEqual(config.diagnostics, [])
    XCTAssertEqual(config.overlay.hintPlacement, .below)
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(config.resolvedConfigJSON.utf8)) as? [String: Any])
    XCTAssertEqual((json["overlay"] as? [String: Any])?["hint_placement"] as? String, "below")
    for invalid in ["\"top\"", "\"Center\"", "\"\"", "1", "true"] {
      let rejected = ConfigLoader.parse("[overlay]\nhint_placement = \(invalid)")
      XCTAssertEqual(rejected.diagnostics.count, 1, invalid)
      XCTAssertTrue(rejected.diagnostics[0].message.contains("overlay.hint_placement"), invalid)
      XCTAssertEqual(rejected.overlay.hintPlacement, .corner, invalid)
    }
  }

  func testRoleAwarePrimarySlotUsesEffectiveAnchorRect() {
    // Small icon/checkbox straddles leading-top corner so the glyph stays visible.
    let checkbox = JumpTarget(
      id: "cb", frame: CGRect(x: 100, y: 200, width: 16, height: 16), role: "AXCheckBox",
      providerID: "accessibility")
    XCTAssertEqual(
      HintBadgeLayout.primaryFrame(for: checkbox, size: chip, placement: .corner),
      CGRect(x: 100 - 9, y: 216 - 10, width: 20, height: 16))

    // Text input straddles top-left border clear of caret/placeholder.
    let field = JumpTarget(
      id: "input", frame: CGRect(x: 100, y: 200, width: 220, height: 28), role: "AXTextField",
      isTextInput: true, providerID: "accessibility")
    XCTAssertEqual(
      HintBadgeLayout.primaryFrame(for: field, size: chip, placement: .corner),
      CGRect(x: 100, y: 228 - 16 * 0.45, width: 20, height: 16))

    // Single-line link centers vertically with slight leading tuck.
    let link = JumpTarget(
      id: "link", frame: CGRect(x: 100, y: 200, width: 100, height: 20), role: "AXLink",
      providerID: "accessibility")
    XCTAssertEqual(
      HintBadgeLayout.primaryFrame(for: link, size: chip, placement: .corner),
      CGRect(x: 97, y: 202, width: 20, height: 16))

    // Tall target anchors top-left inside.
    let card = JumpTarget(
      id: "card", frame: CGRect(x: 100, y: 200, width: 200, height: 60), role: "AXButton",
      providerID: "accessibility")
    XCTAssertEqual(
      HintBadgeLayout.primaryFrame(for: card, size: chip, placement: .corner),
      CGRect(x: 100, y: 244, width: 20, height: 16))

    // Wrapped link with anchorRect anchors to anchorRect rather than union frame.
    let wrapped = JumpTarget(
      id: "wrapped",
      frame: CGRect(x: 100, y: 200, width: 300, height: 40),
      anchorRect: CGRect(x: 260, y: 222, width: 40, height: 18),
      role: "AXLink",
      providerID: "accessibility")
    XCTAssertEqual(
      HintBadgeLayout.primaryFrame(for: wrapped, size: chip, placement: .corner),
      CGRect(x: 257, y: 223, width: 20, height: 16))
  }

  func testTerminalAndTextGridTargetsCenterVerticallyOnTheirRow() {
    let rowChip = CGSize(width: 22, height: 19)

    // Single-cell terminal link (8x16 pt in Alacritty): flush left, dead-center on the row.
    let terminalLink = JumpTarget(
      id: "tmux-1-l0", frame: CGRect(x: 120, y: 400, width: 8, height: 16),
      role: JumpTarget.terminalLinkRole, providerID: "plugin:tmux")
    let linkFrame = HintBadgeLayout.primaryFrame(
      for: terminalLink, size: rowChip, placement: .corner)
    XCTAssertEqual(linkFrame.minX, 120, accuracy: 0.01)
    XCTAssertEqual(linkFrame.midY, terminalLink.frame.midY, accuracy: 0.01)

    // AX-extracted terminal link (`providerID: "accessibility"`): also dead-center on its row.
    let axTerminalLink = JumpTarget(
      id: "ax-1-l0", frame: CGRect(x: 120, y: 400, width: 80, height: 16),
      role: JumpTarget.terminalLinkRole, providerID: "accessibility")
    let axLinkFrame = HintBadgeLayout.primaryFrame(
      for: axTerminalLink, size: rowChip, placement: .corner)
    XCTAssertEqual(axLinkFrame.minX, 120, accuracy: 0.01)
    XCTAssertEqual(axLinkFrame.midY, axTerminalLink.frame.midY, accuracy: 0.01)

    // 3-cell tmux pane anchor (24x16 pt): centered both horizontally and vertically on the row.
    let tmuxPane = JumpTarget(
      id: "tmux-1-p0", frame: CGRect(x: 400, y: 500, width: 24, height: 16),
      role: "tmux-pane", isTextInput: true, providerID: "plugin:tmux")
    let paneFrame = HintBadgeLayout.primaryFrame(
      for: tmuxPane, size: rowChip, placement: .corner)
    XCTAssertEqual(paneFrame.midX, tmuxPane.frame.midX, accuracy: 0.01)
    XCTAssertEqual(paneFrame.midY, tmuxPane.frame.midY, accuracy: 0.01)

    // Both short and wide tmux status-bar tabs align on the exact same vertical baseline.
    let shortTab = JumpTarget(
      id: "tmux-1-w0", frame: CGRect(x: 16, y: 1062, width: 24, height: 16),
      role: "tmux-window", isTextInput: false, providerID: "plugin:tmux")
    let wideTab = JumpTarget(
      id: "tmux-1-w1", frame: CGRect(x: 64, y: 1062, width: 80, height: 16),
      role: "tmux-window", isTextInput: false, providerID: "plugin:tmux")
    let shortTabFrame = HintBadgeLayout.primaryFrame(
      for: shortTab, size: rowChip, placement: .corner)
    let wideTabFrame = HintBadgeLayout.primaryFrame(
      for: wideTab, size: rowChip, placement: .corner)
    XCTAssertEqual(shortTabFrame.midY, shortTab.frame.midY, accuracy: 0.01)
    XCTAssertEqual(wideTabFrame.midY, wideTab.frame.midY, accuracy: 0.01)
    XCTAssertEqual(shortTabFrame.minX, shortTab.frame.minX, accuracy: 0.01)
    XCTAssertEqual(wideTabFrame.minX, wideTab.frame.minX, accuracy: 0.01)

    // Single-char (`bigram`) and word-start (`words`) `s` targets in a terminal.
    let charTarget = JumpTarget(
      id: "bigram-grid-1-0", frame: CGRect(x: 80, y: 300, width: 8, height: 16),
      role: "AXTextArea", isTextInput: true, providerID: "bigram")
    let wordTarget = JumpTarget(
      id: "word-grid-1-0", frame: CGRect(x: 80, y: 300, width: 64, height: 16),
      role: "AXTextArea", isTextInput: true, providerID: BigramTextCollector.wordProviderID)
    let charFrame = HintBadgeLayout.primaryFrame(
      for: charTarget, size: rowChip, placement: .corner)
    let wordFrame = HintBadgeLayout.primaryFrame(
      for: wordTarget, size: rowChip, placement: .corner)
    XCTAssertEqual(charFrame.midY, charTarget.frame.midY, accuracy: 0.01)
    XCTAssertEqual(wordFrame.midY, wordTarget.frame.midY, accuracy: 0.01)
    XCTAssertEqual(charFrame.minX, charTarget.frame.minX, accuracy: 0.01)
    XCTAssertEqual(wordFrame.minX, wordTarget.frame.minX, accuracy: 0.01)
  }

  func testBadgeLayoutRespectsStatusBarSafeBoundsAndClampsStatusBarChips() throws {
    let bounds = HintBadgeLayout.ScreenBounds(frame: screen, topInset: 32)
    XCTAssertEqual(bounds.safeFrame, CGRect(x: 0, y: 0, width: 1512, height: 913))

    let nearTopRegular = AssignedHint(
      target: JumpTarget(
        id: "top", frame: CGRect(x: 200, y: 895, width: 100, height: 24), role: "AXButton",
        providerID: "accessibility"),
      label: "a")
    let statusRightEdge = AssignedHint(
      target: JumpTarget(
        id: "sb", frame: CGRect(x: 1502, y: 920, width: 16, height: 20), role: "AXButton",
        providerID: AppDelegate.statusBarProviderID),
      label: "b")

    let frames = HintBadgeLayout.layout(
      hints: [nearTopRegular, statusRightEdge],
      placement: .above,
      screens: [bounds]
    ) { _ in chip }

    let regularFrame = try XCTUnwrap(frames[0])
    let statusFrame = try XCTUnwrap(frames[1])
    XCTAssertLessThanOrEqual(
      regularFrame.maxY, bounds.safeFrame.maxY, "regular chip must stay below status bar")
    XCTAssertLessThanOrEqual(
      statusFrame.maxX, screen.maxX, "status-bar chip must clamp onto display")
    XCTAssertGreaterThan(
      statusFrame.minY, bounds.safeFrame.maxY, "status-bar chip stays inside the status bar")
  }

  func testBadgeLayoutDropsOffScreenAndStatusBarCoveredTargetsInsteadOfClamping() {
    let bounds = HintBadgeLayout.ScreenBounds(frame: screen, topInset: 32)
    let offscreenRegular = AssignedHint(
      target: JumpTarget(
        id: "off", frame: CGRect(x: -500, y: 400, width: 100, height: 24), role: "AXButton",
        providerID: "accessibility"),
      label: "a")
    let behindStatusBarRegular = AssignedHint(
      target: JumpTarget(
        id: "under-bar", frame: CGRect(x: 300, y: 920, width: 100, height: 20), role: "AXButton",
        providerID: "accessibility"),
      label: "s")
    let onScreenMenuItem = AssignedHint(
      target: JumpTarget(
        id: "menu", frame: CGRect(x: 40, y: 920, width: 60, height: 22), role: "AXMenuBarItem",
        providerID: AppDelegate.menuBarProviderID),
      label: "d")
    let offScreenStatusBar = AssignedHint(
      target: JumpTarget(
        id: "sb-off", frame: CGRect(x: 2000, y: 920, width: 40, height: 20), role: "AXLink",
        providerID: AppDelegate.statusBarProviderID),
      label: "f")

    let frames = HintBadgeLayout.layout(
      hints: [offscreenRegular, behindStatusBarRegular, onScreenMenuItem, offScreenStatusBar],
      placement: .corner,
      screens: [bounds]
    ) { _ in chip }

    XCTAssertNil(frames[0], "off-screen target must be dropped rather than clamped onto edge")
    XCTAssertNil(frames[1], "regular target completely inside status-bar inset must be dropped")
    XCTAssertNotNil(frames[2], "menu-bar target inside screen.frame must still place")
    XCTAssertNil(frames[3], "off-screen status-bar target must be dropped")
  }

  func testBadgeLayoutAvoidsCollisionsWithClearanceAndHonorsPriorityWhileKeepingOrder() throws {
    let bounds = HintBadgeLayout.ScreenBounds(frame: screen, topInset: 0)
    // Five tightly packed buttons at the same spot; index 2 is urgent.
    let hints: [AssignedHint] = [
      AssignedHint(
        target: JumpTarget(
          id: "n0", frame: CGRect(x: 400, y: 400, width: 120, height: 24), role: "AXButton",
          providerID: "accessibility"),
        label: "a"),
      AssignedHint(
        target: JumpTarget(
          id: "n1", frame: CGRect(x: 400, y: 400, width: 120, height: 24), role: "AXButton",
          providerID: "accessibility"),
        label: "s"),
      AssignedHint(
        target: JumpTarget(
          id: "urgent", frame: CGRect(x: 400, y: 400, width: 120, height: 24), role: "AXTab",
          priority: .urgent, providerID: "accessibility"),
        label: "d"),
      AssignedHint(
        target: JumpTarget(
          id: "small", frame: CGRect(x: 400, y: 400, width: 20, height: 20), role: "AXButton",
          providerID: "accessibility"),
        label: "f"),
      AssignedHint(
        target: JumpTarget(
          id: "n2", frame: CGRect(x: 400, y: 400, width: 120, height: 24), role: "AXButton",
          providerID: "accessibility"),
        label: "g"),
    ]

    let rawFrames = HintBadgeLayout.layout(hints: hints, placement: .corner, screens: [bounds]) {
      _ in
      chip
    }
    let frames = try rawFrames.map { try XCTUnwrap($0) }
    XCTAssertEqual(frames.count, hints.count)
    // Urgent target claims its exact primary slot.
    XCTAssertEqual(
      frames[2], HintBadgeLayout.primaryFrame(for: hints[2].target, size: chip, placement: .corner))
    // Every pair has at least 1 pt clearance (no overlap).
    for i in 0..<frames.count {
      for j in (i + 1)..<frames.count {
        let a = frames[i]
        let b = frames[j]
        let overlapsWithGap =
          a.minX < b.maxX + 0.99 && a.maxX + 0.99 > b.minX
          && a.minY < b.maxY + 0.99 && a.maxY + 0.99 > b.minY
        XCTAssertFalse(
          overlapsWithGap, "chips \(i) (\(a)) and \(j) (\(b)) violated 1pt clearance")
      }
    }
  }

  func testBadgeLayoutPerformanceGuardFor500DenseOverlappingHints() {
    let bounds = HintBadgeLayout.ScreenBounds(frame: screen, topInset: 32)
    var hints: [AssignedHint] = []
    hints.reserveCapacity(500)
    // 25x20 dense grid of tightly spaced overlapping targets (16x14 stride vs 20x16 chips).
    for row in 0..<20 {
      for col in 0..<25 {
        let idx = row * 25 + col
        let rect = CGRect(
          x: 100 + CGFloat(col) * 16,
          y: 100 + CGFloat(row) * 14,
          width: 48,
          height: 20)
        hints.append(
          AssignedHint(
            target: JumpTarget(
              id: "t\(idx)", frame: rect, role: "AXButton", providerID: "accessibility"),
            label: "aa"))
      }
    }

    // Warm up once, then measure median of 5 runs.
    _ = HintBadgeLayout.layout(hints: hints, placement: .corner, screens: [bounds]) { _ in chip }
    var elapsedMs: [Double] = []
    for _ in 0..<5 {
      let start = DispatchTime.now().uptimeNanoseconds
      let frames = HintBadgeLayout.layout(hints: hints, placement: .corner, screens: [bounds]) {
        _ in chip
      }
      let end = DispatchTime.now().uptimeNanoseconds
      XCTAssertEqual(frames.count, 500)
      elapsedMs.append(Double(end - start) / 1_000_000.0)
    }
    elapsedMs.sort()
    let medianMs = elapsedMs[elapsedMs.count / 2]
    XCTAssertLessThan(
      medianMs, 5.0, "500 dense overlapping hints took \(medianMs) ms (budget < 5 ms)")
  }
}

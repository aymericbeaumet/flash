import CoreGraphics
import FlashCore
import XCTest

@testable import flash

/// `mouse target --scope=system` combines the Dock, menu bar titles/status
/// items, and Notification Center banners into one system surface while
/// preserving every occlusion filter.
final class SystemSurfaceHintsTests: XCTestCase {
  private typealias Node = NotificationCenterSurface.Node<String>

  private func node(
    _ id: String, _ role: String, frame: CGRect? = CGRect(x: 0, y: 0, width: 40, height: 20),
    hidden: Bool = false, pressable: Bool = false, _ children: [Node] = []
  ) -> Node {
    Node(
      element: id, role: role, frame: frame, hidden: hidden, pressable: pressable,
      children: children)
  }

  func testNotificationTargetsAreBannersAndTheirControlsInTreeOrder() {
    let banner = CGRect(x: 1500, y: 900, width: 350, height: 70)
    let stack = CGRect(x: 1500, y: 780, width: 350, height: 90)
    let windows = [
      node(
        "window", "AXWindow", frame: CGRect(x: 1480, y: 700, width: 400, height: 300),
        [
          node(
            "chrome", "AXGroup",
            [
              node(
                "scroll", "AXScrollArea", frame: CGRect(x: 1480, y: 700, width: 400, height: 300),
                [
                  node(
                    "banner", "AXGroup", frame: banner, pressable: true,
                    [
                      node("title", "AXStaticText"),
                      node(
                        "close", "AXButton", frame: CGRect(x: 1492, y: 958, width: 18, height: 18)),
                      node(
                        "options", "AXMenuButton",
                        frame: CGRect(x: 1800, y: 930, width: 40, height: 20)),
                      // The same banner again as an inner pressable wrapper.
                      node("banner-body", "AXGroup", frame: banner, pressable: true),
                    ]),
                  node(
                    "stack", "AXGroup", frame: stack, pressable: true,
                    [
                      node(
                        "stacked", "AXGroup", frame: stack.insetBy(dx: 0, dy: 10), pressable: true)
                    ]),
                  node("inert", "AXGroup", frame: CGRect(x: 1500, y: 700, width: 350, height: 60)),
                  node(
                    "hidden", "AXGroup", hidden: true, pressable: true,
                    [node("hidden-button", "AXButton")]),
                  node("frameless", "AXButton", frame: nil),
                ])
            ])
        ])
    ]
    XCTAssertEqual(
      NotificationCenterSurface.pressableElements(in: windows),
      ["banner", "close", "options", "stack", "stacked"])
  }

  func testNoNotificationWindowMeansNoTargets() {
    XCTAssertEqual(NotificationCenterSurface.pressableElements(in: [Node]()), [])
    XCTAssertEqual(
      NotificationCenterSurface.pressableElements(in: [
        node("window", "AXWindow", [node("text", "AXStaticText")])
      ]), [])
  }

  /// Every regular hint (including menu titles, status items, notifications
  /// and Mission Control targets) commits at the centre of its rendered hint
  /// chip, clamped inside `target.effectiveAnchorRect`.
  func testSystemSurfaceHintsCommitAtTheirHintChipCentre() {
    let frame = CGRect(x: 1500, y: 900, width: 350, height: 70)
    let expectedChip = HintBadgeLayout.primaryFrame(
      for: JumpTarget(id: "sample", frame: frame, providerID: "accessibility"),
      size: CGSize(
        width: OverlayPanel.chipWidth(forLabelLength: 1, fontSize: 12),
        height: OverlayPanel.chipHeight(forFontSize: 12)),
      placement: .corner)
    let expectedCenter = CGPoint(x: expectedChip.midX, y: expectedChip.midY)
    for provider in [
      AppDelegate.menuBarProviderID, AppDelegate.notificationsProviderID,
      MissionControlSurface.providerID,
    ] {
      let hint = AssignedHint(
        target: JumpTarget(id: provider, frame: frame, providerID: provider), label: "a")
      XCTAssertEqual(
        AppDelegate.hintCommitPoint(for: hint, fontSize: 12),
        expectedCenter, provider)
    }
    let button = AssignedHint(
      target: JumpTarget(id: "ax", frame: frame, role: "AXButton", providerID: "accessibility"),
      label: "a")
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: button, fontSize: 12),
      expectedCenter)
    XCTAssertNotEqual(
      AppDelegate.hintCommitPoint(for: button, fontSize: 12),
      CGPoint(x: frame.midX, y: frame.midY),
      "wide corner-placed hint must aim at the hint chip centre, not the element centre")
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: button, fontSize: 12, placement: .center),
      CGPoint(x: frame.midX, y: frame.midY),
      "centered placement keeps chip centre equal to element centre")
  }

  func testHintCommitPointTracksRenderedChipCentreAndClampsInsideAnchorRect() {
    // Wide button with an explicit rendered (e.g. collision-nudged) chip frame inside the target.
    let button = AssignedHint(
      target: JumpTarget(
        id: "btn", frame: CGRect(x: 100, y: 200, width: 300, height: 40),
        role: "AXButton", providerID: "accessibility"),
      label: "ab")
    let nudgedInside = CGRect(x: 140, y: 222, width: 22, height: 16)
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: button, fontSize: 12, chipFrame: nudgedInside),
      CGPoint(x: 151, y: 230))

    // Chip nudged completely outside a small target clamps to the nearest interior edge.
    let small = AssignedHint(
      target: JumpTarget(
        id: "small", frame: CGRect(x: 100, y: 200, width: 24, height: 24),
        role: "AXButton", providerID: "accessibility"),
      label: "a")
    let nudgedOutside = CGRect(x: 160, y: 204, width: 16, height: 16)
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: small, fontSize: 12, chipFrame: nudgedOutside),
      CGPoint(x: 122, y: 212))

    // `.above` and `.below` hover outside the target: preserve chip midX, clamp Y inside rect.
    let abovePoint = AppDelegate.hintCommitPoint(for: button, fontSize: 12, placement: .above)
    let chipW = OverlayPanel.chipWidth(forLabelLength: 2, fontSize: 12)
    XCTAssertEqual(abovePoint, CGPoint(x: 100 + chipW / 2, y: 238))
    let belowPoint = AppDelegate.hintCommitPoint(for: button, fontSize: 12, placement: .below)
    XCTAssertEqual(belowPoint, CGPoint(x: 100 + chipW / 2, y: 202))

    // TextField corner chip straddles the top edge: X hits chip midX, Y clamps just inside top.
    let search = AssignedHint(
      target: JumpTarget(
        id: "search", frame: CGRect(x: 100, y: 200, width: 220, height: 28),
        role: "AXSearchField", isTextInput: true, providerID: "accessibility"),
      label: "a")
    let searchChipW = OverlayPanel.chipWidth(forLabelLength: 1, fontSize: 12)
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: search, fontSize: 12),
      CGPoint(x: 100 + searchChipW / 2, y: 226))

    // Wide single-line AXLink clicks dead-centre on its leading corner chip.
    let wideLink = AssignedHint(
      target: JumpTarget(
        id: "wlink", frame: CGRect(x: 100, y: 200, width: 300, height: 22),
        role: "AXLink", providerID: "accessibility"),
      label: "a")
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: wideLink, fontSize: 12),
      CGPoint(x: 97 + searchChipW / 2, y: 211))

    // Explicit anchorRect (wrapped multiline link) places and clamps the chip against anchorRect.
    let wrapped = AssignedHint(
      target: JumpTarget(
        id: "wrapped",
        frame: CGRect(x: 100, y: 200, width: 300, height: 42),
        anchorRect: CGRect(x: 260, y: 224, width: 40, height: 18),
        role: "AXLink", providerID: "accessibility"),
      label: "a")
    let wrappedChip = HintBadgeLayout.primaryFrame(
      for: wrapped.target,
      size: CGSize(width: searchChipW, height: OverlayPanel.chipHeight(forFontSize: 12)),
      placement: .corner)
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: wrapped, fontSize: 12),
      CGPoint(x: wrappedChip.midX, y: wrappedChip.midY))

    // Clipped visibleFrame keeps the chip and click point inside the unoccluded portion.
    let clippedButton = AssignedHint(
      target: JumpTarget(
        id: "clipped",
        frame: CGRect(x: 0, y: 100, width: 200, height: 40),
        visibleFrame: CGRect(x: 140, y: 100, width: 60, height: 40),
        role: "AXButton", providerID: "accessibility"),
      label: "a")
    let clippedChip = HintBadgeLayout.primaryFrame(
      for: clippedButton.target,
      size: CGSize(width: searchChipW, height: OverlayPanel.chipHeight(forFontSize: 12)),
      placement: .corner)
    XCTAssertEqual(
      AppDelegate.hintCommitPoint(for: clippedButton, fontSize: 12),
      CGPoint(x: clippedChip.midX, y: clippedChip.midY))
    XCTAssertTrue(
      clippedButton.target.effectiveVisibleFrame.contains(
        AppDelegate.hintCommitPoint(for: clippedButton, fontSize: 12)))

    // Status-bar hint with an explicit chip frame aims at the chip centre clamped inside the span.
    let barSpan = CGRect(x: 500, y: 970, width: 120, height: 24)
    let barChip = CGRect(x: 502, y: 974, width: 18, height: 16)
    XCTAssertEqual(
      AppDelegate.statusBarHintPoint(barSpan, bigram: false, chipFrame: barChip),
      CGPoint(x: 511, y: 982))
  }

  func testScreenScopeSurfacesRetargetPreservesVisibleFrameAndAnchorRect() {
    let vis = CGRect(x: 20, y: 20, width: 80, height: 20)
    let anchor = CGRect(x: 25, y: 22, width: 40, height: 16)
    let original = JumpTarget(
      id: "link-1", frame: CGRect(x: 0, y: 0, width: 200, height: 40),
      visibleFrame: vis, anchorRect: anchor, role: "AXLink", pid: 42,
      isTextInput: false, isWindowChrome: false, priority: .important, providerID: "accessibility")
    let surface = ScreenScopeSurfaces.Surface(
      entryIndex: 0, pid: 42, frame: CGRect(x: 0, y: 0, width: 300, height: 200),
      kind: .pictureInPicture)
    let retargeted = ScreenScopeSurfaces.retarget(
      original, surface: surface, ordinal: 0, keepsPID: true)
    XCTAssertEqual(retargeted.visibleFrame, vis)
    XCTAssertEqual(retargeted.anchorRect, anchor)
    XCTAssertEqual(retargeted.frame, original.frame)
  }

  /// Both kinds of menu-bar target open a menu that owns the keyboard.
  func testMenuBarTargetsSuspendForTheMenuTheyOpen() {
    let frame = CGRect(x: 10, y: 1050, width: 40, height: 30)
    XCTAssertTrue(
      AppDelegate.hintOpensMenuBarMenu(
        JumpTarget(
          id: "title", frame: frame, role: "AXMenuBarItem",
          providerID: AppDelegate.menuBarProviderID)))
    XCTAssertTrue(
      AppDelegate.hintOpensMenuBarMenu(
        JumpTarget(
          id: "item", frame: frame, role: AppDelegate.statusItemHintRole,
          providerID: AppDelegate.menuBarProviderID)))
    XCTAssertFalse(
      AppDelegate.hintOpensMenuBarMenu(
        JumpTarget(
          id: "button", frame: frame, role: "AXButton",
          providerID: AppDelegate.notificationsProviderID)))
  }

  func testStatusItemsComeFromMenuBarLayerGeometryOnly() {
    let windows: [WindowSnapshot.StatusItemWindow] = [
      window(pid: 7, number: 11, layer: 25, x: 1700, width: 30),
      window(pid: 7, number: 12, layer: 0, x: 100, width: 300),
      window(pid: 99, number: 13, layer: 25, x: 1650, width: 30),
      window(pid: 8, number: 14, layer: 25, x: 1600, width: 500),
    ]
    let targets = AppDelegate.statusItemTargets(windows, ownPID: 99, screenH: 1080)
    XCTAssertEqual(targets.map(\.id), ["status_item_7_11"])
    XCTAssertEqual(targets.first?.providerID, AppDelegate.menuBarProviderID)
    XCTAssertEqual(targets.first?.role, AppDelegate.statusItemHintRole)
    XCTAssertEqual(targets.first?.frame, CGRect(x: 1700, y: 1056, width: 30, height: 24))
  }

  func testNotificationScrollAreaClipsScrolledOffBannersAndFilterRespectsOcclusion() {
    let visibleBanner = CGRect(x: 1500, y: 800, width: 350, height: 70)
    let scrolledAbove = CGRect(x: 1500, y: 1050, width: 350, height: 70)
    let scrolledBelow = CGRect(x: 1500, y: 500, width: 350, height: 70)
    let windows = [
      node(
        "window", "AXWindow", frame: CGRect(x: 1480, y: 700, width: 400, height: 300),
        [
          node(
            "scroll", "AXScrollArea", frame: CGRect(x: 1480, y: 700, width: 400, height: 280),
            [
              node("visible-banner", "AXGroup", frame: visibleBanner, pressable: true),
              node(
                "above-banner", "AXGroup", frame: scrolledAbove, pressable: true,
                [
                  node(
                    "above-btn", "AXButton", frame: CGRect(x: 1510, y: 1060, width: 24, height: 24))
                ]),
              node("below-banner", "AXGroup", frame: scrolledBelow, pressable: true),
            ])
        ])
    ]
    XCTAssertEqual(
      NotificationCenterSurface.pressableElements(in: windows),
      ["visible-banner"])

    // Notification occlusion filter drops banners covered by a higher-z window or off-display.
    let display = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let higherCover = WindowSnapshot.Entry(
      pid: 77, layer: 25, nsBounds: CGRect(x: 1480, y: 850, width: 400, height: 200))
    let ncWindow = WindowSnapshot.Entry(
      pid: 55, layer: 21, nsBounds: CGRect(x: 1480, y: 700, width: 400, height: 300))
    let coveredTarget = JumpTarget(
      id: "covered", frame: CGRect(x: 1500, y: 900, width: 300, height: 60),
      role: "AXGroup", providerID: AppDelegate.notificationsProviderID)
    let clearTarget = JumpTarget(
      id: "clear", frame: CGRect(x: 1500, y: 740, width: 300, height: 60),
      role: "AXGroup", providerID: AppDelegate.notificationsProviderID)
    let filtered = AppDelegate.filterNotificationTargets(
      [coveredTarget, clearTarget],
      notificationPID: 55,
      entries: [higherCover, ncWindow],
      displayFrames: [display],
      ownPID: 99)
    XCTAssertEqual(filtered.map(\.id), ["clear"])
  }

  func testDockFilterDropsOffDisplayAndHigherZOccludedIcons() {
    let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
    let higherOverlay = WindowSnapshot.Entry(
      pid: 77, layer: dockLayer + 4, nsBounds: CGRect(x: 600, y: 0, width: 200, height: 120))
    let dockWindow = WindowSnapshot.Entry(
      pid: 33, layer: dockLayer, nsBounds: CGRect(x: 0, y: 0, width: 1440, height: 70))
    // Layer-0 normal app window behind Dock does NOT occlude Dock icons.
    let appBehind = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: display)

    let visibleIcon = JumpTarget(
      id: "finder", frame: CGRect(x: 400, y: 8, width: 56, height: 56), role: "AXDockItem",
      providerID: AppDelegate.dockProviderID)
    let coveredIcon = JumpTarget(
      id: "covered", frame: CGRect(x: 650, y: 8, width: 56, height: 56), role: "AXDockItem",
      providerID: AppDelegate.dockProviderID)
    let autoHiddenOffscreenIcon = JumpTarget(
      id: "hidden", frame: CGRect(x: 400, y: -64, width: 56, height: 56), role: "AXDockItem",
      providerID: AppDelegate.dockProviderID)

    let filtered = AppDelegate.filterDockTargets(
      [visibleIcon, coveredIcon, autoHiddenOffscreenIcon],
      dockPID: 33,
      entries: [higherOverlay, dockWindow, appBehind],
      displayFrames: [display],
      ownPID: 99)
    XCTAssertEqual(filtered.map(\.id), ["finder"])
  }

  func testMenuTitlesAndStatusItemsDropNotchElevatedBarAndTransparentItems() {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let notch = CGRect(x: 660, y: 945, width: 192, height: 37)
    let barBand = CGRect(x: 0, y: 945, width: 1512, height: 37)

    // Status items: transparent (alpha <= 0.05) and notch-hidden items are dropped.
    let windows: [WindowSnapshot.StatusItemWindow] = [
      window(pid: 7, number: 1, layer: 25, x: 1300, width: 30, alpha: 1.0),
      window(pid: 7, number: 2, layer: 25, x: 700, width: 30, alpha: 1.0),  // under notch
      window(pid: 7, number: 3, layer: 25, x: 1350, width: 30, alpha: 0.02),  // transparent
      window(pid: 7, number: 4, layer: 25, x: 1800, width: 30, alpha: 1.0),  // off-display
    ]
    let visibleWhenYielded = AppDelegate.statusItemTargets(
      windows, ownPID: 99, screenH: 982,
      screens: [(frame: screen, notch: notch)],
      elevatedStatusBarBands: [])
    XCTAssertEqual(visibleWhenYielded.map(\.id), ["status_item_7_1"])

    // When Flash's elevated status bar covers the menu bar band, status items drop.
    let hiddenUnderElevatedBar = AppDelegate.statusItemTargets(
      windows, ownPID: 99, screenH: 982,
      screens: [(frame: screen, notch: notch)],
      elevatedStatusBarBands: [barBand])
    XCTAssertTrue(hiddenUnderElevatedBar.isEmpty)

    // Menu titles under the notch or covered by Flash's elevated status bar drop.
    let fileMenu = JumpTarget(
      id: "file", frame: CGRect(x: 80, y: 952, width: 44, height: 24), role: "AXMenuBarItem",
      providerID: AppDelegate.menuBarProviderID)
    let underNotchMenu = JumpTarget(
      id: "under-notch", frame: CGRect(x: 700, y: 952, width: 60, height: 24),
      role: "AXMenuBarItem",
      providerID: AppDelegate.menuBarProviderID)
    XCTAssertEqual(
      AppDelegate.filterMenuTitleTargets(
        [fileMenu, underNotchMenu],
        screens: [(frame: screen, notch: notch)],
        elevatedStatusBarBands: []
      ).map(\.id),
      ["file"])
    XCTAssertTrue(
      AppDelegate.filterMenuTitleTargets(
        [fileMenu, underNotchMenu],
        screens: [(frame: screen, notch: notch)],
        elevatedStatusBarBands: [barBand]
      ).isEmpty)
  }

  func testSystemSurfaceTargetsCombinesMenuBarNotificationsAndDock() {
    let menuTitle = JumpTarget(
      id: "menu_file", frame: CGRect(x: 80, y: 952, width: 44, height: 24), role: "AXMenuBarItem",
      providerID: AppDelegate.menuBarProviderID)
    let statusItem = JumpTarget(
      id: "status_item_7_1", frame: CGRect(x: 1300, y: 952, width: 28, height: 24),
      role: "AXMenuBarItem", providerID: AppDelegate.menuBarProviderID)
    let notification = JumpTarget(
      id: "notif_reply", frame: CGRect(x: 1120, y: 820, width: 80, height: 28),
      role: "AXButton", providerID: AppDelegate.notificationsProviderID)
    let dockIcon = JumpTarget(
      id: "dock_finder", frame: CGRect(x: 400, y: 8, width: 56, height: 56),
      role: "AXDockItem", providerID: AppDelegate.dockProviderID)

    let combined = AppDelegate.systemSurfaceTargets(
      menuTitles: [menuTitle],
      statusItems: [statusItem],
      notifications: [notification],
      dock: [dockIcon])

    XCTAssertEqual(
      combined.map(\.id), ["menu_file", "status_item_7_1", "notif_reply", "dock_finder"])
    XCTAssertEqual(
      Set(combined.map(\.providerID)),
      [
        AppDelegate.menuBarProviderID,
        AppDelegate.notificationsProviderID,
        AppDelegate.dockProviderID,
      ])
    for target in combined {
      XCTAssertTrue(
        SmartInsertPolicy.nonAppSurfaceProviders.contains(target.providerID),
        "\(target.providerID) must be classified as a non-app system surface")
    }
  }

  private func window(
    pid: pid_t, number: CGWindowID, layer: Int, x: CGFloat, width: CGFloat, alpha: Double = 1
  ) -> WindowSnapshot.StatusItemWindow {
    WindowSnapshot.StatusItemWindow(
      ownerPID: pid,
      windowNumber: number,
      layer: layer,
      cgBounds: CGRect(x: x, y: 0, width: width, height: 24),
      ownerName: "Owner",
      alpha: alpha)
  }
}

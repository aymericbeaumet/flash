import CoreGraphics
import XCTest

@testable import flash

final class WindowSnapshotTests: XCTestCase {
  func testFocusedWindowVisibleRegionSubtractsHigherZWindows() {
    let focused = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 0, y: 0, width: 100, height: 100))
    let occluder = WindowSnapshot.Entry(
      pid: 7,
      layer: 0,
      nsBounds: CGRect(x: 25, y: 25, width: 50, height: 50))

    let snapshot = WindowSnapshot.build(entries: [occluder, focused], focusedPid: 42)

    XCTAssertEqual(snapshot.activeWindowFrame, focused.nsBounds)
    let visible = snapshot.visibleRegions[42] ?? []
    XCTAssertEqual(visible.count, 4)
    let visibleArea = visible.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
    XCTAssertEqual(visibleArea, 7_500)
    XCTAssertFalse(visible.contains { $0.contains(CGPoint(x: 50, y: 50)) })
  }

  /// The occlusion signature follows what covers the active window: a
  /// foreign window moving over it changes the signature, one elsewhere on
  /// the screen does not, and the same window list always yields the same
  /// signature through the one builder a walk and a lookup share.
  func testOcclusionSignatureTracksTheWindowsOverTheActiveWindow() {
    let focused = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 100, height: 100))
    func signature(_ entries: [WindowSnapshot.Entry]) -> WindowSnapshot.OcclusionSignature? {
      WindowSnapshot.OcclusionSignature(
        snapshot: WindowSnapshot.build(
          entries: entries, focusedPid: 42, frontmostPID: 42, ignoringPids: [],
          walkedWindowFrame: focused.nsBounds),
        pid: 42)
    }
    let clear = signature([focused])
    XCTAssertEqual(clear?.fragments, [focused.nsBounds])
    let over = WindowSnapshot.Entry(
      pid: 7, layer: 3, nsBounds: CGRect(x: 25, y: 25, width: 50, height: 50))
    XCTAssertNotEqual(signature([over, focused]), clear, "a window over it changes the cover")
    let beside = WindowSnapshot.Entry(
      pid: 7, layer: 3, nsBounds: CGRect(x: 200, y: 0, width: 50, height: 50))
    XCTAssertEqual(signature([beside, focused]), clear, "a window beside it does not")
    XCTAssertEqual(
      signature([over, focused]), signature([over, focused]), "one list, one signature")
    // The frontmost app's window under another app's normal window is the
    // window list lagging an activation: the repaired build is the one a walk
    // and a lookup both use, so they agree here too.
    let lagging = WindowSnapshot.Entry(
      pid: 7, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 100, height: 100))
    XCTAssertEqual(signature([lagging, focused]), clear)
  }

  func testTheWalkedWindowIsTheSurfaceAndTheAppsTooltipOnlyCoversItsPatch() {
    // Firefox's "Verified by" tooltip: a small same-app window at a popup level
    // above the window the AX walk covers.
    let main = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 0, y: 30, width: 2048, height: 1122))
    let tooltip = WindowSnapshot.Entry(
      pid: 42, layer: 101, nsBounds: CGRect(x: 280, y: 1060, width: 300, height: 26))

    let frontmost = WindowSnapshot.build(entries: [tooltip, main], focusedPid: 42)
    XCTAssertEqual(frontmost.activeWindowFrame, tooltip.nsBounds, "the old scoping")

    let walked = WindowSnapshot.build(
      entries: [tooltip, main], focusedPid: 42, walkedWindowFrame: main.nsBounds)
    XCTAssertEqual(walked.activeWindowFrame, main.nsBounds)
    let visible = walked.visibleRegions[42] ?? []
    XCTAssertTrue(visible.contains { $0.contains(CGPoint(x: 1000, y: 500)) })
    XCTAssertFalse(visible.contains { $0.contains(CGPoint(x: 400, y: 1070)) })

    // A popup the walk covers (it has focus) stays the surface.
    let popup = WindowSnapshot.build(
      entries: [tooltip, main], focusedPid: 42, walkedWindowFrame: tooltip.nsBounds)
    XCTAssertEqual(popup.activeWindowFrame, tooltip.nsBounds)
  }

  func testTransparentWindowsCoverNothing() {
    let focused = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 100, height: 100))
    let invisible = WindowSnapshot.Entry(
      pid: 7, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 100, height: 100), alpha: 0)
    let snapshot = WindowSnapshot.build(entries: [invisible, focused], focusedPid: 42)
    XCTAssertEqual(snapshot.visibleRegions[42], [focused.nsBounds])
  }

  func testFrontmostLagIgnoresOtherAppsNormalWindowsButNotFloatingOnes() {
    // Same frame as the previous app's window: while the window list lags an
    // activation, that window still reads as on top and covers everything.
    let frame = CGRect(x: 0, y: 30, width: 2048, height: 1122)
    let focused = WindowSnapshot.Entry(pid: 42, layer: 0, nsBounds: frame)
    let previousApp = WindowSnapshot.Entry(pid: 7, layer: 0, nsBounds: frame)
    let floating = WindowSnapshot.Entry(
      pid: 9, layer: 3, nsBounds: CGRect(x: 0, y: 30, width: 200, height: 1122))

    let strict = WindowSnapshot.build(entries: [floating, previousApp, focused], focusedPid: 42)
    XCTAssertTrue(strict.visibleRegions[42]?.isEmpty ?? true)

    let repaired = WindowSnapshot.build(
      entries: [floating, previousApp, focused], focusedPid: 42, frontmostLayerLag: true)
    let visible = repaired.visibleRegions[42] ?? []
    XCTAssertFalse(visible.isEmpty)
    XCTAssertFalse(
      visible.contains { $0.contains(CGPoint(x: 100, y: 500)) }, "a floating panel still covers")
    XCTAssertTrue(visible.contains { $0.contains(CGPoint(x: 1000, y: 500)) })
  }

  func testOnlyFrontMostFocusedWindowIsHintable() {
    let front = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 0, y: 0, width: 80, height: 80))
    let backSamePid = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 100, y: 100, width: 80, height: 80))

    let snapshot = WindowSnapshot.build(entries: [front, backSamePid], focusedPid: 42)

    XCTAssertEqual(snapshot.activeWindowFrame, front.nsBounds)
    XCTAssertEqual(snapshot.visibleRegions[42], [front.nsBounds])
  }

  func testFocusedHighLayerPopupBecomesActiveSurface() {
    let popup = WindowSnapshot.Entry(
      pid: 42,
      layer: Int(CGWindowLevelForKey(.floatingWindow)),
      nsBounds: CGRect(x: 20, y: 20, width: 40, height: 40))
    let main = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 0, y: 0, width: 100, height: 100))

    let snapshot = WindowSnapshot.build(entries: [popup, main], focusedPid: 42)

    XCTAssertEqual(snapshot.activeWindowFrame, popup.nsBounds)
    XCTAssertEqual(snapshot.visibleRegions[42], [popup.nsBounds])
    XCTAssertEqual(
      WindowSnapshot.topApplicationWindowFrame(entries: [popup, main], focusedPid: 42),
      main.nsBounds)
  }

  func testOtherPidHighLayerWindowOnlyOccludesFocusedSurface() {
    let statusPopover = WindowSnapshot.Entry(
      pid: 7,
      layer: Int(CGWindowLevelForKey(.statusWindow)),
      nsBounds: CGRect(x: 25, y: 25, width: 50, height: 50))
    let focused = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 0, y: 0, width: 100, height: 100))

    let snapshot = WindowSnapshot.build(entries: [statusPopover, focused], focusedPid: 42)

    XCTAssertEqual(snapshot.activeWindowFrame, focused.nsBounds)
    XCTAssertNil(snapshot.visibleRegions[7])
    let visibleArea = (snapshot.visibleRegions[42] ?? []).reduce(CGFloat(0)) {
      $0 + $1.width * $1.height
    }
    XCTAssertEqual(visibleArea, 7_500)
  }

  func testLayer0CardAnchoredOverMainWindowMergesIntoMainSurface() {
    // Firefox draws its tab-hover preview as a small layer-0 WindowServer window
    // floating over the page. It must not hijack the active surface.
    let card = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 1400, y: 600, width: 280, height: 78))
    let main = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 0, y: 0, width: 1920, height: 1050))

    let snapshot = WindowSnapshot.build(entries: [card, main], focusedPid: 42)

    // Hint scope and the active-window border both track the main window.
    XCTAssertEqual(snapshot.activeWindowFrame, main.nsBounds)
    XCTAssertEqual(
      WindowSnapshot.topApplicationWindowFrame(entries: [card, main], focusedPid: 42),
      main.nsBounds)
    // The card still occludes its own little patch (no hints drawn over it).
    let visible = snapshot.visibleRegions[42] ?? []
    let visibleArea = visible.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
    XCTAssertEqual(visibleArea, 1920 * 1050 - 280 * 78)
    XCTAssertFalse(visible.contains { $0.contains(CGPoint(x: 1540, y: 639)) })
  }

  func testLargeContainedSiblingIsNotTreatedAsAnchoredCard() {
    // A half-size window contained in the main window is a peer surface, not a
    // hover card — the frontmost one keeps its own scope (area threshold guard).
    let front = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 100, y: 100, width: 1200, height: 800))
    let main = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 0, y: 0, width: 1920, height: 1050))

    let snapshot = WindowSnapshot.build(entries: [front, main], focusedPid: 42)
    XCTAssertEqual(snapshot.activeWindowFrame, front.nsBounds)
  }

  func testIsAnchoredCardClassification() {
    let main = CGRect(x: 0, y: 0, width: 1920, height: 1050)
    let card = CGRect(x: 1400, y: 600, width: 280, height: 78)
    let halfWindow = CGRect(x: 100, y: 100, width: 1200, height: 800)

    XCTAssertTrue(WindowSnapshot.isAnchoredCard(card, amongLayer0App: [card, main]))
    // Too large relative to the parent (48% of its area) — a peer, not a card.
    XCTAssertFalse(WindowSnapshot.isAnchoredCard(halfWindow, amongLayer0App: [halfWindow, main]))
    // No larger parent present — nothing to be anchored over.
    XCTAssertFalse(WindowSnapshot.isAnchoredCard(card, amongLayer0App: [card]))
    // A card-sized window that isn't contained in the parent isn't anchored.
    let offscreenCard = CGRect(x: 2000, y: 600, width: 280, height: 78)
    XCTAssertFalse(
      WindowSnapshot.isAnchoredCard(offscreenCard, amongLayer0App: [offscreenCard, main]))
  }

  func testTopInteractionEntryAtPointUsesZOrderAndIgnoresFlashPID() {
    let frontFlashOverlay = WindowSnapshot.Entry(
      pid: 99,
      layer: Int(CGWindowLevelForKey(.statusWindow)),
      nsBounds: CGRect(x: 0, y: 0, width: 200, height: 200))
    let clickedTerminal = WindowSnapshot.Entry(
      pid: 42,
      layer: 0,
      nsBounds: CGRect(x: 10, y: 10, width: 100, height: 100))
    let oldFrontmostBrowser = WindowSnapshot.Entry(
      pid: 7,
      layer: 0,
      nsBounds: CGRect(x: 150, y: 10, width: 100, height: 100))

    XCTAssertEqual(
      WindowSnapshot.topInteractionEntry(
        at: CGPoint(x: 25, y: 25),
        entries: [frontFlashOverlay, clickedTerminal, oldFrontmostBrowser],
        ignoringPids: [99])?.pid,
      42)
    XCTAssertNil(
      WindowSnapshot.topInteractionEntry(
        at: CGPoint(x: 300, y: 25),
        entries: [frontFlashOverlay, clickedTerminal, oldFrontmostBrowser],
        ignoringPids: [99]))
  }

  /// A fully transparent window is click-through, so a physical click is
  /// never routed to it: the logged case was a test run's transparent
  /// floating panel over the whole screen taking the click meant for Firefox.
  func testTopInteractionEntryAtPointSkipsFullyTransparentWindows() {
    let transparentPanel = WindowSnapshot.Entry(
      pid: 64_238,
      layer: Int(CGWindowLevelForKey(.floatingWindow)),
      nsBounds: CGRect(x: 0, y: 0, width: 2_048, height: 1_152),
      alpha: 0)
    let browser = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 2_048, height: 1_122))

    XCTAssertEqual(
      WindowSnapshot.topInteractionEntry(
        at: CGPoint(x: 1_635, y: 1_100), entries: [transparentPanel, browser])?.pid,
      42)
  }

  func testZeroBridgeCFArrayEntriesConvertToNSScreenCoordinatesAndSkipMalformedItems() {
    let validRect = CGRect(x: 10, y: 20, width: 200, height: 100).dictionaryRepresentation
    let secondRect = CGRect(x: 50, y: 100, width: 300, height: 400).dictionaryRepresentation
    let zeroRect = CGRect(x: 0, y: 0, width: 0, height: 100).dictionaryRepresentation

    let firstDict: NSDictionary = [
      kCGWindowOwnerPID as String: NSNumber(value: Int32(42)),
      kCGWindowLayer as String: NSNumber(value: 3),
      kCGWindowAlpha as String: NSNumber(value: 0.5),
      kCGWindowNumber as String: NSNumber(value: 101),
      kCGWindowBounds as String: validRect,
    ]
    let defaultsDict: NSDictionary = [
      kCGWindowOwnerPID as String: NSNumber(value: 77),
      kCGWindowBounds as String: secondRect,
    ]
    let zeroAreaDict: NSDictionary = [
      kCGWindowOwnerPID as String: NSNumber(value: Int32(99)),
      kCGWindowBounds as String: zeroRect,
    ]
    let missingBoundsDict: NSDictionary = [
      kCGWindowOwnerPID as String: NSNumber(value: Int32(100))
    ]
    let rawArray: CFArray =
      [firstDict, defaultsDict, zeroAreaDict, missingBoundsDict, "not-a-dict"] as CFArray

    let cfEntries = WindowSnapshot.entries(from: rawArray, primaryH: 900)
    XCTAssertEqual(cfEntries.count, 2)
    XCTAssertEqual(
      cfEntries[0],
      WindowSnapshot.Entry(
        pid: 42, layer: 3, nsBounds: CGRect(x: 10, y: 780, width: 200, height: 100), alpha: 0.5,
        windowNumber: 101))
    XCTAssertEqual(
      cfEntries[1],
      WindowSnapshot.Entry(
        pid: 77, layer: 0, nsBounds: CGRect(x: 50, y: 400, width: 300, height: 400), alpha: 1,
        windowNumber: 0))
  }

  func testZeroBridgeMenuBarAndStatusItemWindowDecodersFilterByLayer() {
    let menuLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
    let statusLayer = NSWindow.Level.statusBar.rawValue
    let rawArray: CFArray =
      [
        [
          kCGWindowOwnerPID as String: NSNumber(value: Int32(10)),
          kCGWindowLayer as String: NSNumber(value: menuLayer),
          kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 1728, height: 37)
            .dictionaryRepresentation,
        ] as NSDictionary,
        [
          kCGWindowOwnerPID as String: NSNumber(value: Int32(99)),
          kCGWindowLayer as String: NSNumber(value: menuLayer),
          kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 1728, height: 37)
            .dictionaryRepresentation,
        ] as NSDictionary,
        [
          kCGWindowOwnerPID as String: NSNumber(value: Int32(7)),
          kCGWindowLayer as String: NSNumber(value: statusLayer),
          kCGWindowNumber as String: NSNumber(value: 11),
          kCGWindowOwnerName as String: "Control Center",
          kCGWindowBounds as String: CGRect(x: 1700, y: 0, width: 30, height: 24)
            .dictionaryRepresentation,
        ] as NSDictionary,
      ] as CFArray

    XCTAssertEqual(
      WindowSnapshot.menuBarWindowBounds(from: rawArray, excludingPID: 99),
      [CGRect(x: 0, y: 0, width: 1728, height: 37)])
    XCTAssertEqual(
      WindowSnapshot.statusItemWindows(from: rawArray),
      [
        WindowSnapshot.StatusItemWindow(
          ownerPID: 7,
          windowNumber: 11,
          layer: statusLayer,
          cgBounds: CGRect(x: 1700, y: 0, width: 30, height: 24),
          ownerName: "Control Center")
      ])
  }

  /// The regression: an open Notification Center panel covered the
  /// frontmost window, and every discovery warned again (66 times in one
  /// session). A covering warns when it starts or changes, logs its repeats
  /// at debug, and warns again once the window was visible in between.
  func testACoveredFrontmostWindowWarnsOncePerEpisode() {
    let focused = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 100, height: 100))
    let panel = WindowSnapshot.Entry(
      pid: 767, layer: 21, nsBounds: CGRect(x: 0, y: 0, width: 400, height: 400))
    let lock = NSLock()
    var levels: [FlashLog.Level] = []
    let sink = FlashLog.addSink { record in
      guard record.message.hasPrefix("[discover] frontmost_window_covered") else { return }
      lock.lock()
      levels.append(record.level)
      lock.unlock()
    }
    defer { FlashLog.removeSink(sink) }
    func walk(_ entries: [WindowSnapshot.Entry]) {
      _ = WindowSnapshot.build(
        entries: entries, focusedPid: 42, frontmostPID: 42, ignoringPids: [],
        walkedWindowFrame: focused.nsBounds)
    }
    walk([focused])
    walk([panel, focused])
    walk([panel, focused])
    walk([panel, focused])
    walk([focused])
    walk([panel, focused])
    lock.lock()
    defer { lock.unlock() }
    XCTAssertEqual(levels, [.warn, .debug, .debug, .warn])
  }

  func testSubtractDiscardsNarrowRoundingSlivers() {
    let base = CGRect(x: 0, y: 0, width: 400, height: 400)
    // Two occluders leaving a 1pt gap between x=199 and x=200 and a 1pt edge at top.
    let occluders = [
      CGRect(x: 0, y: 0, width: 199, height: 399),
      CGRect(x: 200, y: 0, width: 200, height: 399),
    ]
    let fragments = WindowSnapshot.visibleFragments(of: base, under: occluders)
    XCTAssertTrue(
      fragments.isEmpty,
      "sub-2pt rounding slits must be discarded instead of multiplying fragments: \(fragments)")
  }

  func testComplexOcclusionNeverDropsLaterHigherZOccluders() {
    let base = CGRect(x: 0, y: 0, width: 1000, height: 800)
    // Cross-hatch the left half with 30 staggered floating windows to push fragment count high,
    // then cover the entire right half with one later occluder.
    var occluders: [CGRect] = []
    for row in 0..<6 {
      for col in 0..<5 {
        occluders.append(
          CGRect(x: CGFloat(col * 90 + 20), y: CGFloat(row * 120 + 20), width: 40, height: 40))
      }
    }
    let rightCover = CGRect(x: 500, y: 0, width: 500, height: 800)
    occluders.append(rightCover)

    let fragments = WindowSnapshot.visibleFragments(of: base, under: occluders)
    XCTAssertFalse(fragments.isEmpty)
    for frag in fragments {
      XCTAssertFalse(
        frag.intersects(rightCover),
        "later higher-z occluder must never be skipped: fragment \(frag) overlapped \(rightCover)")
    }

    // A full-cover occluder after many small windows still clears everything.
    let fullCovered = WindowSnapshot.visibleFragments(of: base, under: occluders + [base])
    XCTAssertTrue(fullCovered.isEmpty)
  }

  func testTopmostWindowAtInspectsAllLayersAndSkipsFlashTransparentAndDesktop() {
    let flashOverlay = WindowSnapshot.Entry(
      pid: 99, layer: 1000, nsBounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
    let transparentHelper = WindowSnapshot.Entry(
      pid: 50, layer: 25, nsBounds: CGRect(x: 0, y: 0, width: 1440, height: 900), alpha: 0)
    let statusItem = WindowSnapshot.Entry(
      pid: 42, layer: 25, nsBounds: CGRect(x: 1200, y: 870, width: 30, height: 30))
    let menuBar = WindowSnapshot.Entry(
      pid: 10, layer: 24, nsBounds: CGRect(x: 0, y: 870, width: 1440, height: 30))
    let notificationCenter = WindowSnapshot.Entry(
      pid: 11, layer: 21, nsBounds: CGRect(x: 1000, y: 400, width: 400, height: 450))
    let dock = WindowSnapshot.Entry(
      pid: 12, layer: 20, nsBounds: CGRect(x: 200, y: 0, width: 800, height: 70))
    let appWindow = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 100, y: 50, width: 1300, height: 850))
    let wallpaper = WindowSnapshot.Entry(
      pid: 13, layer: -2_147_483_623, nsBounds: CGRect(x: 0, y: 0, width: 1440, height: 900))

    let entries = [
      flashOverlay, transparentHelper, statusItem, menuBar, notificationCenter, dock, appWindow,
      wallpaper,
    ]

    // Layer-25 NSStatusItem wins over menu bar and app window behind it.
    XCTAssertEqual(
      WindowSnapshot.topmostWindowAt(
        point: CGPoint(x: 1215, y: 885), entries: entries, ignoringPids: [99])?.layer,
      25)
    // Layer-24 native menu bar wins over app window behind it.
    XCTAssertEqual(
      WindowSnapshot.topmostWindowAt(
        point: CGPoint(x: 500, y: 885), entries: entries, ignoringPids: [99])?.layer,
      24)
    // Layer-21 Notification Center wins over app window behind it.
    XCTAssertEqual(
      WindowSnapshot.topmostWindowAt(
        point: CGPoint(x: 1100, y: 500), entries: entries, ignoringPids: [99])?.layer,
      21)
    // Layer-20 Dock wins over app window behind it.
    XCTAssertEqual(
      WindowSnapshot.topmostWindowAt(
        point: CGPoint(x: 400, y: 60), entries: entries, ignoringPids: [99])?.layer,
      20)
    // Plain external app window at layer 0 (skipping Flash overlay + transparent helper).
    let appHit = WindowSnapshot.topmostWindowAt(
      point: CGPoint(x: 500, y: 500), entries: entries, ignoringPids: [99])
    XCTAssertEqual(appHit?.pid, 42)
    XCTAssertEqual(appHit?.layer, 0)
    // Bare desktop wallpaper (negative layer only) returns nil.
    XCTAssertNil(
      WindowSnapshot.topmostWindowAt(
        point: CGPoint(x: 20, y: 20), entries: entries, ignoringPids: [99]))
  }

  func testWindowNumberMatchesActiveSurfaceAcrossLayersBeforeFrameFallback() {
    let frontWin = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 100, y: 100, width: 600, height: 400),
      windowNumber: 101)
    let backSameBounds = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 100, y: 100, width: 600, height: 400),
      windowNumber: 102)
    let floatingPanel = WindowSnapshot.Entry(
      pid: 42, layer: Int(CGWindowLevelForKey(.floatingWindow)),
      nsBounds: CGRect(x: 200, y: 200, width: 300, height: 200),
      windowNumber: 103)

    // Matching by exact CGWindowID targets the floating panel even when a layer-0
    // window appears alongside it, and records `activeWindowNumber`.
    let byID = WindowSnapshot.build(
      entries: [floatingPanel, frontWin, backSameBounds], focusedPid: 42,
      walkedWindowFrame: frontWin.nsBounds, walkedWindowNumber: 103)
    XCTAssertEqual(byID.activeWindowNumber, 103)
    XCTAssertEqual(byID.activeWindowFrame, floatingPanel.nsBounds)

    // Matching a back window with identical bounds by windowNumber sees frontWin as occluder.
    let occludedBack = WindowSnapshot.build(
      entries: [frontWin, backSameBounds], focusedPid: 42,
      walkedWindowFrame: frontWin.nsBounds, walkedWindowNumber: 102)
    XCTAssertEqual(occludedBack.activeWindowNumber, 102)
    XCTAssertTrue(occludedBack.visibleRegions[42]?.isEmpty ?? true)

    // Frame fallback is used only when walkedWindowNumber is nil.
    let byFrame = WindowSnapshot.build(
      entries: [floatingPanel, frontWin], focusedPid: 42,
      walkedWindowFrame: frontWin.nsBounds, walkedWindowNumber: nil)
    XCTAssertEqual(byFrame.activeWindowNumber, 101)
    XCTAssertEqual(byFrame.activeWindowFrame, frontWin.nsBounds)
  }

  func testDisplayFramesClipWindowsBeforeOcclusionSubtraction() {
    let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
    // Window extends 200 pt off the left edge and 100 pt off the right edge.
    let straddling = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: -200, y: 100, width: 1740, height: 500),
      windowNumber: 201)
    let cover = WindowSnapshot.Entry(
      pid: 77, layer: 0, nsBounds: CGRect(x: 500, y: 100, width: 400, height: 500),
      windowNumber: 202)
    let offDisplay = WindowSnapshot.Entry(
      pid: 88, layer: 0, nsBounds: CGRect(x: -10_000, y: -10_000, width: 800, height: 600),
      windowNumber: 203)

    // Single-surface build clips straddling window to [0, 1440] before subtracting cover [500, 900].
    let sortRects: ([CGRect]) -> [CGRect] = {
      $0.sorted {
        ($0.minX, $0.minY, $0.width, $0.height) < ($1.minX, $1.minY, $1.width, $1.height)
      }
    }
    let snap = WindowSnapshot.build(
      entries: [cover, straddling], focusedPid: 42, displayFrames: [display])
    let regs = sortRects(snap.visibleRegions[42] ?? [])
    XCTAssertEqual(
      regs,
      [
        CGRect(x: 0, y: 100, width: 500, height: 500),
        CGRect(x: 900, y: 100, width: 540, height: 500),
      ])

    // Multi-surface build and visibleRegions(ofEntryAt:) clip to displayFrames too.
    let multi = WindowSnapshot.buildMultiSurfaceVisibleRegions(
      entries: [cover, straddling, offDisplay], focusedPids: [42, 88],
      displayFrames: [display])
    XCTAssertEqual(sortRects(multi[42] ?? []), regs)
    XCTAssertTrue(multi[88]?.isEmpty ?? true)

    let singleEntry = WindowSnapshot.visibleRegions(
      ofEntryAt: 1, in: [cover, straddling], displayFrames: [display])
    XCTAssertEqual(sortRects(singleEntry), regs)

    // Offscreen tests passing displayFrames: nil keep full unclipped bounds.
    let offscreenSnap = WindowSnapshot.build(
      entries: [offDisplay], focusedPid: 88, displayFrames: nil)
    XCTAssertEqual(offscreenSnap.visibleRegions[88], [offDisplay.nsBounds])
  }

  func testSyntheticOccludersSubtractStatusBarHoverPopupAndNotch() {
    let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let statusBand = CGRect(x: 0, y: 945, width: 1512, height: 37)
    let hoverPopup = CGRect(x: 900, y: 600, width: 320, height: 345)
    let notch = CGRect(x: 660, y: 945, width: 192, height: 37)

    // AppMonitor.syntheticOccluders omits status bar bands while yielding, includes
    // hover popup, and includes notch only when native menu bar is hidden.
    let hiddenMenu = AppMonitor.syntheticOccluders(
      statusBarPaintedBands: [statusBand],
      statusBarYieldsToNativeMenuBar: false,
      hoverPopupFrame: hoverPopup,
      screens: [(frame: display, visibleFrame: display, notch: notch)],
      nativeMenuBarAutoHidden: true)
    XCTAssertEqual(hiddenMenu, [statusBand, hoverPopup, notch])

    let yieldingVisibleMenu = AppMonitor.syntheticOccluders(
      statusBarPaintedBands: [statusBand],
      statusBarYieldsToNativeMenuBar: true,
      hoverPopupFrame: nil,
      screens: [
        (
          frame: display,
          visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
          notch: notch
        )
      ],
      nativeMenuBarAutoHidden: false)
    XCTAssertEqual(yieldingVisibleMenu, [])

    // WindowSnapshot.build subtracts syntheticOccluders from visibleRegions.
    let win = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 1512, height: 982), windowNumber: 301)
    let snap = WindowSnapshot.build(
      entries: [win], focusedPid: 42,
      displayFrames: [display], syntheticOccluders: [statusBand, hoverPopup])
    let regs = snap.visibleRegions[42] ?? []
    XCTAssertFalse(regs.isEmpty)
    for frag in regs {
      XCTAssertFalse(frag.intersects(statusBand), "status bar band must be subtracted: \(frag)")
      XCTAssertFalse(frag.intersects(hoverPopup), "hover popup must be subtracted: \(frag)")
    }
  }

  func testFrontmostLayerLagIsTimeBoundedTo300ms() {
    let t0 = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    let t150ms = DispatchTime(uptimeNanoseconds: t0.uptimeNanoseconds + 150_000_000)
    let t300ms = DispatchTime(uptimeNanoseconds: t0.uptimeNanoseconds + 300_000_000)
    let t301ms = DispatchTime(uptimeNanoseconds: t0.uptimeNanoseconds + 301_000_000)

    XCTAssertTrue(
      WindowSnapshot.isWithinFrontmostLayerLagWindow(
        focusedPid: 42, lastActivated: (42, t0), now: t150ms))
    XCTAssertTrue(
      WindowSnapshot.isWithinFrontmostLayerLagWindow(
        focusedPid: 42, lastActivated: (42, t0), now: t300ms))
    XCTAssertFalse(
      WindowSnapshot.isWithinFrontmostLayerLagWindow(
        focusedPid: 42, lastActivated: (42, t0), now: t301ms))
    XCTAssertFalse(
      WindowSnapshot.isWithinFrontmostLayerLagWindow(
        focusedPid: 42, lastActivated: (99, t0), now: t150ms))
    XCTAssertFalse(
      WindowSnapshot.isWithinFrontmostLayerLagWindow(
        focusedPid: 42, lastActivated: nil, now: t150ms))

    let other = WindowSnapshot.Entry(
      pid: 99, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 800, height: 600), windowNumber: 401)
    let focused = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 800, height: 600), windowNumber: 402)

    // Within 300 ms lag window, stale layer-0 sibling does not zero out frontmost app.
    let duringLag = WindowSnapshot.build(
      entries: [other, focused], focusedPid: 42, frontmostPID: 42, ignoringPids: [],
      walkedWindowFrame: nil, allowFrontmostLayerLag: true)
    XCTAssertEqual(duringLag.visibleRegions[42], [focused.nsBounds])

    // Past 300 ms lag window, higher-z layer-0 occluder is honored.
    let pastLag = WindowSnapshot.build(
      entries: [other, focused], focusedPid: 42, frontmostPID: 42, ignoringPids: [],
      walkedWindowFrame: nil, allowFrontmostLayerLag: false)
    XCTAssertTrue(pastLag.visibleRegions[42]?.isEmpty ?? true)
  }

  func testOcclusionSignatureTracksWindowNumberDisplayFramesAndSyntheticOccluders() {
    let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let winA = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 100, y: 100, width: 600, height: 400),
      windowNumber: 501)
    let winB = WindowSnapshot.Entry(
      pid: 42, layer: 0, nsBounds: CGRect(x: 100, y: 100, width: 600, height: 400),
      windowNumber: 502)

    let sigA = WindowSnapshot.OcclusionSignature(
      snapshot: WindowSnapshot.build(
        entries: [winA], focusedPid: 42, displayFrames: [display]),
      pid: 42)
    let sigB = WindowSnapshot.OcclusionSignature(
      snapshot: WindowSnapshot.build(
        entries: [winB], focusedPid: 42, displayFrames: [display]),
      pid: 42)
    XCTAssertNotEqual(sigA, sigB, "different windowNumber must produce distinct signature")

    let sigOtherDisplay = WindowSnapshot.OcclusionSignature(
      snapshot: WindowSnapshot.build(
        entries: [winA], focusedPid: 42,
        displayFrames: [CGRect(x: 0, y: 0, width: 1920, height: 1080)]),
      pid: 42)
    XCTAssertNotEqual(sigA, sigOtherDisplay, "display change must change signature")

    let sigWithBar = WindowSnapshot.OcclusionSignature(
      snapshot: WindowSnapshot.build(
        entries: [winA], focusedPid: 42,
        displayFrames: [display],
        syntheticOccluders: [CGRect(x: 0, y: 868, width: 1440, height: 32)]),
      pid: 42)
    XCTAssertNotEqual(sigA, sigWithBar, "synthetic occluder change must change signature")
  }

  func testStatusItemWindowsFiltersOutTransparentEntries() {
    let raw: [[String: Any]] = [
      [
        kCGWindowLayer as String: NSWindow.Level.statusBar.rawValue,
        kCGWindowOwnerPID as String: 7,
        kCGWindowNumber as String: 11,
        kCGWindowAlpha as String: 1.0,
        kCGWindowBounds as String: ["X": 1200.0, "Y": 0.0, "Width": 28.0, "Height": 24.0],
      ],
      [
        kCGWindowLayer as String: NSWindow.Level.statusBar.rawValue,
        kCGWindowOwnerPID as String: 8,
        kCGWindowNumber as String: 12,
        kCGWindowAlpha as String: 0.0,
        kCGWindowBounds as String: ["X": 1240.0, "Y": 0.0, "Width": 28.0, "Height": 24.0],
      ],
      [
        kCGWindowLayer as String: NSWindow.Level.statusBar.rawValue,
        kCGWindowOwnerPID as String: 9,
        kCGWindowNumber as String: 13,
        kCGWindowAlpha as String: 0.05,
        kCGWindowBounds as String: ["X": 1280.0, "Y": 0.0, "Width": 28.0, "Height": 24.0],
      ],
    ]
    let items = WindowSnapshot.statusItemWindows(from: raw as CFArray)
    XCTAssertEqual(items.map(\.windowNumber), [11])
  }
}

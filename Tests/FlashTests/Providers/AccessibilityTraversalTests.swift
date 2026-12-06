import CoreGraphics
import FlashCore
import XCTest

@testable import FlashProviders

final class WindowChromeHintTests: XCTestCase {
  func testACloseButtonJustOutsideTheClipIsStillAHint() {
    let clip = CGRect(x: 100, y: 100, width: 800, height: 600)
    let titleBar = CGPoint(x: 114, y: clip.maxY + 12)
    XCTAssertTrue(
      AccessibilityProvider.acceptsHintCenter(titleBar, visible: clip, subrole: "AXCloseButton"))
    XCTAssertTrue(
      AccessibilityProvider.acceptsHintCenter(
        CGPoint(x: clip.maxX - 16, y: clip.maxY + 10), visible: clip, subrole: "AXHelpButton"))
    XCTAssertFalse(
      AccessibilityProvider.acceptsHintCenter(titleBar, visible: clip, subrole: nil))
    XCTAssertFalse(
      AccessibilityProvider.acceptsHintCenter(titleBar, visible: clip, subrole: "AXMinimizeButton"))
    XCTAssertFalse(
      AccessibilityProvider.acceptsHintCenter(
        CGPoint(x: 114, y: clip.maxY + 40), visible: clip, subrole: "AXCloseButton"))
    XCTAssertTrue(
      AccessibilityProvider.acceptsHintCenter(
        CGPoint(x: clip.midX, y: clip.midY), visible: clip, subrole: nil))
  }
}

final class AccessibilityTraversalTests: XCTestCase {
  func testWorklistHandlesDeepSingleChildTreesWithoutRecursion() {
    let maximumDepth = 100_000
    var visited = 0
    var worklist = AXTraversalWorklist(root: 0)

    while let depth = worklist.pop() {
      visited += 1
      if depth < maximumDepth {
        worklist.appendForDepthFirstVisit([depth + 1]) { $0 }
      }
    }

    XCTAssertEqual(visited, maximumDepth + 1)
  }

  func testWorklistPreservesRecursiveDepthFirstSiblingOrder() {
    let children = [
      0: [1, 2, 3],
      1: [4, 5],
      2: [6],
    ]
    var visited: [Int] = []
    var worklist = AXTraversalWorklist(root: 0)

    while let node = worklist.pop() {
      visited.append(node)
      worklist.appendForDepthFirstVisit(children[node] ?? []) { $0 }
    }

    XCTAssertEqual(visited, [0, 1, 4, 5, 2, 6, 3])
  }

  /// A native table walks only its visible rows: every other child (columns,
  /// header, rows AX already dropped from `AXRows`) keeps its place, and the
  /// scrolled-off rows cost no batched read at all.
  func testTableWalksVisibleRowsInsteadOfEveryRow() {
    let rows = (0..<5_000).map { "row\($0)" }
    let children = ["header"] + rows + ["column"]
    let visible = Array(rows[40..<60])
    XCTAssertEqual(
      AccessibilityProvider.tableChildren(children: children, rows: rows, visibleRows: visible),
      ["header"] + visible + ["column"])
  }

  func testVirtualisedTableAppendsVisibleRowsItsChildrenLack() {
    // Some outlines expose their rows only through `AXVisibleRows`.
    XCTAssertEqual(
      AccessibilityProvider.tableChildren(
        children: ["column"], rows: ["a", "b", "c"], visibleRows: ["b", "c"]),
      ["column", "b", "c"])
    XCTAssertEqual(
      AccessibilityProvider.tableChildren(
        children: ["column", "b"], rows: nil, visibleRows: ["b", "c"]),
      ["column", "b", "c"], "unreadable AXRows keeps every child and adds the missing rows")
  }

  func testTableWithoutAVisibleRowListKeepsItsChildren() {
    // An empty or unreadable visible-row list is no evidence that a row is
    // off screen, so nothing is dropped.
    let children = ["header", "a", "b"]
    XCTAssertEqual(
      AccessibilityProvider.tableChildren(children: children, rows: ["a", "b"], visibleRows: nil),
      children)
    XCTAssertEqual(
      AccessibilityProvider.tableChildren(children: children, rows: ["a", "b"], visibleRows: []),
      children)
  }

  /// Missing-children retry is restricted strictly to container roles so leaves
  /// never pay a redundant second IPC.
  func testMissingChildrenRetryAppliesOnlyToContainerRoles() {
    for container in ["AXWindow", "AXGroup", "AXWebArea", "AXScrollArea", "AXTable", "AXOutline"] {
      XCTAssertTrue(AccessibilityProvider.shouldRetryMissingChildren(role: container), container)
    }
    for leaf in ["AXButton", "AXStaticText", "AXImage", "AXCheckBox", "AXTextField", nil] {
      XCTAssertFalse(
        AccessibilityProvider.shouldRetryMissingChildren(role: leaf), leaf ?? "nil")
    }
  }

  /// Shadowed `.pressAction` wrappers are dropped before calling
  /// `AXUIElementCopyActionNames`, while unshadowed wrappers and `.keyboardFocus`
  /// checks survive.
  func testUnshadowedPendingIndicesDropsShadowedPressWrappersOnly() {
    typealias C = AccessibilityProvider.PreDedupCandidate
    let button = C(
      frame: CGRect(x: 100, y: 100, width: 80, height: 30),
      isGenericContainer: false, isTextInput: false, isPressAction: false)
    let shadowedGroup = C(
      frame: CGRect(x: 98, y: 98, width: 84, height: 34),
      isGenericContainer: true, isTextInput: false, isPressAction: true)
    let distinctGroup = C(
      frame: CGRect(x: 400, y: 100, width: 84, height: 34),
      isGenericContainer: true, isTextInput: false, isPressAction: true)
    let keyboardFocusCheck = C(
      frame: CGRect(x: 100, y: 100, width: 80, height: 30),
      isGenericContainer: false, isTextInput: true, isPressAction: false)

    let kept = AccessibilityProvider.unshadowedPendingIndices(
      confirmed: [button],
      pending: [shadowedGroup, distinctGroup, keyboardFocusCheck])
    XCTAssertEqual(kept, [1, 2])
  }

  func testUnshadowedPendingIndicesAppliesFiveTierAndPaddedWrapperRules() {
    typealias C = AccessibilityProvider.PreDedupCandidate
    let textField = C(
      frame: CGRect(x: 100, y: 100, width: 200, height: 30), semanticTier: 0, isPressAction: false)
    let link = C(
      frame: CGRect(x: 100, y: 200, width: 100, height: 20), semanticTier: 1, isPressAction: false)
    // Smaller tier-2 image inside tier-0 textField (sizeRatio > 0.5) is shadowed.
    let shadowedImage = C(
      frame: CGRect(x: 105, y: 102, width: 180, height: 26), semanticTier: 2, isPressAction: true)
    // Padded generic wrapper around link (+24w, +16h, sizeRatio < 0.5) is shadowed.
    let paddedWrapper = C(
      frame: CGRect(x: 88, y: 192, width: 124, height: 36), semanticTier: 4, isPressAction: true)
    // Large card around link must NOT be pre-dropped.
    let largeCard = C(
      frame: CGRect(x: 50, y: 160, width: 460, height: 92), semanticTier: 4, isPressAction: true)
    // Tier-1 pending control over tier-1 confirmed is NOT pre-dropped before Tier-2 label/URL reads.
    let semanticPending = C(
      frame: CGRect(x: 100, y: 200, width: 100, height: 20), semanticTier: 1, isPressAction: true)

    let kept = AccessibilityProvider.unshadowedPendingIndices(
      confirmed: [textField, link],
      pending: [shadowedImage, paddedWrapper, largeCard, semanticPending])
    XCTAssertEqual(kept, [2, 3])
  }

  func testChildClipRectNarrowsForWebAreasNativeScrollAreasAndElectronPanes() {
    let window = CGRect(x: 0, y: 0, width: 1200, height: 800)
    let webViewport = CGRect(x: 0, y: 0, width: 1200, height: 700)
    let iframe = CGRect(x: 100, y: 100, width: 400, height: 300)
    let sidebar = CGRect(x: 0, y: 0, width: 240, height: 700)

    // Top-level AXWebArea clips out browser toolbar/tabs (y: 700..800).
    XCTAssertEqual(
      AccessibilityProvider.childClipRect(
        currentClip: window, role: "AXWebArea", frame: webViewport,
        insideWebArea: false, webAreasArePages: true),
      webViewport)
    // Nested iframe AXWebArea narrows further.
    XCTAssertEqual(
      AccessibilityProvider.childClipRect(
        currentClip: webViewport, role: "AXWebArea", frame: iframe,
        insideWebArea: true, webAreasArePages: true),
      iframe)
    // Native AXScrollArea narrows clip.
    XCTAssertEqual(
      AccessibilityProvider.childClipRect(
        currentClip: window, role: "AXScrollArea", frame: sidebar,
        insideWebArea: false, webAreasArePages: false),
      sidebar)
    // Electron scrollable pane (insideWebArea && !webAreasArePages) narrows clip.
    XCTAssertEqual(
      AccessibilityProvider.childClipRect(
        currentClip: webViewport, role: "AXScrollArea", frame: sidebar,
        insideWebArea: true, webAreasArePages: false),
      sidebar)
    // Browser page AXScrollArea narrows clip on fallback walks so scrolled-off
    // overflow containers do not leak targets past their viewport.
    XCTAssertEqual(
      AccessibilityProvider.childClipRect(
        currentClip: webViewport, role: "AXScrollArea", frame: sidebar,
        insideWebArea: true, webAreasArePages: true),
      sidebar)
    // Offscreen iframe collapses clip to .null.
    let offscreenIframe = CGRect(x: 0, y: -500, width: 400, height: 300)
    XCTAssertTrue(
      AccessibilityProvider.childClipRect(
        currentClip: webViewport, role: "AXWebArea", frame: offscreenIframe,
        insideWebArea: true, webAreasArePages: true
      ).isNull)
  }

  func testAdmittedVisibleFrameClipsScrollTargetsAndScopesWindowChromeGrace() {
    let webClip = CGRect(x: 0, y: 0, width: 1000, height: 700)
    // Scrolled-off link behind browser toolbar is rejected.
    let scrolledOff = CGRect(x: 100, y: 720, width: 80, height: 20)
    XCTAssertNil(
      AccessibilityProvider.admittedVisibleFrame(
        for: scrolledOff, in: webClip, subrole: nil, depth: 5,
        insideScrollOrWeb: true, isTextInput: false))

    // Partially scrolled link whose center IS inside clip gets clipped visibleFrame.
    let straddling = CGRect(x: 100, y: 685, width: 80, height: 20)
    XCTAssertEqual(
      AccessibilityProvider.admittedVisibleFrame(
        for: straddling, in: webClip, subrole: nil, depth: 5,
        insideScrollOrWeb: true, isTextInput: false),
      CGRect(x: 100, y: 685, width: 80, height: 15))

    // Partially scrolled tall text input whose center is outside clip still survives
    // when >= 12x12 remains visible.
    let tallEditor = CGRect(x: 50, y: -400, width: 600, height: 500)
    XCTAssertEqual(
      AccessibilityProvider.admittedVisibleFrame(
        for: tallEditor, in: webClip, subrole: nil, depth: 5,
        insideScrollOrWeb: true, isTextInput: true),
      CGRect(x: 50, y: 0, width: 600, height: 100))

    // Same tall input with only an 8pt sliver visible is rejected.
    let sliverEditor = CGRect(x: 50, y: -492, width: 600, height: 500)
    XCTAssertNil(
      AccessibilityProvider.admittedVisibleFrame(
        for: sliverEditor, in: webClip, subrole: nil, depth: 5,
        insideScrollOrWeb: true, isTextInput: true))

    // Window-chrome button gets +-28pt grace at depth <= 2 outside scroll/web,
    // but NOT inside a scroll area or web area.
    let closeInTitleBar = CGRect(x: 12, y: 706, width: 14, height: 14)
    XCTAssertEqual(
      AccessibilityProvider.admittedVisibleFrame(
        for: closeInTitleBar, in: webClip, subrole: "AXCloseButton", depth: 2,
        insideScrollOrWeb: false, isTextInput: false),
      closeInTitleBar)
    XCTAssertNil(
      AccessibilityProvider.admittedVisibleFrame(
        for: closeInTitleBar, in: webClip, subrole: "AXCloseButton", depth: 2,
        insideScrollOrWeb: true, isTextInput: false))
    XCTAssertNil(
      AccessibilityProvider.admittedVisibleFrame(
        for: closeInTitleBar, in: webClip, subrole: "AXCloseButton", depth: 4,
        insideScrollOrWeb: false, isTextInput: false))
  }

  func testNativeAXCellInsideAdmittedRowRequiresPressAction() {
    XCTAssertEqual(
      AccessibilityProvider.admissionDecision(
        role: "AXCell", enabled: true, insideWebArea: false, insideAdmittedRow: true,
        insideIOSContent: false, isTextInput: false, isEditableGroup: false,
        isExtensionPopupPressRole: false, isAppWebPressContainer: false),
      .pending(.pressAction))
    // Standalone native AXCell (not inside an admitted row) remains confirmed.
    XCTAssertEqual(
      AccessibilityProvider.admissionDecision(
        role: "AXCell", enabled: true, insideWebArea: false, insideAdmittedRow: false,
        insideIOSContent: false, isTextInput: false, isEditableGroup: false,
        isExtensionPopupPressRole: false, isAppWebPressContainer: false),
      .confirmed)
    // Editable AXGroup is confirmed (never demoted to pressAction).
    XCTAssertEqual(
      AccessibilityProvider.admissionDecision(
        role: "AXGroup", enabled: true, insideWebArea: true, insideAdmittedRow: false,
        insideIOSContent: false, isTextInput: true, isEditableGroup: true,
        isExtensionPopupPressRole: false, isAppWebPressContainer: true),
      .confirmed)
  }

  func testWebClickableRolesIncludeInteractiveControls() {
    for role in ["AXSlider", "AXDisclosureTriangle", "AXMenuButton", "AXIncrementor"] {
      XCTAssertTrue(AccessibilityProvider.webClickableRoles.contains(role), role)
    }
  }

  func testSelectModalSheetPrefersTopmostVisibleSheetAndFallsBackOnlyWhenUnsupported() {
    struct MockSheet: Equatable {
      let id: String
      let isSheetRole: Bool
      let visible: Bool
    }
    let hidden = MockSheet(id: "hidden", isSheetRole: true, visible: false)
    let first = MockSheet(id: "first", isSheetRole: true, visible: true)
    let nested = MockSheet(id: "nested", isSheetRole: true, visible: true)
    let group = MockSheet(id: "group", isSheetRole: false, visible: true)

    var scannedChildren = false
    let picked = AccessibilityProvider.selectModalSheet(
      sheets: [first, nested, hidden],
      directChildren: {
        scannedChildren = true
        return []
      },
      isVisibleSheet: { sheet, requireRole in
        sheet.visible && (!requireRole || sheet.isSheetRole)
      })
    XCTAssertEqual(picked, nested)
    XCTAssertFalse(scannedChildren)

    // Empty AXSheets array does NOT scan direct children.
    let none = AccessibilityProvider.selectModalSheet(
      sheets: [MockSheet](),
      directChildren: {
        scannedChildren = true
        return [first]
      },
      isVisibleSheet: { sheet, _ in sheet.visible })
    XCTAssertNil(none)
    XCTAssertFalse(scannedChildren)

    // Unsupported AXSheets (nil) falls back to direct AXSheet children.
    let fallback = AccessibilityProvider.selectModalSheet(
      sheets: nil,
      directChildren: {
        scannedChildren = true
        return [group, first]
      },
      isVisibleSheet: { sheet, requireRole in
        sheet.visible && (!requireRole || sheet.isSheetRole)
      })
    XCTAssertEqual(fallback, first)
    XCTAssertTrue(scannedChildren)
  }

  func testMultilineAnchorRectAnchorsToVisibleFirstLineOnly() {
    let union = CGRect(x: 100, y: 460, width: 400, height: 40)
    let visible = CGRect(x: 100, y: 460, width: 400, height: 40)
    let firstChar = CGRect(x: 320, y: 482, width: 9, height: 18)

    let anchor = AccessibilityProvider.multilineAnchorRect(
      frame: union, visibleFrame: visible, firstChar: firstChar)
    XCTAssertEqual(anchor, CGRect(x: 320, y: 482, width: 40, height: 18))

    // Clamped to remaining width on the right edge.
    let nearRight = CGRect(x: 485, y: 482, width: 9, height: 18)
    XCTAssertEqual(
      AccessibilityProvider.multilineAnchorRect(
        frame: union, visibleFrame: visible, firstChar: nearRight),
      CGRect(x: 485, y: 482, width: 15, height: 18))

    // Scrolled-off first line returns nil.
    let lowerOnlyVisible = CGRect(x: 100, y: 460, width: 400, height: 20)
    XCTAssertNil(
      AccessibilityProvider.multilineAnchorRect(
        frame: union, visibleFrame: lowerOnlyVisible, firstChar: firstChar))

    // Single-line link (height <= firstChar.height * 1.5) returns nil.
    let singleLine = CGRect(x: 100, y: 480, width: 120, height: 22)
    XCTAssertNil(
      AccessibilityProvider.multilineAnchorRect(
        frame: singleLine, visibleFrame: singleLine, firstChar: firstChar))
  }
}

final class OffscreenPruneTests: XCTestCase {
  private let clip = CGRect(x: 0, y: 0, width: 1000, height: 800)

  private func skips(_ frame: CGRect?, depth: Int = 3, insideWebArea: Bool = false) -> Bool {
    AccessibilityProvider.skipsOffscreenSubtree(
      frame: frame, visible: clip, depth: depth, insideWebArea: insideWebArea)
  }

  func testANativeContainerWhollyOutsideTheClipIsSkipped() {
    XCTAssertTrue(skips(CGRect(x: 0, y: -400, width: 1000, height: 300)))
    XCTAssertTrue(skips(CGRect(x: 1200, y: 0, width: 200, height: 800)))
    XCTAssertFalse(skips(CGRect(x: 0, y: -400, width: 1000, height: 401)))
    XCTAssertFalse(skips(CGRect(x: 100, y: 100, width: 50, height: 50)))
  }

  func testTheRootAndFramelessContainersAreAlwaysWalked() {
    let away = CGRect(x: 0, y: -4000, width: 1000, height: 300)
    XCTAssertFalse(skips(away, depth: 0))
    XCTAssertFalse(skips(nil))
    XCTAssertFalse(skips(CGRect(x: 0, y: -4000, width: 0, height: 300)))
  }

  /// A web container can hold a `position: fixed` control that renders on
  /// screen however far away the container's own box lies (a page footer's
  /// "Back to top" link), so no web container is ever skipped.
  func testWebContainersAreAlwaysWalkedHoweverFarOffscreen() {
    XCTAssertFalse(skips(CGRect(x: 60, y: -9_000, width: 1000, height: 109), insideWebArea: true))
    XCTAssertFalse(skips(CGRect(x: 5_000, y: 0, width: 300, height: 800), insideWebArea: true))
  }
}

final class HintPointCandidateTests: XCTestCase {
  func testThePreferredPointIsAlwaysProbedFirst() {
    let frame = CGRect(x: 100, y: 200, width: 400, height: 40)
    let preferred = CGPoint(x: 300, y: 220)
    let candidates = AccessibilityProvider.hintPointCandidates(preferred: preferred, in: frame)
    XCTAssertEqual(candidates.first, preferred)
  }

  func testAWideRowOffersEdgeProbesAwayFromItsMidpoint() {
    // The failure this covers: a list row whose centre is covered by a button
    // or a link. One probe vetoed the whole gesture and the click vanished.
    let frame = CGRect(x: 0, y: 0, width: 600, height: 40)
    let candidates = AccessibilityProvider.hintPointCandidates(
      preferred: CGPoint(x: 300, y: 20), in: frame)
    XCTAssertGreaterThan(candidates.count, 1)
    for candidate in candidates {
      XCTAssertTrue(frame.contains(candidate), "probe \(candidate) escaped \(frame)")
    }
    XCTAssertTrue(candidates.contains { $0.x < 100 }, "no probe near the leading edge")
    XCTAssertTrue(candidates.contains { $0.x > 500 }, "no probe near the trailing edge")
  }

  func testProbesStayInsideATinyTarget() {
    let frame = CGRect(x: 10, y: 10, width: 4, height: 4)
    let candidates = AccessibilityProvider.hintPointCandidates(
      preferred: CGPoint(x: 12, y: 12), in: frame)
    for candidate in candidates {
      XCTAssertTrue(frame.contains(candidate), "probe \(candidate) escaped \(frame)")
    }
  }

  func testADegeneratedFrameFallsBackToThePreferredPointAlone() {
    let preferred = CGPoint(x: 5, y: 6)
    XCTAssertEqual(
      AccessibilityProvider.hintPointCandidates(preferred: preferred, in: .zero), [preferred])
  }

  func testDuplicateProbesAreDropped() {
    let frame = CGRect(x: 0, y: 0, width: 8, height: 8)
    let candidates = AccessibilityProvider.hintPointCandidates(
      preferred: CGPoint(x: 2, y: 4), in: frame)
    for (index, candidate) in candidates.enumerated() {
      for other in candidates[(index + 1)...] {
        XCTAssertFalse(
          abs(other.x - candidate.x) < 1 && abs(other.y - candidate.y) < 1,
          "duplicate probe \(candidate)")
      }
    }
  }

  func testCandidatesIncludeVisibleCenterSecondAndClampToVisibleBounds() {
    let frame = CGRect(x: 0, y: 0, width: 400, height: 40)
    let visible = CGRect(x: 200, y: 0, width: 200, height: 40)
    // Preferred outside visible bounds is clamped into visible bounds; visible.center follows.
    let candidates = AccessibilityProvider.hintPointCandidates(
      preferred: CGPoint(x: 50, y: 20), in: frame, visible: visible)
    XCTAssertGreaterThanOrEqual(candidates.count, 2)
    XCTAssertEqual(candidates[1], CGPoint(x: 300, y: 20))
    for candidate in candidates {
      XCTAssertTrue(visible.contains(candidate), "probe \(candidate) escaped visible \(visible)")
    }
  }

  func testClassifyHitTestRejectsOpaqueNonAncestorOverlaysAsForeign() {
    // Fake AX node hierarchy covering:
    // - web link & deeply nested virtualized Slack/Electron feed controls
    // - Slack sidebar AXOutline -> ... -> AXRow/AXOutlineRow (3+ hops)
    // - opaque sticky header / banner / modal dialog / foreign button
    // - Chromium click-through AXEmptyGroup rail/portal & full-pane layout AXGroup
    let tree: [String: (role: String?, subrole: String?, parent: String?)] = [
      "app": ("AXApplication", nil, nil),
      "window": ("AXWindow", nil, "app"),
      "webArea": ("AXWebArea", nil, "window"),
      "behindGroup": ("AXGroup", nil, "webArea"),
      "targetLink": ("AXLink", nil, "behindGroup"),
      "linkText": ("AXStaticText", nil, "targetLink"),
      "stickyHeader": ("AXGroup", nil, "webArea"),
      "stickyBanner": ("AXGroup", "AXLandmarkBanner", "webArea"),
      "headerLabel": ("AXStaticText", nil, "stickyHeader"),
      "backdropImg": ("AXImage", nil, "webArea"),
      "modalDialog": ("AXGroup", "AXApplicationDialog", "webArea"),
      "foreignBtn": ("AXButton", nil, "webArea"),
      "foreignBtnText": ("AXStaticText", nil, "foreignBtn"),
      "railEmptyOverlay": ("AXGroup", "AXEmptyGroup", "webArea"),
      "fullPaneWrapper": ("AXGroup", nil, "webArea"),
      // Deeply nested virtualized feed (6 hops from target -> feedRoot, like Slack)
      "feedRoot": ("AXGroup", nil, "webArea"),
      "feedWrap1": ("AXGroup", nil, "feedRoot"),
      "feedWrap2": ("AXGroup", nil, "feedWrap1"),
      "feedWrap3": ("AXGroup", nil, "feedWrap2"),
      "feedWrap4": ("AXGroup", nil, "feedWrap3"),
      "feedWrap5": ("AXGroup", nil, "feedWrap4"),
      "feedLink": ("AXLink", nil, "feedWrap5"),
      // Sidebar outline (3 hops from treeitem -> AXOutline, like Slack channels)
      "outline": ("AXOutline", nil, "webArea"),
      "outlineWrap1": ("AXGroup", nil, "outline"),
      "outlineWrap2": ("AXGroup", nil, "outlineWrap1"),
      "channelRow": ("AXRow", "AXOutlineRow", "outlineWrap2"),
      // Native wrapper chain
      "nativeWrapper1": ("AXGroup", nil, "window"),
      "nativeWrapper2": ("AXGroup", nil, "nativeWrapper1"),
      "nativeWrapper3": ("AXGroup", nil, "nativeWrapper2"),
      "nativeBtn": ("AXButton", nil, "nativeWrapper3"),
      // AppKit NSTabView: AXTabButton child of AXTabGroup hit-tests its shadow AXSegment
      "tabGroupA": ("AXTabGroup", nil, "window"),
      "tabButtonGeneral": ("AXRadioButton", "AXTabButton", "tabGroupA"),
      "tabSegGroupA": ("AXRadioGroup", nil, "tabGroupA"),
      "tabSegmentGeneral": ("AXRadioButton", "AXSegment", "tabSegGroupA"),
      "tabGroupB": ("AXTabGroup", nil, "window"),
      "tabSegGroupB": ("AXRadioGroup", nil, "tabGroupB"),
      "tabSegmentOther": ("AXRadioButton", "AXSegment", "tabSegGroupB"),
    ]
    let fullPaneNodes: Set<String> = ["fullPaneWrapper", "modalDialog", "stickyBanner"]
    func classify(_ element: String, hit: String?, allowsDescendants: Bool = false)
      -> AccessibilityProvider.HintHitTestOutcome
    {
      AccessibilityProvider.classifyHitTest(
        element: element, hit: hit, allowsInteractiveDescendants: allowsDescendants,
        isEqual: ==,
        nodeInfo: { id in
          tree[id].map {
            AccessibilityProvider.HitTestNodeInfo(
              role: $0.role, subrole: $0.subrole, parent: $0.parent)
          }
        },
        isFullPaneContainer: { fullPaneNodes.contains($0) })
    }

    // Only IPC failure (nil) or coarse AXApplication/AXWindow hit returns .unavailable.
    XCTAssertEqual(classify("targetLink", hit: nil), .unavailable)
    XCTAssertEqual(classify("targetLink", hit: "app"), .unavailable)
    XCTAssertEqual(classify("targetLink", hit: "window"), .unavailable)

    // Direct match and child static text descendant return .matches.
    XCTAssertEqual(classify("targetLink", hit: "targetLink"), .matches)
    XCTAssertEqual(classify("targetLink", hit: "linkText"), .matches)

    // Opaque non-ancestor overlays (compact sticky header AXGroup, AXLandmarkBanner,
    // AXStaticText, AXImage, modal AXApplicationDialog, foreign AXButton/text,
    // AXWebArea backdrop) MUST return .foreign, never fail-open .unavailable.
    XCTAssertEqual(classify("targetLink", hit: "stickyHeader"), .foreign)
    XCTAssertEqual(classify("targetLink", hit: "stickyBanner"), .foreign)
    XCTAssertEqual(classify("targetLink", hit: "headerLabel"), .foreign)
    XCTAssertEqual(classify("targetLink", hit: "backdropImg"), .foreign)
    XCTAssertEqual(classify("targetLink", hit: "modalDialog"), .foreign)
    XCTAssertEqual(classify("targetLink", hit: "foreignBtn"), .foreign)
    XCTAssertEqual(classify("targetLink", hit: "foreignBtnText"), .foreign)
    XCTAssertEqual(classify("targetLink", hit: "webArea"), .foreign)

    // Deep non-interactive ancestor containers (virtualized Slack feed AXGroup at hop 6,
    // Slack sidebar AXOutline at hop 3, native wrappers at hop 3) match instead of dropping hints.
    XCTAssertEqual(classify("nativeBtn", hit: "nativeWrapper3"), .matches)
    XCTAssertEqual(classify("nativeBtn", hit: "nativeWrapper2"), .matches)
    XCTAssertEqual(classify("nativeBtn", hit: "nativeWrapper1"), .matches)
    XCTAssertEqual(classify("feedLink", hit: "feedRoot"), .matches)
    XCTAssertEqual(classify("channelRow", hit: "outline"), .matches)

    // Chromium/Electron pointer-events:none layers (`AXGroup/AXEmptyGroup` and full-pane
    // non-modal generic `AXGroup`) cannot prove occlusion and fail open as `.unavailable`.
    XCTAssertEqual(classify("targetLink", hit: "railEmptyOverlay"), .unavailable)
    XCTAssertEqual(classify("targetLink", hit: "fullPaneWrapper"), .unavailable)

    // AppKit NSTabView shadow segmented-control peer under the same AXTabGroup matches;
    // a segment from a different AXTabGroup stays `.foreign`.
    XCTAssertEqual(classify("tabButtonGeneral", hit: "tabSegmentGeneral"), .matches)
    XCTAssertEqual(classify("tabButtonGeneral", hit: "tabSegmentOther"), .foreign)
  }

  func testAdmissionDecisionCoversAriaTreeitemsAndListboxOptionsWithoutAXPress() {
    // ARIA role="treeitem" (`AXRow/AXOutlineRow`) is confirmed immediately without
    // requiring `AXPress`, covering React root-delegated Slack channels in browsers & Electron.
    XCTAssertEqual(
      AccessibilityProvider.admissionDecision(
        role: "AXRow", subrole: "AXOutlineRow", enabled: true, insideWebArea: true,
        insideAdmittedRow: false, insideIOSContent: false, isTextInput: false,
        isEditableGroup: false, isExtensionPopupPressRole: false,
        isAppWebPressContainer: false),
      .confirmed)

    // Plain web table `AXRow` without `AXOutlineRow` still requires `AXPress`.
    XCTAssertEqual(
      AccessibilityProvider.admissionDecision(
        role: "AXRow", subrole: nil, enabled: true, insideWebArea: true,
        insideAdmittedRow: false, insideIOSContent: false, isTextInput: false,
        isEditableGroup: false, isExtensionPopupPressRole: false,
        isAppWebPressContainer: false),
      .pending(.pressAction))

    // ARIA role="option" exposed by Chromium as `AXStaticText` inside `AXList` is confirmed.
    XCTAssertEqual(
      AccessibilityProvider.admissionDecision(
        role: "AXStaticText", subrole: nil, enabled: true, insideWebArea: true,
        insideAdmittedRow: false, insideIOSContent: false, isTextInput: false,
        isEditableGroup: false, isExtensionPopupPressRole: false,
        isAppWebPressContainer: false, isListboxOption: true),
      .confirmed)

    // Semantic ARIA menu roles live in `webClickableRoles` while `AXOption` stays
    // scoped to `role="listbox"` children or extension popups (`ProviderReadinessTests`).
    XCTAssertTrue(AccessibilityProvider.webClickableRoles.contains("AXMenuItemCheckBox"))
    XCTAssertTrue(AccessibilityProvider.webClickableRoles.contains("AXMenuItemRadio"))
    XCTAssertEqual(
      AccessibilityProvider.admissionDecision(
        role: "AXOption", subrole: nil, enabled: true, insideWebArea: true,
        insideAdmittedRow: false, insideIOSContent: false, isTextInput: false,
        isEditableGroup: false, isExtensionPopupPressRole: false,
        isAppWebPressContainer: false, isListboxOption: true),
      .confirmed)

    // ARIA role="listbox" uses `AXList` with nil/empty (Chromium) or `AXUnknown` (Gecko),
    // while `<ul>`/`<ol>` use `AXContentList` and `<dl>` uses `AXDescriptionList`.
    XCTAssertTrue(AccessibilityProvider.isListboxContainer(role: "AXList", subrole: nil))
    XCTAssertTrue(AccessibilityProvider.isListboxContainer(role: "AXList", subrole: ""))
    XCTAssertTrue(AccessibilityProvider.isListboxContainer(role: "AXList", subrole: "AXUnknown"))
    XCTAssertFalse(
      AccessibilityProvider.isListboxContainer(role: "AXList", subrole: "AXContentList"))
    XCTAssertFalse(
      AccessibilityProvider.isListboxContainer(role: "AXList", subrole: "AXDescriptionList"))
    XCTAssertFalse(AccessibilityProvider.isListboxContainer(role: "AXGroup", subrole: nil))
  }

  func testStageAModalAndPopoverOverlaySelection() {
    let dialogRect = CGRect(x: 200, y: 150, width: 400, height: 300)
    let tinyRect = CGRect(x: 200, y: 150, width: 30, height: 20)

    // Native Stage A: AXPopover and AXModal == true qualify; hidden / tiny / non-modal do not.
    XCTAssertTrue(
      AccessibilityProvider.isQualifyingNativeOverlay(
        role: "AXPopover", subrole: nil, isModal: false, hidden: false, frame: dialogRect,
        acceptAnySheet: false, includeSheets: false))
    XCTAssertTrue(
      AccessibilityProvider.isQualifyingNativeOverlay(
        role: "AXGroup", subrole: "AXDialog", isModal: true, hidden: false, frame: dialogRect,
        acceptAnySheet: false, includeSheets: false))
    XCTAssertFalse(
      AccessibilityProvider.isQualifyingNativeOverlay(
        role: "AXPopover", subrole: nil, isModal: false, hidden: true, frame: dialogRect,
        acceptAnySheet: false, includeSheets: false))
    XCTAssertFalse(
      AccessibilityProvider.isQualifyingNativeOverlay(
        role: "AXGroup", subrole: nil, isModal: false, hidden: false, frame: dialogRect,
        acceptAnySheet: false, includeSheets: false))
    XCTAssertFalse(
      AccessibilityProvider.isQualifyingNativeOverlay(
        role: "AXPopover", subrole: nil, isModal: false, hidden: false, frame: tinyRect,
        acceptAnySheet: false, includeSheets: false))

    // selectModalOverlay prefers visible AXSheets, else picks topmost qualifying child overlay.
    let pickedPopover = AccessibilityProvider.selectModalOverlay(
      sheets: [String](),
      directChildren: { ["toolbar", "popover-1", "popover-2"] },
      isVisibleSheet: { _ in false },
      isVisibleChildOverlay: { id, _ in id.hasPrefix("popover-") })
    XCTAssertEqual(pickedPopover, "popover-2")

    // Web Stage A: visible AXApplicationDialog / AXApplicationAlertDialog with AXModal == true.
    let viewport = CGRect(x: 0, y: 0, width: 1200, height: 800)
    XCTAssertTrue(
      AccessibilityProvider.isQualifyingWebModal(
        subrole: "AXApplicationDialog", isModal: true, hidden: false, frame: dialogRect,
        clipRect: viewport))
    XCTAssertTrue(
      AccessibilityProvider.isQualifyingWebModal(
        subrole: "AXApplicationAlertDialog", isModal: true, hidden: false, frame: dialogRect,
        clipRect: viewport))
    XCTAssertFalse(
      AccessibilityProvider.isQualifyingWebModal(
        subrole: "AXApplicationDialog", isModal: false, hidden: false, frame: dialogRect,
        clipRect: viewport))
    XCTAssertFalse(
      AccessibilityProvider.isQualifyingWebModal(
        subrole: "AXApplicationDialog", isModal: true, hidden: false, frame: tinyRect,
        clipRect: viewport))
    XCTAssertFalse(
      AccessibilityProvider.isQualifyingWebModal(
        subrole: "AXApplicationDialog", isModal: true, hidden: false,
        frame: CGRect(x: -500, y: 100, width: 400, height: 300), clipRect: viewport))

    // Topmost web modal wins in DOM paint order (last element is topmost).
    XCTAssertEqual(
      AccessibilityProvider.selectTopmostWebModal(
        candidates: ["modal-bottom", "modal-top"],
        qualifies: { _ in true }),
      "modal-top")
  }

  func testStageBPreDisplayHitTestFilteringAndFailOpenCalibration() {
    let display = AppContext.Display(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
    // Off-display FirefoxHarness window skips pre-display hit-testing.
    XCTAssertFalse(
      AccessibilityProvider.shouldRunPreDisplayHitTest(
        frontWindowFrame: CGRect(x: -9999, y: -9999, width: 1200, height: 800),
        displays: [display]))
    // Empty displays skips pre-display hit-testing.
    XCTAssertFalse(
      AccessibilityProvider.shouldRunPreDisplayHitTest(
        frontWindowFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
        displays: []))
    // On-display window enables pre-display hit-testing.
    XCTAssertTrue(
      AccessibilityProvider.shouldRunPreDisplayHitTest(
        frontWindowFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
        displays: [display]))

    // Sticky-header scenario: first 3 items are covered (.foreign) while later items match.
    // Spread calibration probes first, middle, last -> sees matches -> filters out the 3 covered items!
    let outcomes: [String: AccessibilityProvider.HintHitTestOutcome] = [
      "covered-0": .foreign, "covered-1": .foreign, "covered-2": .foreign,
      "ok-3": .matches, "ok-4": .unavailable, "ok-5": .matches,
    ]
    let items = ["covered-0", "covered-1", "covered-2", "ok-3", "ok-4", "ok-5"]
    let filtered = AccessibilityProvider.filterByPreDisplayHitTest(items: items) {
      outcomes[$0] ?? .foreign
    }
    XCTAssertEqual(filtered, ["ok-3", "ok-4", "ok-5"])

    // Broken AX app: first >= 3 spread probes yield 0 .matches -> calibrates fail-open
    // and preserves all candidates so the app is never wiped out.
    let brokenFiltered = AccessibilityProvider.filterByPreDisplayHitTest(items: items) { _ in
      .foreign
    }
    XCTAssertEqual(brokenFiltered, items)
  }

  func testHasTextInputAncestorRestoresInsideTextInputGuard() {
    let nodes: [String: (role: String?, parent: String?, editable: Bool)] = [
      "web": ("AXWebArea", nil, false),
      "editor": ("AXTextArea", "web", true),
      "editableDiv": ("AXGroup", "web", true),
      "innerPara": ("AXGroup", "editor", true),
      "innerSpan": ("AXGroup", "editableDiv", true),
      "normalContainer": ("AXGroup", "web", false),
      "standaloneEditable": ("AXGroup", "normalContainer", true),
    ]
    XCTAssertTrue(AccessibilityProvider.hasTextInputAncestor(of: "innerPara") { nodes[$0] })
    XCTAssertTrue(AccessibilityProvider.hasTextInputAncestor(of: "innerSpan") { nodes[$0] })
    XCTAssertFalse(
      AccessibilityProvider.hasTextInputAncestor(of: "standaloneEditable") { nodes[$0] })
  }

  func testTerminalAXLinkExtractorRecognizesURLsLoopbackGitAndUnixPaths() {
    let text = """
      Visit https://example.com/docs_(v2). and http://[::1]:8080/health?ok=1,
      or localhost:3000/api and 127.0.0.1:9000/metrics and [::1]:5173/app!
      Open file:///Users/ab/notes.md or clone git@github.com:aymericbeaumet/flash.git;
      Edit ~/Documents/todo.md, ./Scripts/check-guardrails.sh, ../README.md,
      /usr/local/bin/rg, and Sources/FlashCore/TargetFinalizer.swift:142:8.
      Ignore prose and/or dates 12/31 or bare /.
      """
    let matches = TerminalAXLinkExtractor.extractMatches(from: text)
    let urls = matches.map(\.url)

    XCTAssertTrue(
      urls.contains("https://example.com/docs_(v2)"),
      "balanced parens + trailing dot stripped: \(urls)")
    XCTAssertTrue(urls.contains("http://[::1]:8080/health?ok=1"), "\(urls)")
    XCTAssertTrue(urls.contains("http://localhost:3000/api"), "\(urls)")
    XCTAssertTrue(urls.contains("http://127.0.0.1:9000/metrics"), "\(urls)")
    XCTAssertTrue(urls.contains("http://[::1]:5173/app"), "\(urls)")
    XCTAssertTrue(urls.contains("file:///Users/ab/notes.md"), "\(urls)")
    XCTAssertTrue(urls.contains("git@github.com:aymericbeaumet/flash.git"), "\(urls)")
    XCTAssertTrue(urls.contains("~/Documents/todo.md"), "\(urls)")
    XCTAssertTrue(urls.contains("./Scripts/check-guardrails.sh"), "\(urls)")
    XCTAssertTrue(urls.contains("../README.md"), "\(urls)")
    XCTAssertTrue(urls.contains("/usr/local/bin/rg"), "\(urls)")
    XCTAssertTrue(urls.contains("Sources/FlashCore/TargetFinalizer.swift:142:8"), "\(urls)")

    // Prose and dates must not match.
    XCTAssertFalse(urls.contains(where: { $0.contains("and/or") }), "\(urls)")
    XCTAssertFalse(urls.contains(where: { $0.contains("12/31") }), "\(urls)")

    // Ensure no overlapping ranges (URL subpaths are not double-emitted as Unix paths).
    for i in 0..<matches.count {
      for j in (i + 1)..<matches.count {
        XCTAssertEqual(
          NSIntersectionRange(matches[i].range, matches[j].range).length, 0,
          "overlapping matches: \(matches[i]) vs \(matches[j])")
      }
    }
  }
}

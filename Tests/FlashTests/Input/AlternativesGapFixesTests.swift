import AppKit
import FlashCore
import XCTest

@testable import flash

/// Regression suite covering empirical alternative-gap improvements across Vim
/// editing, floating window slots/undo, window switcher filters/actions, URL
/// ergonomics, pointer/typing verbs, multi-command chaining + which-key labels,
/// clipboard capture filters/controls, and status bar display index selection.
final class AlternativesGapFixesTests: XCTestCase {
  // MARK: - Vim polish (`it`/`at`, `gJ`, `ctrl+a`/`ctrl+x`, menu FocusRegion)

  func testTagTextObjectsSelectInnerAndAroundNestedHTML() throws {
    let buffer = TextBuffer("<div class=\"a>b\"><span id='x'>hello</span></div>")
    let innerOffset = try XCTUnwrap(
      buffer.string.range(of: "ell")?.lowerBound.utf16Offset(in: buffer.string))

    let innerSpan = try XCTUnwrap(
      TextObjectEngine.range(
        of: TextObject(kind: .tag, around: false), around: innerOffset, in: buffer))
    XCTAssertEqual(
      TextEditEngine.substring(
        TextSelection.charwise(anchor: innerSpan.anchor, cursor: innerSpan.cursor, in: buffer),
        in: buffer),
      "hello")

    let aroundSpan = try XCTUnwrap(
      TextObjectEngine.range(
        of: TextObject(kind: .tag, around: true), around: innerOffset, in: buffer))
    XCTAssertEqual(
      TextEditEngine.substring(
        TextSelection.charwise(anchor: aroundSpan.anchor, cursor: aroundSpan.cursor, in: buffer),
        in: buffer),
      "<span id='x'>hello</span>")

    let outerInner = try XCTUnwrap(
      TextObjectEngine.range(
        of: TextObject(kind: .tag, around: false), around: innerOffset, count: 2, in: buffer))
    XCTAssertEqual(
      TextEditEngine.substring(
        TextSelection.charwise(anchor: outerInner.anchor, cursor: outerInner.cursor, in: buffer),
        in: buffer),
      "<span id='x'>hello</span>")

    let empty = TextBuffer("<div></div>")
    XCTAssertNil(
      TextObjectEngine.range(of: TextObject(kind: .tag, around: false), around: 2, in: empty))
    let aroundEmpty = try XCTUnwrap(
      TextObjectEngine.range(of: TextObject(kind: .tag, around: true), around: 2, in: empty))
    XCTAssertEqual(
      TextEditEngine.substring(
        TextSelection.charwise(anchor: aroundEmpty.anchor, cursor: aroundEmpty.cursor, in: empty),
        in: empty),
      "<div></div>")

    // Void tags and comments inside an element do not break enclosing matching.
    let withVoid = TextBuffer("<p>a<!-- </p> --><br>b</p>")
    let insideP = try XCTUnwrap(
      TextObjectEngine.range(of: TextObject(kind: .tag, around: false), around: 3, in: withVoid))
    XCTAssertEqual(
      TextEditEngine.substring(
        TextSelection.charwise(anchor: insideP.anchor, cursor: insideP.cursor, in: withVoid),
        in: withVoid),
      "a<!-- </p> --><br>b")
  }

  func testRawJoinLinesAndAdjustNumber() throws {
    let buffer = TextBuffer("foo\n  bar\n\tbaz")
    let raw = try XCTUnwrap(
      TextEditEngine.joinLines(from: 0, count: 2, insertSpace: false, in: buffer))
    XCTAssertEqual(raw.replacement, "foo  bar")
    let spaced = try XCTUnwrap(
      TextEditEngine.joinLines(from: 0, count: 2, insertSpace: true, in: buffer))
    XCTAssertEqual(spaced.replacement, "foo bar")

    // `ctrl+a` / `ctrl+x`: forward scan, negative numbers, zero-padding.
    let line = TextBuffer("port: 007 and -2")
    let inc = try XCTUnwrap(TextEditEngine.adjustNumber(delta: 1, from: 0, in: line))
    XCTAssertEqual(TextEditEngine.substring(inc.range, in: line), "007")
    XCTAssertEqual(inc.replacement, "008")

    let negOffset = try XCTUnwrap(
      line.string.range(of: "-2")?.lowerBound.utf16Offset(in: line.string))
    let dec = try XCTUnwrap(TextEditEngine.adjustNumber(delta: -3, from: negOffset, in: line))
    XCTAssertEqual(dec.replacement, "-5")
    let zero = try XCTUnwrap(TextEditEngine.adjustNumber(delta: 2, from: negOffset, in: line))
    XCTAssertEqual(zero.replacement, "0")

    XCTAssertNil(TextEditEngine.adjustNumber(delta: 1, from: 0, in: TextBuffer("no digits here")))
  }

  func testMenuAndPopupRolesClassifyAsCollection() {
    let other = FocusedText(kind: .uneditable)
    XCTAssertEqual(FocusRegion.classify(text: other, roles: [("AXMenu", nil)]), .collection)
    XCTAssertEqual(FocusRegion.classify(text: other, roles: [("AXMenuItem", nil)]), .collection)
  }

  // MARK: - Window thirds, center, partial %, undo

  func testWindowThirdsCenterAndPartialFramePlan() throws {
    let usable = CGRect(x: 0, y: 0, width: 1200, height: 900)
    let screen = WindowScreenLayout(id: 1, frame: usable, usableFrame: usable)
    XCTAssertEqual(
      WindowMover.rectFor(position: .leftThird, in: usable),
      CGRect(x: 0, y: 0, width: 400, height: 900))
    XCTAssertEqual(
      WindowMover.rectFor(position: .centerThird, in: usable),
      CGRect(x: 400, y: 0, width: 400, height: 900))
    XCTAssertEqual(
      WindowMover.rectFor(position: .rightThird, in: usable),
      CGRect(x: 800, y: 0, width: 400, height: 900))
    XCTAssertEqual(
      WindowMover.rectFor(position: .leftTwoThirds, in: usable),
      CGRect(x: 0, y: 0, width: 800, height: 900))
    XCTAssertEqual(
      WindowMover.rectFor(position: .rightTwoThirds, in: usable),
      CGRect(x: 400, y: 0, width: 800, height: 900))

    let current = CGRect(x: 50, y: 100, width: 600, height: 400)
    let centerPlan = try XCTUnwrap(
      WindowMover.framePlan(
        currentFrame: current, from: screen, to: screen,
        currentLayout: nil, requestedLayout: .position(.center), screenChanged: false))
    XCTAssertEqual(centerPlan.frame, CGRect(x: 300, y: 250, width: 600, height: 400))
    XCTAssertNil(centerPlan.layout)

    // Partial percentage updates width while preserving y/height and clamping x inside screen.
    let partial = PartialProportionalWindowFrame(
      xPercent: nil, yPercent: nil, widthPercent: 50, heightPercent: nil)
    let partialPlan = try XCTUnwrap(
      WindowMover.framePlan(
        currentFrame: CGRect(x: 900, y: 0, width: 300, height: 450),
        from: screen, to: screen, currentLayout: nil, requestedLayout: nil,
        requestedPartial: partial, screenChanged: false))
    XCTAssertEqual(partialPlan.frame, CGRect(x: 600, y: 0, width: 600, height: 450))
    XCTAssertEqual(URLEventHandler.parse(words: ["window", "undo"]), .windowUndo)
  }

  // MARK: - Window switcher filter/sort & row actions

  func testWindowSwitcherFilterSortAndRowActions() {
    let w1 = WindowSwitcherWindow(
      id: 1, pid: 10, title: "Zebra", minimized: false, onActiveSpace: true)
    let w2 = WindowSwitcherWindow(
      id: 2, pid: 20, title: "Alpha", minimized: false, onActiveSpace: true)
    let w3 = WindowSwitcherWindow(
      id: 3, pid: 10, title: "Middle", minimized: false, onActiveSpace: true)
    let frames: [Int: CGRect] = [
      1: CGRect(x: 10, y: 10, width: 200, height: 200),
      2: CGRect(x: 2000, y: 10, width: 200, height: 200),
      3: CGRect(x: 100, y: 10, width: 200, height: 200),
    ]
    let apps: [pid_t: String] = [10: "Safari", 20: "Alacritty"]

    let appFiltered = WindowSwitcherPlanner.filterAndSort(
      rows: [w1, w2, w3], request: .init(app: .current), currentPID: 10, screenFrame: nil,
      frameOf: { frames[$0] }, appNameOf: { apps[$0] ?? "" })
    XCTAssertEqual(appFiltered.map(\.id), [1, 3])

    let screenFiltered = WindowSwitcherPlanner.filterAndSort(
      rows: [w1, w2, w3], request: .init(screen: .current), currentPID: 10,
      screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
      frameOf: { frames[$0] }, appNameOf: { apps[$0] ?? "" })
    XCTAssertEqual(screenFiltered.map(\.id), [1, 3])

    let byTitle = WindowSwitcherPlanner.filterAndSort(
      rows: [w1, w2, w3], request: .init(sort: .title), currentPID: nil, screenFrame: nil,
      frameOf: { frames[$0] }, appNameOf: { apps[$0] ?? "" })
    XCTAssertEqual(byTitle.map(\.id), [2, 3, 1])

    let byApp = WindowSwitcherPlanner.filterAndSort(
      rows: [w1, w2, w3], request: .init(sort: .app), currentPID: nil, screenFrame: nil,
      frameOf: { frames[$0] }, appNameOf: { apps[$0] ?? "" })
    XCTAssertEqual(byApp.map(\.id), [2, 3, 1])

    XCTAssertEqual(
      WindowSwitcherInterpreter.command(keyCode: 13, typed: "w", modifierFlags: .command),
      .rowAction(.close))
    XCTAssertEqual(
      WindowSwitcherInterpreter.command(keyCode: 12, typed: "q", modifierFlags: .command),
      .rowAction(.quit))
    XCTAssertEqual(
      WindowSwitcherInterpreter.command(keyCode: 46, typed: "m", modifierFlags: .command),
      .rowAction(.minimize))
    XCTAssertEqual(
      WindowSwitcherInterpreter.command(keyCode: 4, typed: "h", modifierFlags: .command),
      .rowAction(.hide))
  }

  // MARK: - URL formatting and navigation

  func testURLNavigationFormattingAndAscent() {
    XCTAssertEqual(
      URLNavigation.formatCopy(
        url: "https://example.com/a", title: "Docs [v2]", format: .markdown),
      "[Docs \\[v2\\]](https://example.com/a)")
    XCTAssertEqual(
      URLNavigation.formatCopy(url: "https://example.com/a", title: "  Home  ", format: .title),
      "Home")
    XCTAssertEqual(
      URLNavigation.parentURL(of: "https://example.com/a/b/c?x=1#top"),
      "https://example.com/a/b")
    XCTAssertEqual(
      URLNavigation.parentURL(of: "https://example.com/a/"),
      "https://example.com/")
    XCTAssertEqual(
      URLNavigation.parentURL(of: "https://example.com/?q=1"),
      "https://example.com/")
    XCTAssertNil(URLNavigation.parentURL(of: "https://example.com/"))
    XCTAssertEqual(
      URLNavigation.rootURL(of: "https://example.com:8443/a/b?x=1"),
      "https://example.com:8443/")
  }

  // MARK: - Multi-command chaining & custom which-key label

  func testMultiCommandChainingAndWhichKeyLabel() throws {
    let config = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "<leader>z" = { commands = [["flash", "window", "move", "--position=centered"], ["flash", "alert", "show", "--message=done"]], label = "Zen window" }
      """)
    XCTAssertEqual(config.loadingDiagnostics.map(\.message), [])
    let leader = try XCTUnwrap(config.mode.resolvedLeaderAtom)
    let expectedKey = NormalModeInterpreter.appendKeyAtom(leader, "z")
    let mapping = try XCTUnwrap(config.mode.normal.first { $0.key == expectedKey })
    XCTAssertEqual(mapping.label, "Zen window")
    if case .sequence(let steps) = mapping.action {
      XCTAssertEqual(steps.count, 2)
    } else {
      XCTFail("expected sequence action, got \(mapping.action)")
    }
    let entries = WhichKey.entries(after: leader, in: config.mode.compiledNormal)
    XCTAssertEqual(entries.first(where: { $0.key == "z" })?.title, "Zen window")

    // Rejects both `command` and `commands`, empty `commands`, and empty `label`.
    let bad = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "<leader>a" = { command = ["flash", "tab", "next"], commands = [["flash", "tab", "next"]] }
      "<leader>b" = { commands = [] }
      "<leader>c" = { command = ["flash", "tab", "next"], label = "   " }
      """)
    XCTAssertEqual(bad.loadingDiagnostics.count, 3)
  }

  // MARK: - Clipboard capture filter & pause/skip_next

  func testClipboardCaptureFilterAndMonitorControls() {
    let filter = ClipboardCaptureFilter(
      ignoredApps: ["com.1password.1password"],
      ignoredTypes: ["com.example.secret"],
      ignoreRegexPattern: "^sk-[a-z0-9]+$",
      ignoreUniversalClipboard: true)
    XCTAssertFalse(filter.allowsApp("com.1password.1password"))
    XCTAssertTrue(filter.allowsApp("com.apple.Safari"))
    XCTAssertFalse(filter.allowsTypes(["public.utf8-plain-text", "com.apple.is-remote-clipboard"]))
    XCTAssertFalse(filter.allowsTypes(["com.example.secret"]))
    XCTAssertTrue(filter.allowsTypes(["public.utf8-plain-text"]))
    let secret = ClipboardCapture.Item(
      kind: .text, text: "sk-abc123", html: nil, image: nil, mime: nil, files: [], sha256: nil)
    let normal = ClipboardCapture.Item(
      kind: .text, text: "hello world", html: nil, image: nil, mime: nil, files: [], sha256: nil)
    XCTAssertFalse(filter.allowsItem(secret))
    XCTAssertTrue(filter.allowsItem(normal))

    let pb = NSPasteboard.withUniqueName()
    var recorded: [String] = []
    let monitor = ClipboardMonitor(
      pasteboard: pb, filter: filter, frontmostBundleID: { "com.apple.TextEdit" },
      onChange: { recorded.append($0.text) })

    monitor.setPaused(true)
    pb.clearContents()
    pb.setString("while-paused", forType: .string)
    monitor.pollNow()
    monitor.setPaused(false)
    monitor.pollNow()
    XCTAssertEqual(recorded, [], "copies made while paused must not backfill on resume")

    monitor.skipNext()
    pb.clearContents()
    pb.setString("skip-me", forType: .string)
    monitor.pollNow()
    pb.clearContents()
    pb.setString("keep-me", forType: .string)
    monitor.pollNow()
    XCTAssertEqual(recorded, ["keep-me"])
  }

  // MARK: - Status bar display index parity

  func testStatusBarMonitorAcceptsDisplayIndexAndReservesOnlyThatScreen() {
    let cfg = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      monitor = 2
      """)
    XCTAssertEqual(cfg.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(cfg.statusBar.monitor, .index(2))

    let invalid = ConfigLoader.parse(
      """
      [statusbar]
      monitor = 0
      """)
    XCTAssertEqual(invalid.loadingDiagnostics.count, 1)

    let left = (
      id: CGDirectDisplayID(1),
      frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
      visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
    )
    let right = (
      id: CGDirectDisplayID(2),
      frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
      visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1080)
    )
    let snapshot = OverlayPanel.ScreenSnapshot(
      screens: [
        (scale: 2, frame: left.frame, visibleFrame: left.visibleFrame, notch: nil),
        (scale: 2, frame: right.frame, visibleFrame: right.visibleFrame, notch: nil),
      ],
      unionFrame: left.frame.union(right.frame),
      mainFrame: left.frame,
      mainScale: 2,
      mainVisibleFrame: left.visibleFrame,
      nativeStatusBarFallbackHeight: 28,
      nativeMenuBarHeights: [
        (screenFrame: left.frame, height: 28),
        (screenFrame: right.frame, height: 28),
      ])
    let layouts = WindowMover.screenLayouts(
      screens: [right, left], snapshot: snapshot,
      statusBarReservesSpace: true, statusBarMonitor: .index(2))
    let byID = Dictionary(uniqueKeysWithValues: layouts.map { ($0.id, $0) })
    XCTAssertEqual(byID[1]?.usableFrame.height, 900)
    XCTAssertEqual(byID[2]?.usableFrame.height, 1080 - 28)

    // When display 2 is disconnected, falls back to primary.
    let single = WindowMover.screenLayouts(
      screens: [left], snapshot: snapshot,
      statusBarReservesSpace: true, statusBarMonitor: .index(2))
    XCTAssertEqual(single.first?.usableFrame.height, 900 - 28)
  }

  // MARK: - Pointer/typing & searchText role matching

  func testPointerMoveWindowGridKeyTypeAndRoleSearchText() {
    XCTAssertEqual(
      URLEventHandler.parse(words: ["mouse", "move", "--x=120", "--y=-40"]),
      .mouseMove(x: 120, y: -40))
    XCTAssertEqual(
      URLEventHandler.parse(words: ["mouse", "grid", "--window"]),
      .mouseGrid(MouseGridRequest(.click(.leftClick, modifiers: []), windowScoped: true)))
    XCTAssertEqual(
      URLEventHandler.parse(words: ["key", "type", "--text=hello world"]),
      .typeText("hello world"))
    XCTAssertNil(URLEventHandler.parse(words: ["key", "type", "--text="]))

    let target = JumpTarget(
      id: "btn-1", frame: CGRect(x: 0, y: 0, width: 40, height: 20), role: "AXCheckBox",
      accessibilityLabel: "Remember me", providerID: "accessibility")
    let hint = AssignedHint(target: target, label: "A")
    let text = HintSearchInterpreter.searchText(hint)
    XCTAssertTrue(text.contains("checkbox"))
    XCTAssertTrue(text.contains("axcheckbox"))
    XCTAssertTrue(text.contains("remember me"))
  }
}

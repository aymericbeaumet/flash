import FlashCore
import XCTest

@testable import flash

final class DragSynthesisTests: XCTestCase {
  func testDragWaypointsEndExactlyOnDestination() {
    let from = CGPoint(x: 100, y: 100)
    let to = CGPoint(x: 900, y: 500)
    let waypoints = ActionDispatcher.dragWaypoints(from: from, to: to)
    XCTAssertEqual(waypoints.last, to)
    XCTAssertFalse(waypoints.contains(from))
  }

  func testDragWaypointsScaleWithDistanceWithinBounds() {
    // Short drags still produce a movement stream apps can recognise…
    let short = ActionDispatcher.dragWaypoints(
      from: CGPoint(x: 0, y: 0), to: CGPoint(x: 10, y: 0))
    XCTAssertEqual(short.count, 2)
    // …and long ones are clamped so the gesture stays brief.
    let long = ActionDispatcher.dragWaypoints(
      from: CGPoint(x: 0, y: 0), to: CGPoint(x: 4000, y: 3000))
    XCTAssertEqual(long.count, 16)
    // Mid-length drags land ~one waypoint per 40pt.
    let mid = ActionDispatcher.dragWaypoints(
      from: CGPoint(x: 0, y: 0), to: CGPoint(x: 400, y: 0))
    XCTAssertEqual(mid.count, 10)
  }

  func testDragWaypointsProgressMonotonically() {
    let from = CGPoint(x: 50, y: 400)
    let to = CGPoint(x: 650, y: 40)
    let waypoints = ActionDispatcher.dragWaypoints(from: from, to: to)
    var previousDistance: CGFloat = 0
    for point in waypoints {
      let dx = point.x - from.x
      let dy = point.y - from.y
      let distance = (dx * dx + dy * dy).squareRoot()
      XCTAssertGreaterThan(distance, previousDistance)
      previousDistance = distance
    }
  }

  func testDragMouseCommandArgTokensRoundTrip() {
    XCTAssertEqual(MouseCommand.drag(modifiers: []).argTokens, ["--drag"])
    XCTAssertEqual(
      MouseCommand.drag(modifiers: .option).argTokens, ["--drag", "--modifiers=alt"])
    XCTAssertEqual(MouseCommand.select(modifiers: []).argTokens, ["--select"])
    XCTAssertEqual(
      MouseCommand.multi(.doubleClick, modifiers: []).argTokens, ["--multi", "--double"])
  }

  /// A grid drag picks its grab point, restarts on the whole screen for the
  /// drop point, and Backspace with nothing left to undo returns to the step
  /// the grab point was chosen from.
  func testGridDragAnchorRestartsAndBackspaceRestoresTheSourceStep() {
    let root = CGRect(x: 0, y: 0, width: 1500, height: 1000)
    let shape = MouseGrid.Shape.keyboard(Alphabet.gridKeys(layoutName: "qwerty"))
    var source = MouseGrid.Navigation(root: root, screenIndex: 1)
    source.drill(into: MouseGrid.cellFrames(of: root, shape: shape)[6])
    var session = HintSession()
    session.command = .drag(modifiers: [])
    session.surface = .grid
    session.grid = source

    session.anchorGrid(at: CGPoint(x: 400, y: 600))
    XCTAssertEqual(session.anchor?.point, CGPoint(x: 400, y: 600))
    XCTAssertEqual(session.anchor?.grid, source)
    XCTAssertEqual(session.grid, source.restarted, "the drop point starts from the whole screen")

    // Destination-phase steps undo first…
    session.grid?.drill(into: MouseGrid.cellFrames(of: root, shape: shape)[0])
    XCTAssertTrue(session.gridBack())
    XCTAssertNotNil(session.anchor)
    XCTAssertEqual(session.grid, source.restarted)
    // …then the anchor itself.
    XCTAssertTrue(session.gridBack())
    XCTAssertNil(session.anchor)
    XCTAssertEqual(session.grid, source)
    XCTAssertTrue(session.gridBack())
    XCTAssertEqual(session.grid?.current.depth, 0)
    XCTAssertFalse(session.gridBack(), "nothing left to undo")
  }

  func testGridSessionRoutesKeysToTheGridWhileTypingLabels() {
    let shape = MouseGrid.Shape.keyboard(Alphabet.gridKeys(layoutName: "colemak"))
    var session = HintSession()
    session.surface = .grid
    session.gridShape = shape
    XCTAssertEqual(session.keyRoute, .grid(shape, cursorFollows: false))
    session.gridCursorFollows = true
    XCTAssertEqual(session.keyRoute, .grid(shape, cursorFollows: true))
    session.phase = .labels(anchor: .init(point: .zero, hint: nil))
    XCTAssertEqual(session.keyRoute, .grid(shape, cursorFollows: true))
    session.surface = .targets
    XCTAssertEqual(session.keyRoute, .labels)
  }

  func testPointerModeInterpreterKeymap() {
    func cmd(
      _ keyCode: UInt16, _ chars: String? = nil,
      flags: NSEvent.ModifierFlags = []
    ) -> PointerModeCommand? {
      PointerModeInterpreter.command(
        keyCode: keyCode, charactersIgnoringModifiers: chars, modifierFlags: flags)
    }
    XCTAssertEqual(cmd(53), .exit)
    XCTAssertEqual(cmd(12, "q"), .exit)
    XCTAssertEqual(cmd(36), .commitClick)
    XCTAssertEqual(cmd(49), .commitClick)
    XCTAssertEqual(cmd(4, "h"), .move(dx: -1, dy: 0, fine: false))
    XCTAssertEqual(cmd(38, "j"), .move(dx: 0, dy: -1, fine: false))
    XCTAssertEqual(cmd(40, "k"), .move(dx: 0, dy: 1, fine: false))
    XCTAssertEqual(cmd(37, "l", flags: .shift), .move(dx: 1, dy: 0, fine: true))
    XCTAssertEqual(cmd(126), .move(dx: 0, dy: 1, fine: false))
    XCTAssertEqual(cmd(46, "m"), .clickLeft)
    XCTAssertEqual(cmd(43, ","), .clickMiddle)
    XCTAssertEqual(cmd(47, "."), .clickRight)
    XCTAssertEqual(cmd(9, "v"), .toggleDrag)
    XCTAssertNil(cmd(0, "a"))
  }

  func testPointerModeStepAcceleratesAndClamps() {
    XCTAssertEqual(PointerModeInterpreter.step(streak: 0, fine: false), 12)
    XCTAssertEqual(PointerModeInterpreter.step(streak: 3, fine: false), 30)
    XCTAssertEqual(PointerModeInterpreter.step(streak: 100, fine: false), 90)
    XCTAssertEqual(PointerModeInterpreter.step(streak: 100, fine: true), 2)
    XCTAssertEqual(PointerModeInterpreter.nextStreak(previous: 4, sinceLastMoveMs: 80), 5)
    XCTAssertEqual(PointerModeInterpreter.nextStreak(previous: 4, sinceLastMoveMs: 500), 0)
    XCTAssertEqual(PointerModeInterpreter.nextStreak(previous: 4, sinceLastMoveMs: nil), 0)
  }

  func testSearchInterpreterKeymapAndFilter() {
    func cmd(
      _ keyCode: UInt16, _ chars: String? = nil,
      flags: NSEvent.ModifierFlags = []
    ) -> HintSearchCommand? {
      HintSearchInterpreter.command(
        keyCode: keyCode, charactersIgnoringModifiers: chars, modifierFlags: flags)
    }
    XCTAssertEqual(cmd(53), .cancel)
    XCTAssertEqual(cmd(36), .commit)
    XCTAssertEqual(cmd(48), .step(1))
    XCTAssertEqual(cmd(48, nil, flags: .shift), .step(-1))
    XCTAssertEqual(cmd(125), .step(1))
    XCTAssertEqual(cmd(126), .step(-1))
    XCTAssertEqual(cmd(51), .backspace)
    XCTAssertEqual(cmd(0, "a"), .append("a"))
    XCTAssertEqual(cmd(49, " "), .append(" "))
    // Cmd+<label> hybrid instant pick; Control/Option chords remain swallowed.
    XCTAssertEqual(cmd(0, "a", flags: .command), .pickLabel("a"))
    XCTAssertNil(cmd(0, "a", flags: .control))
    XCTAssertNil(cmd(0, "a", flags: .option))

    func hint(_ label: String, url: String? = nil) -> AssignedHint {
      AssignedHint(
        target: JumpTarget(
          id: label, frame: CGRect(x: 0, y: 0, width: 10, height: 10), role: "AXButton",
          accessibilityLabel: label, url: url, providerID: "test"),
        label: "a")
    }
    let hints = [hint("Submit form"), hint("Cancel"), hint("Send by mail")]
    XCTAssertEqual(
      HintSearchInterpreter.filter(hints, query: "sub").map(\.target.id), ["Submit form"])
    // Substring beats subsequence when both exist.
    XCTAssertEqual(
      HintSearchInterpreter.filter(hints, query: "can").map(\.target.id), ["Cancel"])
    // Subsequence fallback: "sbm" has no substring match but matches Submit.
    XCTAssertEqual(
      HintSearchInterpreter.filter(hints, query: "sbm").map(\.target.id),
      ["Submit form", "Send by mail"])
    // Empty query keeps everything.
    XCTAssertEqual(HintSearchInterpreter.filter(hints, query: "").count, 3)
    XCTAssertTrue(HintSearchInterpreter.filter(hints, query: "zzz").isEmpty)
  }

  func testMultiSurfaceVisibleRegionsCoverEachPidsFrontSurface() {
    // Front-to-back: pid 2's window partially covers pid 1's; pid 3 is fully
    // hidden behind pid 1. Multi-surface regions must expose pid 1 minus the
    // overlap, pid 2 whole, and pid 3 not at all.
    let entries = [
      WindowSnapshot.Entry(pid: 2, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 50, height: 100)),
      WindowSnapshot.Entry(
        pid: 1, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 100, height: 100)),
      WindowSnapshot.Entry(
        pid: 3, layer: 0, nsBounds: CGRect(x: 10, y: 10, width: 20, height: 20)),
    ]
    let regions = WindowSnapshot.buildMultiSurfaceVisibleRegions(
      entries: entries, focusedPids: [1, 2, 3])
    XCTAssertEqual(regions[2], [CGRect(x: 0, y: 0, width: 50, height: 100)])
    XCTAssertEqual(regions[1], [CGRect(x: 50, y: 0, width: 50, height: 100)])
    XCTAssertNil(regions[3])
    // The single-pid build agrees on the focused surface.
    let single = WindowSnapshot.build(entries: entries, focusedPid: 1)
    XCTAssertEqual(single.visibleRegions[1], regions[1])
  }
}

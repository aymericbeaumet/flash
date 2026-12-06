import AppKit
import Carbon.HIToolbox
import FlashCore
import XCTest

@testable import flash

/// In-session surface switching (`app → screen → system → app` and grid),
/// target/text/system parsing, deleted-command rejection, and grid edge snap.
final class HintSessionShapesTests: XCTestCase {
  func testTabAndShiftTabSwitchSurfacesOnTheLabelRoute() {
    func action(_ flags: NSEvent.ModifierFlags) -> OverlayKeyAction {
      OverlayInputInterpreter.action(
        keyCode: UInt16(kVK_Tab), modifierFlags: flags, charactersIgnoringModifiers: "\t")
    }
    XCTAssertEqual(action([]), .switchSurface(.grid))
    XCTAssertEqual(action([.shift]), .switchSurface(.scope))
    XCTAssertEqual(action([.command]), .cancel, "a chord on Tab is nothing the labels know")
  }

  func testSurfaceSwitchRequests() {
    let click = MouseCommand.click(.rightClick, modifiers: [.command])
    guard
      case .grid(let request, let context)? = HintSurfaceSwitching.request(
        from: .target(click, nil), kind: .grid)
    else { return XCTFail("a target session moves to the grid") }
    XCTAssertEqual(request, MouseGridRequest(click))
    XCTAssertNil(context)

    guard
      case .grid(let fromMulti, _)? = HintSurfaceSwitching.request(
        from: .target(.multi(.leftClick, modifiers: []), nil), kind: .grid)
    else { return XCTFail("multi exists on the grid") }
    XCTAssertEqual(fromMulti.mouse, .multi(.leftClick, modifiers: []))

    guard
      case .grid(let fromText, _)? = HintSurfaceSwitching.request(
        from: .text(click, nil), kind: .grid)
    else { return XCTFail("a text session moves to the grid") }
    XCTAssertEqual(fromText.mouse, click)

    guard
      case .grid(let fromSystem, _)? = HintSurfaceSwitching.request(
        from: .system(click), kind: .grid)
    else { return XCTFail("a system session moves to the grid") }
    XCTAssertEqual(fromSystem.mouse, click)

    XCTAssertNil(
      HintSurfaceSwitching.request(from: .target(.copyURL, nil), kind: .grid),
      "the grid has no URL to copy")
    XCTAssertNil(HintSurfaceSwitching.request(from: .target(.copyURL, nil), kind: .scope))

    // Shift-Tab cycles app → screen → system → app.
    guard
      case .screen(let widened)? = HintSurfaceSwitching.request(
        from: .target(click, nil), kind: .scope)
    else { return XCTFail("Shift-Tab widens a click from app to screen") }
    XCTAssertEqual(widened, click)

    guard
      case .system(let systemScoped)? = HintSurfaceSwitching.request(
        from: .screen(click), kind: .scope)
    else { return XCTFail("Shift-Tab cycles from screen to system") }
    XCTAssertEqual(systemScoped, click)

    guard
      case .target(let narrowed, _)? = HintSurfaceSwitching.request(
        from: .system(click), kind: .scope)
    else { return XCTFail("Shift-Tab cycles from system back to app") }
    XCTAssertEqual(narrowed, click)

    XCTAssertNil(
      HintSurfaceSwitching.request(
        from: .target(.drag(modifiers: []), nil), kind: .scope),
      "scope cycling is click-only")
    XCTAssertNil(HintSurfaceSwitching.request(from: .pointer, kind: .scope))
    XCTAssertNil(
      HintSurfaceSwitching.request(from: .grid(MouseGridRequest(click), nil), kind: .grid))
  }

  func testAsClickKeepsTheButtonAndModifiersOfASessionShape() {
    XCTAssertEqual(
      MouseCommand.search(.doubleClick, modifiers: [.shift]).asClick,
      .click(.doubleClick, modifiers: [.shift]))
    XCTAssertEqual(
      MouseCommand.multi(.doubleClick, modifiers: [.shift]).asClick,
      .multi(.doubleClick, modifiers: [.shift]))
    XCTAssertEqual(MouseCommand.move.asClick, .move)
    XCTAssertEqual(MouseCommand.select(modifiers: []).asClick, .select(modifiers: []))
  }

  func testMouseTargetSystemScopeAndMouseTextParseAndRoundTrip() {
    func parse(_ argv: [String]) -> URLCommand? { parseMappingCommand(argv: argv)?.command }

    XCTAssertEqual(
      parse(["flash", "mouse", "target", "--scope=system"]),
      .mouseTargetSystem(.click(.leftClick, modifiers: [])))
    XCTAssertEqual(
      parse(["flash", "mouse", "target", "--scope=system", "--secondary"]),
      .mouseTargetSystem(.click(.rightClick, modifiers: [])))
    XCTAssertNil(
      parse(["flash", "mouse", "target", "--scope=system", "--drag"]),
      "system scope is click-only")
    XCTAssertNil(
      parse(["flash", "mouse", "target", "--scope=system", "--ocr"]),
      "system scope does not combine with --ocr")

    XCTAssertEqual(
      parse(["flash", "mouse", "text"]),
      .mouseText(.click(.leftClick, modifiers: [])))
    XCTAssertEqual(
      parse(["flash", "mouse", "text", "--select"]),
      .mouseText(.select(modifiers: [])))
    XCTAssertEqual(
      parse(["flash", "mouse", "text", "--drag"]),
      .mouseText(.drag(modifiers: [])))
    XCTAssertEqual(
      parse(["flash", "mouse", "text", "--move"]),
      .mouseText(.move))
    XCTAssertNil(parse(["flash", "mouse", "text", "--multi"]))

    XCTAssertEqual(parse(["flash", "mouse", "screens"]), .mouseScreens(.init()))
    XCTAssertNil(parse(["flash", "mouse", "screens", "--move"]))

    for command in [
      URLCommand.mouseScreens(.init()),
      .mouseTargetSystem(.click(.leftClick, modifiers: [])),
      .mouseTargetSystem(.click(.rightClick, modifiers: [.command])),
      .mouseText(.click(.leftClick, modifiers: [])),
      .mouseText(.select(modifiers: [])),
      .mouseText(.move),
      .focusWindow(.cycle(.next)),
    ] {
      XCTAssertFalse(command.explanation.isEmpty)
      XCTAssertEqual(parseMappingCommand(argv: command.argv)?.command, command, "\(command.argv)")
    }
  }

  func testDeletedCommandsAndFlagsAreRejectedByURLEventHandler() {
    let rejected: [[String]] = [
      ["mouse", "bigram"],
      ["mouse", "bigram", "--move"],
      ["mouse", "dock"],
      ["mouse", "menubar"],
      ["mouse", "notifications"],
      ["mouse", "position", "--action=save"],
      ["mouse", "warp"],
      ["mouse", "warp", "--area=window", "--edge=center"],
      ["app", "switch"],
      ["mouse", "target", "--sticky"],
      ["mouse", "target", "--path"],
      ["mouse", "target", "--adjust"],
      ["mouse", "target", "--words"],
      ["mouse", "grid", "--bisect"],
    ]
    for argv in rejected {
      XCTAssertNil(
        URLEventHandler.parse(words: argv),
        "deleted command/flag must be rejected: \(argv.joined(separator: " "))")
    }
  }

  func testShiftArrowsSnapTheGridPointerToAnEdge() {
    let qwerty = MouseGrid.Shape.keyboard(Alphabet.gridKeys(layoutName: "qwerty"))
    func cmd(_ keyCode: Int, _ flags: NSEvent.ModifierFlags) -> MouseGridKeyCommand {
      MouseGridInputInterpreter.command(
        keyCode: UInt16(keyCode), modifierFlags: flags, typed: nil, shape: qwerty,
        magicModifiers: .defaultMagic)
    }
    XCTAssertEqual(cmd(kVK_LeftArrow, [.shift]), .snap(.left))
    XCTAssertEqual(cmd(kVK_RightArrow, [.shift, .function]), .snap(.right))
    XCTAssertEqual(cmd(kVK_UpArrow, [.shift]), .snap(.up))
    XCTAssertEqual(cmd(kVK_DownArrow, [.shift]), .snap(.down))
    XCTAssertEqual(cmd(kVK_DownArrow, []), .move(.down))
    let region = CGRect(x: 100, y: 100, width: 200, height: 100)
    XCTAssertEqual(MouseGrid.edgePoint(of: region, .left), CGPoint(x: 102, y: 150))
    XCTAssertEqual(MouseGrid.edgePoint(of: region, .right), CGPoint(x: 298, y: 150))
    XCTAssertEqual(MouseGrid.edgePoint(of: region, .up), CGPoint(x: 200, y: 198))
    XCTAssertEqual(MouseGrid.edgePoint(of: region, .down), CGPoint(x: 200, y: 102))
  }

  func testPointerStepFollowsTheConfiguredSpeed() {
    XCTAssertEqual(
      PointerModeInterpreter.step(streak: 0, fine: false, base: 20, acceleration: 0, maximum: 40),
      20)
    XCTAssertEqual(
      PointerModeInterpreter.step(streak: 5, fine: false, base: 20, acceleration: 0, maximum: 40),
      20)
    XCTAssertEqual(
      PointerModeInterpreter.step(streak: 5, fine: false, base: 20, acceleration: 10, maximum: 40),
      40)
    XCTAssertEqual(
      PointerModeInterpreter.step(streak: 5, fine: true, base: 20, acceleration: 10, maximum: 40),
      2)
    XCTAssertEqual(
      PointerModeInterpreter.step(streak: 0, fine: false, base: 50, acceleration: 6, maximum: 10),
      50, "a ceiling below the base never shrinks the base step")
  }

  func testPointerMarkerColourFollowsTheHeldButton() {
    XCTAssertEqual(OverlayPanel.pointerMarkerColor(held: nil), OverlayPanel.nordFrost2CG)
    let colours = [MouseButtonKind.primary, .secondary, .middle].map {
      OverlayPanel.pointerMarkerColor(held: $0)
    }
    XCTAssertEqual(Set(colours.map { "\($0)" }).count, 3)
    XCTAssertFalse(colours.contains(OverlayPanel.nordFrost2CG))
  }
}

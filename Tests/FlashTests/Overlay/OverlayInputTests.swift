import AppKit
import Carbon.HIToolbox
import XCTest

@testable import flash

final class OverlayInputTests: XCTestCase {
  func testCommandSurfacesDispatchMappedKeyEquivalentsBeforeEditing() throws {
    let events = [
      try keyEvent(
        keyCode: kVK_ANSI_LeftBracket, characters: "[", modifierFlags: [.command, .control]),
      try keyEvent(keyCode: kVK_Return, characters: "\r", modifierFlags: [.command]),
    ]
    for mode in [OverlayInputMode.commandLine] {
      for event in events {
        let panel = OverlayPanel()
        let coordinator = SpyOverlayCoordinator()
        panel.coordinator = coordinator
        panel.inputMode = mode
        coordinator.mappingEventsToHandle = 1

        XCTAssertTrue(panel.performKeyEquivalent(with: event))
        XCTAssertEqual(coordinator.mappingEventsToHandle, 0)
        XCTAssertTrue(coordinator.submittedCommands.isEmpty)
      }
    }
  }

  func testPresentedCommandLineUsesInPlaceRefresh() {
    XCTAssertTrue(
      OverlayPanel.commandLineCanRefreshInPlace(
        inputMode: .commandLine,
        commandPromptVisible: true,
        surfaceStyle: .command,
        panelVisible: true))
    XCTAssertFalse(
      OverlayPanel.commandLineCanRefreshInPlace(
        inputMode: .normal,
        commandPromptVisible: true,
        surfaceStyle: .command,
        panelVisible: true))
    XCTAssertFalse(
      OverlayPanel.commandLineCanRefreshInPlace(
        inputMode: .commandLine,
        commandPromptVisible: false,
        surfaceStyle: .command,
        panelVisible: true))
  }
  func testPlainLetterCommitsHintCharacter() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [],
        charactersIgnoringModifiers: "n"),
      .commit("n", []))
  }

  func testShiftLetterCommitsWithShiftClickModifierByDefault() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.shift],
        charactersIgnoringModifiers: "n"),
      .commit("n", [.shift]))
  }

  func testCommandLetterCommitsWithCommandClickModifier() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.command],
        charactersIgnoringModifiers: "n"),
      .commit("n", [.command]))
  }

  func testControlLetterCommitsWithControlClickModifier() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.control],
        charactersIgnoringModifiers: "n"),
      .commit("n", [.control]))
  }

  func testOptionLetterCommitsWithOptionClickModifier() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.option],
        charactersIgnoringModifiers: "n"),
      .commit("n", [.option]))
  }

  func testShiftIsCarriedWithOtherMagicModifiersByDefault() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.command, .shift],
        charactersIgnoringModifiers: "n"),
      .commit("n", [.command, .shift]))
  }

  func testShiftAlwaysRidesThroughToClickModifiersEvenWhenStrippedFromMagic() {
    // Shift is removed from `magicModifiers` automatically when the
    // alphabet contains non-letters (default `qwerty_toprow` digits) so
    // that `shift+1` doesn't fight with `!` at input time. But the
    // ambiguity doesn't apply at click time — a shift-modified mouse
    // event is unambiguous — so the synthesized click must still see
    // the shift modifier. Otherwise `f`+shift+hint stops being a real
    // shift+click, breaking the user's `[[mouse.bindings]]` config in
    // alacritty / firefox / etc.
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.shift],
        charactersIgnoringModifiers: "n",
        magicModifiers: [.command, .control, .option]),
      .commit("n", [.shift]))
  }

  func testCommandControlOptionLetterCommitsWithAllClickModifiers() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.command, .control, .option],
        charactersIgnoringModifiers: "n"),
      .commit("n", [.command, .control, .option]))
  }

  func testUnlistedModifierCancelsWhenMagicModifiersAreRestricted() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.option],
        charactersIgnoringModifiers: "n",
        magicModifiers: [.command]),
      .cancel)
  }

  func testEmptyMagicModifiersCancelsModifiedHintKey() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.command],
        charactersIgnoringModifiers: "n",
        magicModifiers: []),
      .cancel)
  }

  func testEmptyMagicModifiersStillAllowsPlainHintKey() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [],
        charactersIgnoringModifiers: "n",
        magicModifiers: []),
      .commit("n", []))
  }

  func testEmptyMagicModifiersStillPassesShiftThroughOnHintCommit() {
    // Same invariant as
    // `testShiftAlwaysRidesThroughToClickModifiersEvenWhenStrippedFromMagic`:
    // empty `magicModifiers` blocks cmd/ctrl/option (the cancel gate
    // above guards that) but never blocks shift on the click — input
    // ambiguity at the *character* level is what the strip protects
    // against, and the click event has no character.
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 45,
        modifierFlags: [.shift],
        charactersIgnoringModifiers: "n",
        magicModifiers: []),
      .commit("n", [.shift]))
  }

  func testModifiedBackspaceCancelsInsteadOfEditingPrefix() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 51,
        modifierFlags: [.command],
        charactersIgnoringModifiers: "\u{7f}"),
      .cancel)
  }

  func testUnmodifiedBackspaceEditsPrefix() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 51,
        modifierFlags: [],
        charactersIgnoringModifiers: "\u{7f}"),
      .backspace)
  }

  func testEscapeCancelsEvenWithModifiers() {
    XCTAssertEqual(
      OverlayInputInterpreter.action(
        keyCode: 53,
        modifierFlags: [.command],
        charactersIgnoringModifiers: nil),
      .cancel)
  }

  func testArrowKeysCancel() {
    for keyCode: UInt16 in [123, 124, 125, 126] {
      XCTAssertEqual(
        OverlayInputInterpreter.action(
          keyCode: keyCode,
          modifierFlags: [],
          charactersIgnoringModifiers: nil),
        .cancel,
        "arrow \(keyCode) must cancel")
    }
  }

  func testSpaceCancelsTargetHints() {
    for flags: NSEvent.ModifierFlags in [[], [.shift]] {
      XCTAssertEqual(
        OverlayInputInterpreter.action(
          keyCode: 49,
          modifierFlags: flags,
          charactersIgnoringModifiers: " "),
        .cancel)
    }
  }

  func testSpaceInTargetLabelsCancelsTheOverlay() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .hints

    panel.keyDown(with: try keyEvent(keyCode: kVK_Space, characters: " "))

    XCTAssertEqual(coordinator.cancelCount, 1)
    XCTAssertTrue(coordinator.gridCommands.isEmpty)
  }

  func testGridInterpreterKeymap() {
    let qwerty = MouseGrid.Shape.keyboard(Alphabet.gridKeys(layoutName: "qwerty"))
    func cmd(
      _ keyCode: Int, _ typed: String? = nil, _ flags: NSEvent.ModifierFlags = [],
      shape: MouseGrid.Shape? = nil, magic: ClickModifiers = .defaultMagic
    ) -> MouseGridKeyCommand {
      MouseGridInputInterpreter.command(
        keyCode: UInt16(keyCode), modifierFlags: flags, typed: typed,
        shape: shape ?? qwerty, magicModifiers: magic)
    }
    XCTAssertEqual(cmd(kVK_ANSI_Q, "q"), .cell("q", []))
    XCTAssertEqual(cmd(kVK_ANSI_B, "b"), .cell("b", []))
    // Shift rides the click; the cell comes from the unshifted character.
    XCTAssertEqual(cmd(kVK_ANSI_1, "1", [.shift]), .cell("1", [.shift]))
    XCTAssertEqual(cmd(kVK_ANSI_Q, "q", [.command]), .cell("q", [.command]))
    XCTAssertEqual(cmd(kVK_ANSI_Q, "q", [.control], magic: [.command]), .cancel)
    XCTAssertEqual(cmd(kVK_ANSI_H, "h"), .cancel, "not a key of the grid")
    XCTAssertEqual(cmd(kVK_ANSI_Q, nil), .cancel)
    XCTAssertEqual(cmd(kVK_Escape), .cancel)
    XCTAssertEqual(cmd(kVK_Escape, nil, [.command]), .cancel)

    XCTAssertEqual(cmd(kVK_Space, " "), .centre([]))
    XCTAssertEqual(cmd(kVK_Space, " ", [.shift]), .centre([.shift]))
    XCTAssertEqual(cmd(kVK_Return, "\r"), .commitHere([]))
    XCTAssertEqual(cmd(kVK_ANSI_KeypadEnter, "\u{3}", [.option]), .commitHere([.option]))
    XCTAssertEqual(cmd(kVK_Delete, "\u{7f}"), .back)
    XCTAssertEqual(cmd(kVK_Delete, "\u{7f}", [.command]), .reset)
    XCTAssertEqual(cmd(kVK_Delete, "\u{7f}", [.option]), .reset)
    XCTAssertEqual(cmd(kVK_Delete, "\u{7f}", [.control]), .cancel)
    XCTAssertEqual(cmd(kVK_LeftArrow, nil, [.function, .numericPad]), .move(.left))
    XCTAssertEqual(cmd(kVK_RightArrow), .move(.right))
    XCTAssertEqual(cmd(kVK_UpArrow), .move(.up))
    XCTAssertEqual(cmd(kVK_DownArrow), .move(.down))
    XCTAssertEqual(cmd(kVK_Tab, "\t"), .screen(1))
    XCTAssertEqual(cmd(kVK_Tab, "\t", [.shift]), .screen(-1))
    XCTAssertEqual(cmd(kVK_ANSI_Grave, "`"), .toggleFollow)

    XCTAssertEqual(cmd(kVK_ANSI_H, "h", shape: .qwertyBisect), .half(.left, []))
    XCTAssertEqual(cmd(kVK_ANSI_J, "j", shape: .qwertyBisect), .half(.down, []))
    XCTAssertEqual(cmd(kVK_ANSI_K, "k", shape: .qwertyBisect), .half(.up, []))
    XCTAssertEqual(cmd(kVK_ANSI_L, "l", [.shift], shape: .qwertyBisect), .half(.right, [.shift]))
    for key in ["y", "u", "b", "n"] {
      XCTAssertEqual(cmd(0, key, shape: .qwertyBisect), .cell(Character(key), []))
    }
    XCTAssertEqual(cmd(kVK_ANSI_Q, "q", shape: .qwertyBisect), .cancel)
    XCTAssertEqual(cmd(kVK_Return, "\r", shape: .qwertyBisect), .commitHere([]))
    XCTAssertEqual(cmd(kVK_Delete, "\u{7f}", shape: .qwertyBisect), .back)
  }

  func testGridTypedCharacterIsUnshiftedOnlyWhileShiftIsHeld() {
    XCTAssertEqual(
      OverlayPanel.gridTypedCharacters(shiftHeld: true, unshifted: "1", ignoringModifiers: "!"),
      "1")
    XCTAssertEqual(
      OverlayPanel.gridTypedCharacters(shiftHeld: true, unshifted: "", ignoringModifiers: "!"),
      "!")
    XCTAssertEqual(
      OverlayPanel.gridTypedCharacters(shiftHeld: true, unshifted: nil, ignoringModifiers: "q"),
      "q")
    // Without Shift the event's own characters stand, so the native oracle's
    // key-code-0 unicode events keep their text.
    XCTAssertEqual(
      OverlayPanel.gridTypedCharacters(
        shiftHeld: false, unshifted: "a", ignoringModifiers: "1"),
      "1")
  }

  func testGridRouteSendsEveryKeyToTheGridAfterMappings() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .hints
    panel.hintKeyRoute = .grid(
      .keyboard(Alphabet.gridKeys(layoutName: "qwerty")), cursorFollows: false)
    defer { panel.inputMode = .passive }

    panel.keyDown(with: try keyEvent(keyCode: 0, characters: "1"))
    panel.keyDown(with: try keyEvent(keyCode: kVK_Space, characters: " "))
    panel.keyDown(with: try keyEvent(keyCode: kVK_ANSI_H, characters: "h"))
    coordinator.mappingEventsToHandle = 1
    panel.keyDown(with: try keyEvent(keyCode: kVK_ANSI_Q, characters: "q"))

    XCTAssertEqual(coordinator.gridCommands, [.cell("1", []), .centre([]), .cancel])
    XCTAssertEqual(coordinator.cancelCount, 0, "the grid owns its cancel")
  }

  /// Plain unmodified letters during `.labels` hint typing can never match a
  /// modified native mapping, so they skip `overlayDidHandleMapping` and go
  /// straight to prefix commit; modified chords still check mappings first.
  func testPlainUnmodifiedLetterSkipsMappingLookupDuringLabelHints() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .hints
    panel.hintKeyRoute = .labels
    defer { panel.inputMode = .passive }

    coordinator.mappingEventsToHandle = 1
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_A, characters: "a"))
    XCTAssertEqual(
      coordinator.mappingEventsToHandle, 1,
      "plain unmodified letter must skip mapping lookup during hint typing")
    XCTAssertEqual(coordinator.committedPrefixes, ["a"])

    panel.handleTapCapturedKey(
      try keyEvent(keyCode: kVK_ANSI_F, characters: "f", modifierFlags: [.command]))
    XCTAssertEqual(
      coordinator.mappingEventsToHandle, 0,
      "modified chord must still reach mapping lookup during hint typing")
    XCTAssertEqual(coordinator.committedPrefixes, ["a"])
  }

  /// A question owns every key: only `y` (bare or shifted, on the reference
  /// layout) accepts; `n`, Escape, Return and a mapped chord all answer no,
  /// and none of them reaches a mapping or the cancel path.
  func testConfirmationRouteAnswersWithTheFirstKeyAndOwnsEveryOther() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.keyboardLayout = .usANSI
    panel.inputMode = .hints
    panel.hintKeyRoute = .confirmation
    defer { panel.inputMode = .passive }

    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_Y, characters: "y"))
    panel.keyDown(with: try keyEvent(keyCode: kVK_ANSI_Y, characters: "Y", modifierFlags: [.shift]))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_Y, characters: "н"))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_N, characters: "n"))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_Escape, characters: ""))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_Return, characters: "\r"))
    coordinator.mappingEventsToHandle = 1
    panel.handleTapCapturedKey(
      try keyEvent(keyCode: kVK_ANSI_Y, characters: "y", modifierFlags: [.command]))

    XCTAssertEqual(coordinator.confirmations, [true, true, true, false, false, false, false])
    XCTAssertEqual(coordinator.mappingEventsToHandle, 1, "no mapping fires over a question")
    XCTAssertEqual(coordinator.cancelCount, 0, "the question owns its own no")
  }

  /// The window list owns every key: navigation keys move and choose, every
  /// other key types a label whatever modifier rides it, its own chord moves
  /// down the list, and neither a mapping nor the cancel path sees a key.
  func testWindowSwitcherRouteOwnsEveryKeyAndStepsOnItsChord() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.keyboardLayout = .usANSI
    panel.inputMode = .hints
    panel.hintKeyRoute = .switcher
    defer { panel.inputMode = .passive }

    coordinator.mappingEventsToHandle = 1
    panel.handleTapCapturedKey(
      try keyEvent(keyCode: kVK_Tab, characters: "\t", modifierFlags: [.option]))
    panel.handleTapCapturedKey(
      try keyEvent(keyCode: kVK_Tab, characters: "\t", modifierFlags: [.option, .shift]))
    panel.handleTapCapturedKey(
      try keyEvent(
        keyCode: kVK_ANSI_D, characters: "∂", charactersIgnoringModifiers: "d",
        modifierFlags: [.option]))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_Return, characters: "\r"))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_Escape, characters: "\u{1b}"))

    XCTAssertEqual(
      coordinator.windowSwitcherCommands, [.move(1), .move(-1), .type("d"), .choose, .cancel])
    XCTAssertEqual(coordinator.mappingEventsToHandle, 1, "no mapping fires over the list")
    XCTAssertEqual(coordinator.cancelCount, 0, "the list owns its own Escape")
  }

  /// Under a Russian source the F key types "а"; with a reference layout
  /// every positional interpreter reads it as `f`, while `--search` keeps
  /// the typed text it matches against.
  func testAReferenceLayoutFeedsEveryPositionalInterpreterButSearch() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.keyboardLayout = .usANSI
    panel.inputMode = .hints
    defer { panel.inputMode = .passive }

    panel.hintKeyRoute = .labels
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_F, characters: "а"))
    panel.keyDown(with: try keyEvent(keyCode: kVK_ANSI_F, characters: "а"))
    XCTAssertEqual(coordinator.committedPrefixes, ["f", "f"])

    panel.hintKeyRoute = .grid(
      .keyboard(Alphabet.gridKeys(layoutName: "qwerty")), cursorFollows: false)
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_Q, characters: "й"))
    panel.handleTapCapturedKey(
      try keyEvent(keyCode: kVK_ANSI_1, characters: "!", modifierFlags: [.shift]))
    XCTAssertEqual(coordinator.gridCommands, [.cell("q", []), .cell("1", [.shift])])

    panel.hintKeyRoute = .pointer
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_H, characters: "р"))
    XCTAssertEqual(coordinator.pointerCommands, [.move(dx: -1, dy: 0, fine: false)])

    panel.hintKeyRoute = .search
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_F, characters: "а"))
    XCTAssertEqual(coordinator.searchCommands, [.append("а")])

    panel.hintKeyRoute = .bigram
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_Space, characters: " "))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_T, characters: "е"))
    panel.handleTapCapturedKey(
      try keyEvent(keyCode: kVK_ANSI_H, characters: "р", modifierFlags: [.shift]))
    panel.handleTapCapturedKey(
      try keyEvent(keyCode: kVK_ANSI_T, characters: "t", modifierFlags: [.command]))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_Escape, characters: ""))
    XCTAssertEqual(
      coordinator.bigramCommands, [.wordStarts, .append("t"), .append("H"), .cancel])
  }

  func testAReferenceLayoutFeedsNormalMode() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.keyboardLayout = .usANSI
    panel.inputMode = .normal
    defer { panel.inputMode = .passive }

    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_F, characters: "а"))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_G, characters: "п"))
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_G, characters: "п"))
    XCTAssertEqual(
      coordinator.normalModeActions.map { $0.0?.command },
      [.mouseTarget(.click(.leftClick, modifiers: [])), .move(.top)])
  }

  func testWithoutAReferenceLayoutKeysReadAsTyped() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .hints
    defer { panel.inputMode = .passive }
    panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_F, characters: "а"))
    XCTAssertEqual(coordinator.committedPrefixes, ["а"])
  }

  func testCommandLineUsesNativeTextFieldResponder() {
    XCTAssertTrue(CommandLineTextField(frame: .zero).acceptsFirstResponder)
  }

  func testCommandLineArrowDirectionsMatchVisibleList() {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    let textView = NSTextView()

    XCTAssertTrue(
      panel.control(
        panel.commandTextField,
        textView: textView,
        doCommandBy: #selector(NSResponder.moveUp(_:))))
    XCTAssertTrue(
      panel.control(
        panel.commandTextField,
        textView: textView,
        doCommandBy: #selector(NSResponder.moveDown(_:))))

    XCTAssertEqual(coordinator.commandLineSelectionDeltas, [-1, 1])
  }

  func testRealArrowUpAndCtrlPRouteToCommandLineSelection() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .commandLine
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    XCTAssertTrue(panel.makeFirstResponder(panel.commandTextField))
    panel.setCommandTextFieldText(":", cursorIndex: 1)
    let editor = try XCTUnwrap(panel.commandTextField.currentEditor() as? NSTextView)

    let up = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: panel.windowNumber, context: nil,
        characters: "\u{F700}", charactersIgnoringModifiers: "\u{F700}",
        isARepeat: false, keyCode: 126))
    editor.keyDown(with: up)

    let ctrlP = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
        windowNumber: panel.windowNumber, context: nil,
        characters: "\u{10}", charactersIgnoringModifiers: "p",
        isARepeat: false, keyCode: 35))
    editor.keyDown(with: ctrlP)

    XCTAssertEqual(
      coordinator.commandLineSelectionDeltas, [-1, -1],
      "real up-arrow and ctrl+p must reach overlayDidMoveCommandLineSelection(-1)")
  }

  func testCommandLineControlEMovesCaretToEndOfLine() {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.commandTextField.stringValue = ":flashlight 1 * 1"
    panel.commandLineText = panel.commandTextField.stringValue
    let textView = NSTextView()
    textView.string = panel.commandTextField.stringValue
    textView.setSelectedRange(NSRange(location: 4, length: 0))

    XCTAssertTrue(
      panel.control(
        panel.commandTextField,
        textView: textView,
        doCommandBy: #selector(NSResponder.moveToEndOfLine(_:))))

    XCTAssertEqual(
      textView.selectedRange, NSRange(location: textView.string.utf16.count, length: 0))
    XCTAssertEqual(panel.commandLineCursorIndex, panel.commandTextField.stringValue.count)

    textView.setSelectedRange(NSRange(location: 4, length: 0))
    XCTAssertTrue(
      panel.control(
        panel.commandTextField,
        textView: textView,
        doCommandBy: #selector(NSResponder.moveToRightEndOfLine(_:))))
    XCTAssertEqual(
      textView.selectedRange, NSRange(location: textView.string.utf16.count, length: 0))
  }

  func testCommandLineKarabinerCmdRightKeyEquivalentMovesCaret() throws {
    let panel = OverlayPanel()
    panel.inputMode = .commandLine
    panel.commandTextField.stringValue = ":flashlight 1 * 1"
    panel.commandLineText = panel.commandTextField.stringValue
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    XCTAssertTrue(panel.makeFirstResponder(panel.commandTextField))
    let editor = try XCTUnwrap(panel.commandTextField.currentEditor() as? NSTextView)
    editor.setSelectedRange(NSRange(location: 4, length: 0))
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [.command],
        timestamp: 0,
        windowNumber: panel.windowNumber,
        context: nil,
        characters: "",
        charactersIgnoringModifiers: "",
        isARepeat: false,
        keyCode: 124))

    XCTAssertTrue(panel.performKeyEquivalent(with: event))
    XCTAssertEqual(editor.selectedRange, NSRange(location: editor.string.utf16.count, length: 0))
  }

  func testCommandLinePassiveRerenderAdoptsLiveCaret() throws {
    // Repro for the "cursor jumps to the end of the line" bug: a plain
    // left/right arrow (or a click) moves the field editor's caret without
    // notifying us, so the stored cursor goes stale. A passive re-render (an
    // async candidate merge that doesn't change the text) must first fold the
    // live caret back into the model (`syncCommandLineCursorFromField`) so the
    // subsequent forced sync keeps the caret where the user put it.
    let panel = OverlayPanel()
    panel.inputMode = .commandLine
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    XCTAssertTrue(panel.makeFirstResponder(panel.commandTextField))

    panel.setCommandTextFieldText(":hello", cursorIndex: 6)
    let editor = try XCTUnwrap(panel.commandTextField.currentEditor() as? NSTextView)

    // User arrows left three times: the field editor owns the caret now, but the
    // stored cursor is still pinned at the end (6).
    editor.setSelectedRange(NSRange(location: 3, length: 0))

    // The passive re-render path: adopt the live caret, then re-render.
    panel.syncCommandLineCursorFromField()
    panel.setCommandTextFieldText(":hello", cursorIndex: panel.commandLineCursorIndex)

    XCTAssertEqual(editor.selectedRange, NSRange(location: 3, length: 0))
    XCTAssertEqual(panel.commandLineCursorIndex, 3)
  }

  func testCommandLineDeliberateDisplayForcesRequestedCaret() throws {
    // Repro for the "caret lands before the `:` on open" regression: when the
    // field already holds the target text and its editor caret sits at the
    // start (a fresh focus), a deliberate (re)display must still honor the
    // requested caret rather than inheriting the field editor's caret.
    let panel = OverlayPanel()
    panel.inputMode = .commandLine
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    XCTAssertTrue(panel.makeFirstResponder(panel.commandTextField))

    panel.setCommandTextFieldText(":hello", cursorIndex: 6)
    let editor = try XCTUnwrap(panel.commandTextField.currentEditor() as? NSTextView)
    // Field editor's caret got reset to the start (as on refocus/open).
    editor.setSelectedRange(NSRange(location: 0, length: 0))

    // Re-display the same text with the caret requested at the end.
    panel.setCommandTextFieldText(":hello", cursorIndex: 6)

    XCTAssertEqual(editor.selectedRange, NSRange(location: 6, length: 0))
    XCTAssertEqual(panel.commandLineCursorIndex, 6)
  }

  func testCharacterOffsetSnapsToGraphemeBoundaryInsteadOfJumpingToEnd() {
    // "a😀b" — UTF-16: a@0, 😀@1..2 (surrogate pair), b@3, end@4.
    let panel = OverlayPanel()
    let text = "a\u{1F600}b"

    // A UTF-16 offset landing between the emoji's surrogates resolves to the
    // emoji's start (char offset 1), never collapsing to the end of the buffer.
    XCTAssertEqual(panel.characterOffset(forUTF16Offset: 2, in: text), 1)

    // Exact boundaries still map precisely, both directions.
    XCTAssertEqual(panel.characterOffset(forUTF16Offset: 0, in: text), 0)
    XCTAssertEqual(panel.characterOffset(forUTF16Offset: 1, in: text), 1)
    XCTAssertEqual(panel.characterOffset(forUTF16Offset: 3, in: text), 2)
    XCTAssertEqual(panel.characterOffset(forUTF16Offset: 4, in: text), 3)
    XCTAssertEqual(panel.utf16Offset(forCharacterOffset: 1, in: text), 1)
    XCTAssertEqual(panel.utf16Offset(forCharacterOffset: 2, in: text), 3)
  }

  func testCommandLineReturnSubmitsWithoutClearingCommandBufferFirst() {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.commandTextField.stringValue = ":flashlight @tmux"
    panel.commandLineText = ":flashlight @tmux"
    let textView = NSTextView()

    XCTAssertTrue(
      panel.control(
        panel.commandTextField,
        textView: textView,
        doCommandBy: #selector(NSResponder.insertNewline(_:))))

    XCTAssertEqual(coordinator.submittedCommands, [":flashlight @tmux"])
    XCTAssertEqual(panel.commandLineText, ":flashlight @tmux")
  }

  func testCommandLineTabSyncsTextFieldBeforeAcceptingSelection() {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.commandTextField.stringValue = ":flashlight @tmux"
    panel.commandLineText = ":flashlight @old"
    let textView = NSTextView()

    XCTAssertTrue(
      panel.control(
        panel.commandTextField,
        textView: textView,
        doCommandBy: #selector(NSResponder.insertTab(_:))))

    XCTAssertEqual(coordinator.insertSelectionCount, 1)
    XCTAssertEqual(panel.commandLineText, ":flashlight @tmux")
  }

  func testOverlayNoActionsCoverModeTransitionProperties() {
    for key in [
      "frame", "hidden", "backgroundColor", "sublayers", "colors",
      "shadowColor", "shadowOpacity", "shadowRadius", "shadowOffset", "shadowPath",
    ] {
      XCTAssertNotNil(OverlayPanel.noActions[key], "missing \(key)")
    }
  }

  func testPointerIntentMonitorRunsForIdleNormalAndTheCommandLine() {
    // Idle NORMAL runs the monitor — with or without the status bar, and while
    // keyboard capture is suppressed — so a click on the focused app enters
    // insert; clicking outside the command line dismisses it.
    XCTAssertTrue(OverlayPanel.pointerIntentMonitorShouldRun(inputMode: .normal))
    XCTAssertTrue(OverlayPanel.pointerIntentMonitorShouldRun(inputMode: .commandLine))
    XCTAssertFalse(OverlayPanel.pointerIntentMonitorShouldRun(inputMode: .hints))
    XCTAssertFalse(OverlayPanel.pointerIntentMonitorShouldRun(inputMode: .passive))
  }

  func testConfiguredModifiedNormalMappingDoesNotLockOutBracketTabSequence() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    coordinator.mappingEventsToHandle = 1
    panel.coordinator = coordinator
    panel.inputMode = .normal
    panel.normalModeMappings = Config.default.mode.compiledNormal

    let normalModeHotkey = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [.command, .control],
        timestamp: 0,
        windowNumber: panel.windowNumber,
        context: nil,
        characters: "[",
        charactersIgnoringModifiers: "[",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_LeftBracket)))

    XCTAssertTrue(panel.performKeyEquivalent(with: normalModeHotkey))

    panel.processNormalModeKey(
      try keyEvent(keyCode: kVK_ANSI_LeftBracket, characters: "["))
    XCTAssertEqual(panel.normalModePending, "[")

    panel.processNormalModeKey(
      try keyEvent(keyCode: kVK_ANSI_T, characters: "t"))
    XCTAssertEqual(panel.normalModePending, "")
    XCTAssertEqual(coordinator.normalModeActions.map(\.0?.command), [.tabPrev])
  }

  func testConfiguredModifiedNormalMappingDoesNotLockOutRightBracketTabSequence() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    coordinator.mappingEventsToHandle = 1
    panel.coordinator = coordinator
    panel.inputMode = .normal
    panel.normalModeMappings = Config.default.mode.compiledNormal

    let normalModeHotkey = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [.command, .control],
        timestamp: 0,
        windowNumber: panel.windowNumber,
        context: nil,
        characters: "[",
        charactersIgnoringModifiers: "[",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_LeftBracket)))

    XCTAssertTrue(panel.performKeyEquivalent(with: normalModeHotkey))

    panel.processNormalModeKey(
      try keyEvent(keyCode: kVK_ANSI_RightBracket, characters: "]"))
    XCTAssertEqual(panel.normalModePending, "]")

    panel.processNormalModeKey(
      try keyEvent(keyCode: kVK_ANSI_T, characters: "t"))
    XCTAssertEqual(panel.normalModePending, "")
    XCTAssertEqual(coordinator.normalModeActions.map(\.0?.command), [.tabNext])
  }

  func testRepeatableBracketAppMappingRepeatsOnFinalKey() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .normal
    panel.normalModeMappings = Config.default.mode.compiledNormal

    panel.processNormalModeKey(
      try keyEvent(keyCode: kVK_ANSI_LeftBracket, characters: "["))
    for _ in 0..<4 {
      panel.processNormalModeKey(
        try keyEvent(keyCode: kVK_ANSI_A, characters: "a"))
    }

    XCTAssertEqual(
      coordinator.normalModeActions.map(\.0?.command),
      [.appPrev, .appPrev, .appPrev, .appPrev])
    XCTAssertEqual(
      panel.normalModeRepeatAnchor,
      NormalModeInterpreter.canonicalizeMappingKey("[a"))
  }

  func testEscapeCancelsRepeatableBracketTabSequenceSoTrailingTCreatesNewTab() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .normal
    panel.normalModeMappings = Config.default.mode.compiledNormal

    // `]t<esc>t`: switch tab, cancel repeat anchor silently (no `app cancel`), create new tab.
    panel.processNormalModeKey(try keyEvent(keyCode: kVK_ANSI_RightBracket, characters: "]"))
    panel.processNormalModeKey(try keyEvent(keyCode: kVK_ANSI_T, characters: "t"))
    panel.processNormalModeKey(try keyEvent(keyCode: kVK_Escape, characters: "\u{1b}"))
    panel.processNormalModeKey(try keyEvent(keyCode: kVK_ANSI_T, characters: "t"))

    XCTAssertEqual(
      coordinator.normalModeActions.compactMap(\.0?.command),
      [.tabNext, .tabNew])
    XCTAssertEqual(panel.normalModePending, "")
    XCTAssertNil(panel.normalModeRepeatAnchor)

    // `]<esc>t`: cancel half-typed prefix silently, then `t` creates a new tab.
    coordinator.normalModeActions.removeAll()
    panel.processNormalModeKey(try keyEvent(keyCode: kVK_ANSI_RightBracket, characters: "]"))
    panel.processNormalModeKey(try keyEvent(keyCode: kVK_Escape, characters: "\u{1b}"))
    panel.processNormalModeKey(try keyEvent(keyCode: kVK_ANSI_T, characters: "t"))

    XCTAssertEqual(
      coordinator.normalModeActions.compactMap(\.0?.command),
      [.tabNew])
    XCTAssertEqual(panel.normalModePending, "")
    XCTAssertNil(panel.normalModeRepeatAnchor)
  }

  func testKeyWindowFallbackKeepsExplicitEscapeMappingInNormalMode() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .normal
    panel.normalModeMappings = CompiledMappings([
      ModeMapping(key: "escape", action: .flashCommand(.scroll(.top)))
    ])

    let event = try keyEvent(keyCode: kVK_Escape, characters: "\u{1b}")

    XCTAssertTrue(panel.performKeyEquivalent(with: event))
    XCTAssertEqual(coordinator.normalModeActions.map(\.0?.command), [.scroll(.top)])
  }

  /// NORMAL's default Escape is `app cancel`, on the key-window path too.
  func testKeyWindowFallbackRunsTheAppsCancelOnEscapeByDefault() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .normal
    panel.normalModeMappings = Config.default.mode.compiledNormal

    let event = try keyEvent(keyCode: kVK_Escape, characters: "\u{1b}")

    XCTAssertTrue(panel.performKeyEquivalent(with: event))
    XCTAssertEqual(coordinator.normalModeActions.map(\.0?.command), [.appCancel])
  }

  func testKeyWindowFallbackConsumesUnmappedModifierChordByDefault() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .normal
    panel.normalModeMappings = Config.default.mode.compiledNormal

    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [.command],
        timestamp: 0,
        windowNumber: panel.windowNumber,
        context: nil,
        characters: "'",
        charactersIgnoringModifiers: "'",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_Quote)))

    XCTAssertTrue(panel.performKeyEquivalent(with: event))
    XCTAssertEqual(panel.normalModePending, "")
    XCTAssertTrue(coordinator.normalModeActions.isEmpty)
  }

  func testKeyWindowFallbackKeepsExplicitShiftMappingInNormalMode() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .normal
    panel.normalModeMappings =
      ConfigLoader.parse(
        """
        [mode.normal.mappings]
        "A" = ["flash", "mode", "insert"]
        """
      ).mode.compiledNormal

    let event = try keyEvent(
      keyCode: kVK_ANSI_A,
      characters: "A",
      charactersIgnoringModifiers: "a",
      modifierFlags: [.shift])

    XCTAssertTrue(panel.performKeyEquivalent(with: event))
    XCTAssertEqual(coordinator.normalModeActions.map(\.0?.command), [.insertMode])
  }

  func testNormalModeConsumesDeadKeyEventWithoutCharacters() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .normal
    panel.normalModeMappings = Config.default.mode.compiledNormal

    let deadKey = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [],
        timestamp: 0,
        windowNumber: panel.windowNumber,
        context: nil,
        characters: "",
        charactersIgnoringModifiers: "",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_Quote)))

    XCTAssertTrue(panel.performKeyEquivalent(with: deadKey))
    XCTAssertEqual(panel.normalModePending, "")
    XCTAssertTrue(coordinator.normalModeActions.isEmpty)
  }

  func testActiveWindowBorderLocalRectKeepsStrokeInsideWindow() {
    let local = OverlayPanel.activeWindowBorderLocalRect(
      targetFrame: CGRect(x: 100, y: 80, width: 500, height: 300),
      panelFrame: CGRect(x: 40, y: 20, width: 800, height: 600),
      lineWidth: 2)

    // Path inset by `lineWidth` (=2) so the stroke band (centered on the
    // path, lineWidth/2 outside + lineWidth/2 inside) sits one full
    // line-width inside the target frame. Target's left edge in
    // panel-local is 100-40 = 60; the stroke's outer pixel lands at 61,
    // never at 60, so a window flush against a screen boundary can't
    // leak the border onto an adjacent display.
    XCTAssertEqual(local, CGRect(x: 62, y: 62, width: 496, height: 296))
    XCTAssertEqual(local.minX - 1, 61)
    XCTAssertEqual(local.minY - 1, 61)
    XCTAssertEqual(local.maxX + 1, 559)
    XCTAssertEqual(local.maxY + 1, 359)
  }

  func testActiveWindowBorderLocalRectClampsToZeroForTinyWindows() {
    let local = OverlayPanel.activeWindowBorderLocalRect(
      targetFrame: CGRect(x: 0, y: 0, width: 1, height: 1),
      panelFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
      lineWidth: 2)

    XCTAssertEqual(local.width, 0)
    XCTAssertEqual(local.height, 0)
  }

  func testActiveWindowBorderSharesOuterEdgeRegardlessOfWidth() {
    // The stroke's OUTER edge must sit at the same position whether the border
    // is 1px (normal) or 3px (insert) — only the inner edge grows. The stroke is
    // centered on the path, so the outer edge is `path-inset − lineWidth/2`.
    let target = CGRect(x: 100, y: 80, width: 500, height: 300)
    let panel = CGRect(x: 40, y: 20, width: 800, height: 600)
    let thin = OverlayPanel.activeWindowBorderLocalRect(
      targetFrame: target, panelFrame: panel, lineWidth: 1)
    let thick = OverlayPanel.activeWindowBorderLocalRect(
      targetFrame: target, panelFrame: panel, lineWidth: 3)
    XCTAssertEqual(thin.minX - 0.5, thick.minX - 1.5, accuracy: 0.001)
    XCTAssertEqual(thin.minY - 0.5, thick.minY - 1.5, accuracy: 0.001)
    XCTAssertEqual(thin.maxX + 0.5, thick.maxX + 1.5, accuracy: 0.001)
    XCTAssertEqual(thin.maxY + 0.5, thick.maxY + 1.5, accuracy: 0.001)
  }

  func testActiveWindowBorderIsStrokedInTheStyleOfTheBadgeShown() {
    let panel = OverlayPanel()
    defer {
      panel.setActiveWindowBorder(around: nil)
      panel.setModeSurface(
        .init(label: "NORMAL", style: .normal, barVisible: false, capturesInput: false))
    }
    panel.setModeSurface(
      .init(label: "NORMAL", style: .normal, barVisible: false, capturesInput: false))
    let window = CGRect(x: 10, y: 10, width: 300, height: 200)
    panel.setActiveWindowBorder(around: window)
    XCTAssertEqual(panel.activeWindowBorderLayer.strokeColor, OverlayPanel.nordAuroraGreenCG)
    XCTAssertEqual(panel.activeWindowBorderLayer.lineWidth, 1)

    // A badge change re-strokes the shown border at once, including the
    // command surface, which never goes through the border's own update path.
    panel.setModeSurface(
      .init(label: "INSERT", style: .insert, barVisible: false, capturesInput: false))
    XCTAssertEqual(panel.activeWindowBorderFrame, window)
    XCTAssertEqual(panel.activeWindowBorderLayer.strokeColor, OverlayPanel.nordFrost2CG)
    XCTAssertEqual(panel.activeWindowBorderLayer.lineWidth, 2)
    XCTAssertGreaterThan(panel.activeWindowBorderLayer.shadowOpacity, 0)
    panel.setModeSurface(
      .init(label: "COMMAND", style: .command, barVisible: false, capturesInput: false))
    XCTAssertEqual(panel.activeWindowBorderLayer.strokeColor, OverlayPanel.nordAuroraPurpleCG)
    XCTAssertEqual(panel.activeWindowBorderLayer.shadowOpacity, 0)

    // A hidden border stays hidden across badge changes.
    panel.setActiveWindowBorder(around: nil)
    panel.setModeSurface(
      .init(label: "NORMAL", style: .normal, barVisible: false, capturesInput: false))
    XCTAssertNil(panel.activeWindowBorderFrame)
    XCTAssertNil(panel.activeWindowBorderLayer.path)
  }

  func testActiveWindowBorderStaysBehindCommandAndCandidateLayers() {
    let panel = OverlayPanel()
    panel.setActiveWindowBorder(around: CGRect(x: 0, y: 0, width: 100, height: 100))
    var layers: [CALayer] = [panel.commandPromptLayer, panel.candidateFinderResultsLayer]

    panel.appendActiveWindowBorderLayerIfNeeded(to: &layers)

    XCTAssertTrue(layers[0] === panel.activeWindowBorderLayer)
    XCTAssertTrue(layers[1] === panel.commandPromptLayer)
    XCTAssertTrue(layers[2] === panel.candidateFinderResultsLayer)
  }

  func testModeBadgeWidthUsesLongestConfiguredLabel() {
    let compact = OverlayPanel.modeBadgeWidth(
      labels: Config.Mode.Labels(normal: "N", insert: "I", command: "C", terminal: "T"),
      currentText: "N",
      fontSize: 12)
    let full = OverlayPanel.modeBadgeWidth(
      labels: Config.Mode.Labels(normal: "NORMAL", insert: "INSERT", command: "COMMAND"),
      currentText: "NORMAL",
      fontSize: 12)

    XCTAssertLessThan(compact, full)
  }

  func testCandidateFinderResultsHeightHugsLineCount() {
    let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    let rowHeight = OverlayPanel.candidateFinderResultRowHeight(font: font)
    let lineSpacing: CGFloat = 2

    let single = OverlayPanel.candidateFinderResultsHeight(
      lineCount: 1, font: font, lineSpacing: lineSpacing)
    XCTAssertEqual(single, rowHeight)

    let ten = OverlayPanel.candidateFinderResultsHeight(
      lineCount: 10, font: font, lineSpacing: lineSpacing)
    // 10 line heights + 9 inter-line gaps (no trailing gap).
    XCTAssertEqual(ten, rowHeight * 10 + lineSpacing * 9)

    // No silent inflation: the value never exceeds the exact-fit
    // formula, which is what fixes the empty band below the last row.
    XCTAssertEqual(
      OverlayPanel.candidateFinderResultsHeight(
        lineCount: 0, font: font, lineSpacing: lineSpacing),
      rowHeight)
  }

  /// Bug 8 regression: rapid keys swallowed by the tap while the command bar is
  /// opening (`SpeculativeTapMode.command`, before `NSTextField`'s field editor
  /// attaches) update, backspace, submit, or cancel the prompt instead of being
  /// dropped.
  func testTapBufferedCommandLineKeysFeedPromptBeforeEditorAttaches() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .commandLine
    panel.commandLineText = ":"
    panel.commandLineCursorIndex = 1
    defer { panel.inputMode = .passive }

    XCTAssertTrue(panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_ANSI_Q, characters: "q")))
    XCTAssertEqual(coordinator.updatedCommandLines.count, 1)
    XCTAssertEqual(coordinator.updatedCommandLines.first?.0, ":q")
    XCTAssertEqual(coordinator.updatedCommandLines.first?.1, 2)

    panel.commandLineText = ":q"
    panel.commandLineCursorIndex = 2
    XCTAssertTrue(
      panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_Delete, characters: "\u{7f}")))
    XCTAssertEqual(coordinator.updatedCommandLines.last?.0, ":")
    XCTAssertEqual(coordinator.updatedCommandLines.last?.1, 1)

    panel.commandLineText = ":quit"
    panel.commandLineCursorIndex = 5
    XCTAssertTrue(panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_Return, characters: "\r")))
    XCTAssertEqual(coordinator.submittedCommands, [":quit"])

    XCTAssertTrue(
      panel.handleTapCapturedKey(try keyEvent(keyCode: kVK_Escape, characters: "\u{1b}")))
    XCTAssertEqual(coordinator.cancelledCommandLineCount, 1)
  }

  func testCommandDigitsJumpDirectlyToFlashlightRow() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .commandLine
    panel.commandLineText = "flashlight "
    panel.commandLineCursorIndex = 11
    defer { panel.inputMode = .passive }

    panel.keyDown(
      with: try keyEvent(keyCode: kVK_ANSI_1, characters: "1", modifierFlags: [.command]))
    panel.keyDown(
      with: try keyEvent(keyCode: kVK_ANSI_4, characters: "4", modifierFlags: [.command]))
    panel.keyDown(
      with: try keyEvent(keyCode: kVK_ANSI_9, characters: "9", modifierFlags: [.command]))
    XCTAssertEqual(coordinator.commandLineSelectedIndices, [0, 3, 8])
  }

  func testSearchModeRoutesCmdLabelPickAndShiftTab() throws {
    let panel = OverlayPanel()
    let coordinator = SpyOverlayCoordinator()
    panel.coordinator = coordinator
    panel.inputMode = .hints
    panel.hintKeyRoute = .search
    defer { panel.inputMode = .passive }

    panel.keyDown(
      with: try keyEvent(keyCode: kVK_Tab, characters: "\t", modifierFlags: [.shift]))
    panel.keyDown(
      with: try keyEvent(keyCode: kVK_ANSI_S, characters: "s", modifierFlags: [.command]))
    XCTAssertEqual(coordinator.searchCommands, [.step(-1), .pickLabel("s")])
  }

}

private func keyEvent(
  keyCode: Int,
  characters: String,
  charactersIgnoringModifiers: String? = nil,
  modifierFlags: NSEvent.ModifierFlags = []
) throws -> NSEvent {
  try XCTUnwrap(
    NSEvent.keyEvent(
      with: .keyDown,
      location: .zero,
      modifierFlags: modifierFlags,
      timestamp: 0,
      windowNumber: 0,
      context: nil,
      characters: characters,
      charactersIgnoringModifiers: charactersIgnoringModifiers ?? characters,
      isARepeat: false,
      keyCode: UInt16(keyCode)))
}

private final class SpyOverlayCoordinator: OverlayCoordinator {
  var lastFocusedApplicationPID: pid_t? { nil }
  var commandLineSelectionDeltas: [Int] = []
  var commandLineSelectedIndices: [Int] = []
  var insertSelectionCount = 0
  var submittedCommands: [String] = []
  var updatedCommandLines: [(String, Int)] = []
  var cancelledCommandLineCount = 0
  var mappingEventsToHandle = 0
  var normalModeActions: [(MappingCommand?, Int)] = []
  var cancelCount = 0
  var gridCommands: [MouseGridKeyCommand] = []
  var committedPrefixes: [String] = []
  var pointerCommands: [PointerModeCommand] = []
  var searchCommands: [HintSearchCommand] = []
  var bigramCommands: [HintBigramCommand] = []
  var confirmations: [Bool] = []
  var windowSwitcherCommands: [WindowSwitcherKeyCommand] = []
  func overlayDidCancel() { cancelCount += 1 }
  func overlayDidCancelByPointer(_ intent: OverlayPointerIntent) {}
  func overlayDidCommit(prefix: String, clickModifiers: ClickModifiers) {
    committedPrefixes.append(prefix)
  }
  func overlayDidPointer(_ command: PointerModeCommand) { pointerCommands.append(command) }
  func overlayDidSearch(_ command: HintSearchCommand, clickModifiers: ClickModifiers) {
    searchCommands.append(command)
  }
  func overlayDidBigram(_ command: HintBigramCommand) { bigramCommands.append(command) }
  func overlayDidGrid(_ command: MouseGridKeyCommand) { gridCommands.append(command) }
  func overlayDidConfirm(accepted: Bool) { confirmations.append(accepted) }
  func overlayDidUpdatePrefix(_ prefix: String) {}
  func overlayDidHandleNormalMode(_ action: MappingCommand?, repeatCount: Int) {
    if action != nil {
      normalModeActions.append((action, repeatCount))
    }
  }
  func handleLeaderHoldKeyDown(_ event: NSEvent) -> Bool { false }
  func handleLeaderKeyUp(_ event: NSEvent) -> Bool { false }
  func overlayDidHandleMapping(_ event: NSEvent) -> Bool {
    guard mappingEventsToHandle > 0 else { return false }
    mappingEventsToHandle -= 1
    return true
  }
  func overlayDidCancelCommandLine() { cancelledCommandLineCount += 1 }
  func overlayDidUpdateCommandLine(
    _ command: String,
    cursorIndex: Int,
    resetSelection: Bool
  ) {
    updatedCommandLines.append((command, cursorIndex))
  }
  func overlayDidMoveCommandLineSelection(_ delta: Int) -> Bool {
    commandLineSelectionDeltas.append(delta)
    return true
  }
  func overlayDidInsertCommandLineSelection() -> Bool {
    insertSelectionCount += 1
    return true
  }
  func overlayDidSubmitCommandLine(_ command: String) {
    submittedCommands.append(command)
  }
  func overlayDidForceSubmitCommandLineSelection() {}
  func overlayDidSelectCommandLineIndex(_ index: Int) -> Bool {
    commandLineSelectedIndices.append(index)
    return true
  }
  func overlayExpandFlashlightAlias(
    _ text: String,
    cursorIndex: Int
  ) -> (text: String, cursorIndex: Int)? {
    nil
  }
}

/// The command line only shows a caret while its panel holds the key window.
/// Activation is asynchronous, so a short recovery ladder covers the gap —
/// these cover the two ways that ladder used to fail.
final class CommandLineKeyRecoveryTests: XCTestCase {
  func testTheLadderAdvancesThroughEscalatingDelays() {
    let delays = (0..<OverlayPanel.commandLineKeyRecoveryDelaysMs.count).map {
      OverlayPanel.commandLineKeyRecoveryDelayMs(afterAttempt: $0)
    }
    XCTAssertEqual(delays, [30, 80, 160, 320, 640])
  }

  func testTheLadderIsExhaustedInsteadOfLoopingForever() {
    // The regression: every retry restarted the ladder, so only its first rung
    // ever fired and the command line retried every 30 ms for seconds.
    let count = OverlayPanel.commandLineKeyRecoveryDelaysMs.count
    XCTAssertNil(OverlayPanel.commandLineKeyRecoveryDelayMs(afterAttempt: count))
    XCTAssertNil(OverlayPanel.commandLineKeyRecoveryDelayMs(afterAttempt: count + 40))
  }

  func testANegativeAttemptCountCannotRearmTheLadder() {
    XCTAssertNil(OverlayPanel.commandLineKeyRecoveryDelayMs(afterAttempt: -1))
  }

  func testTheLadderIsBoundedInTotalWaiting() {
    XCTAssertLessThan(OverlayPanel.commandLineKeyRecoveryDelaysMs.reduce(0, +), 2_000)
  }

  func testTheWorkspaceFrontmostAppIsTheActivationSource() {
    XCTAssertEqual(
      OverlayPanel.activationSourcePID(
        workspaceFrontPID: 4242, lastNonFlashPID: 77, currentPID: 5),
      4242)
  }

  func testTheLastFocusedAppTakesOverWhenTheFrontmostPointerNamesFlash() {
    // The regression: `activate(from:)` was skipped whenever the frontmost
    // pointer reported Flash — stale or not — which is exactly the state the
    // ladder could not recover from.
    XCTAssertEqual(
      OverlayPanel.activationSourcePID(
        workspaceFrontPID: 5, lastNonFlashPID: 77, currentPID: 5),
      77)
  }

  func testTheLastFocusedAppTakesOverWhenThereIsNoFrontmostPointer() {
    XCTAssertEqual(
      OverlayPanel.activationSourcePID(
        workspaceFrontPID: nil, lastNonFlashPID: 77, currentPID: 5),
      77)
  }

  func testThereIsNoActivationSourceWhenOnlyFlashIsKnown() {
    XCTAssertNil(
      OverlayPanel.activationSourcePID(
        workspaceFrontPID: 5, lastNonFlashPID: 5, currentPID: 5))
    XCTAssertNil(
      OverlayPanel.activationSourcePID(
        workspaceFrontPID: nil, lastNonFlashPID: nil, currentPID: 5))
  }
}

final class CommandLineKeyResignTests: XCTestCase {
  func testLateHandoffRecapturesOnlyTheSameOpenCommandLine() {
    func recovers(
      generation: UInt64 = 7,
      mode: OverlayInputMode = .commandLine,
      laidOut: Bool = true,
      visible: Bool = true,
      focused: Bool = false,
      otherFlashWindowIsKey: Bool = false
    ) -> Bool {
      OverlayPanel.shouldRecoverCommandLineFocus(
        scheduledGeneration: generation,
        currentGeneration: 7,
        inputMode: mode,
        fieldIsLaidOut: laidOut,
        panelIsVisible: visible,
        holdsKeyboardFocus: focused,
        otherFlashWindowIsKey: otherFlashWindowIsKey)
    }

    XCTAssertTrue(recovers())
    XCTAssertFalse(recovers(generation: 6))
    XCTAssertFalse(recovers(mode: .passive))
    XCTAssertFalse(recovers(laidOut: false))
    XCTAssertFalse(recovers(visible: false))
    XCTAssertFalse(recovers(focused: true))
    XCTAssertFalse(recovers(otherFlashWindowIsKey: true))
  }
}

/// The regression: NORMAL capture's `NSApp.deactivate()`, which this macOS
/// ignores, resigned the panel but left it as AppKit's key window while the
/// app stayed active. Every `makeKey` then returned early, so a command line
/// opened right after had no caret through the whole recovery ladder (the
/// live log: `is_key=false app_key_is_self=true app_active=true` on all five
/// attempts, then `key_recovery_exhausted`). That state, and only that one,
/// is repaired before asking for key.
final class CommandLineStaleKeyWindowTests: XCTestCase {
  func testAnActiveAppNamingTheUnkeyedPanelItsKeyWindowIsStale() {
    XCTAssertTrue(
      OverlayPanel.keyWindowIsStale(appActive: true, appKeyWindowIsSelf: true, isKeyWindow: false))
    XCTAssertFalse(
      OverlayPanel.keyWindowIsStale(appActive: true, appKeyWindowIsSelf: true, isKeyWindow: true),
      "really key: nothing to repair")
    XCTAssertFalse(
      OverlayPanel.keyWindowIsStale(
        appActive: false, appKeyWindowIsSelf: false, isKeyWindow: false),
      "activation still landing is the ladder's case, not a stale window")
    XCTAssertFalse(
      OverlayPanel.keyWindowIsStale(appActive: true, appKeyWindowIsSelf: false, isKeyWindow: false),
      "another Flash window is key")
  }
}

/// The command line's caret is armed by restarting the field editor's blink
/// timer, which only takes effect if AppKit considers the panel key at that
/// instant. The panel does not receive `becomeKey`, so the arming is repeated
/// on later turns rather than left to a notification that never arrives.
final class CommandLineCaretRearmTests: XCTestCase {
  func testTheCaretIsRearmedOnTheNextTurnAndOncePastAHandoff() {
    XCTAssertEqual(OverlayPanel.commandLineCaretRearmDelaysMs, [0, 80])
  }

  func testTheRearmIsAFixedListRatherThanARetryLoop() {
    // Arming is idempotent and there is no state to poll for, so this must
    // stay a short fixed schedule. An unbounded ladder here is what spun the
    // main thread for seconds in the key-recovery path.
    XCTAssertLessThanOrEqual(OverlayPanel.commandLineCaretRearmDelaysMs.count, 3)
    XCTAssertEqual(
      OverlayPanel.commandLineCaretRearmDelaysMs.sorted(),
      OverlayPanel.commandLineCaretRearmDelaysMs)
    XCTAssertLessThan(OverlayPanel.commandLineCaretRearmDelaysMs.reduce(0, +), 500)
  }

  func testTheFirstRearmRunsOnTheVeryNextTurn() {
    XCTAssertEqual(OverlayPanel.commandLineCaretRearmDelaysMs.first, 0)
  }
}

/// The command line has exactly one caret: its text field's own AppKit
/// insertion point. A Flash-drawn caret layer beside it blinked out of phase
/// and in a different style.
final class CommandLineSingleCaretTests: XCTestCase {
  func testThePromptDrawsNoCaretOfItsOwn() {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    defer { panel.orderOut(nil) }
    panel.displayCommandLine(":hel")

    XCTAssertEqual(panel.commandPromptLayer.sublayers ?? [], [panel.commandPromptLabel])
  }
}

extension SpyOverlayCoordinator: OverlayWindowSwitching {
  func overlayDidSwitchWindow(_ command: WindowSwitcherKeyCommand) {
    windowSwitcherCommands.append(command)
  }
}

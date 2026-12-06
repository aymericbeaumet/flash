import XCTest

@testable import flash

/// The keyboard tap's swallow decision is the single most security-sensitive
/// branch in the input path: get it wrong in one direction and NORMAL leaks
/// keys to the focused app; wrong in the other and INSERT (or a command-line
/// field) goes deaf. These pin the full mode × input-mode matrix.
final class KeyboardCaptureTapTests: XCTestCase {
  func testNormalModeSwallowsBareAndHintInput() {
    XCTAssertTrue(KeyboardCaptureTap.shouldSwallow(flashMode: .normal, inputMode: .normal))
    XCTAssertTrue(KeyboardCaptureTap.shouldSwallow(flashMode: .normal, inputMode: .hints))
  }

  func testNormalModeNeverSwallowsKeyWindowSurfaces() {
    // The command line owns the key window and types into its own field — the
    // tap must pass it through untouched.
    XCTAssertFalse(KeyboardCaptureTap.shouldSwallow(flashMode: .normal, inputMode: .commandLine))
  }

  func testNativeSurfacePassesUnmappedInputButSwallowsMappings() {
    for flashMode: FlashMode in [.normal, .insert] {
      for inputMode: OverlayInputMode in [.normal, .passive, .commandLine] {
        XCTAssertEqual(
          decide(flashMode: flashMode, inputMode: inputMode, nativeSurfaceSuspended: true),
          .swallowIfNativeSurfaceKeyIsMapped)
      }
    }
  }

  /// The regression: with the About window key, a NORMAL mapping still ran,
  /// so closing it (`x`, `:q`, `ctrl+w q`) closed the app behind it. A key
  /// About window is a normal window: it gets every key.
  func testAKeyAboutWindowGetsEveryKey() {
    for flashMode: FlashMode in [.normal, .insert] {
      for chord in [false, true] {
        XCTAssertEqual(
          decide(
            flashMode: flashMode, inputMode: .normal, chord: chord, aboutWindowVisible: true,
            aboutOwns: true),
          .pass)
      }
    }
  }

  /// The pure decision over the whole state table: NORMAL swallows every key,
  /// INSERT only a modified chord a mapping claims, a hint session every key
  /// in either base mode, a terminal popup nothing.
  func testTapDecisionTable() {
    XCTAssertEqual(decide(flashMode: .normal, inputMode: .normal), .swallow)
    XCTAssertEqual(decide(flashMode: .normal, inputMode: .normal, chord: true), .swallow)
    XCTAssertEqual(decide(flashMode: .normal, inputMode: .commandLine), .pass)
    XCTAssertEqual(decide(flashMode: .insert, inputMode: .passive), .pass)
    XCTAssertEqual(
      decide(flashMode: .insert, inputMode: .passive, chord: true), .swallowIfInsertChordIsMapped)
    for flashMode: FlashMode in [.normal, .insert] {
      XCTAssertEqual(decide(flashMode: flashMode, inputMode: .hints), .swallow)
      XCTAssertEqual(decide(flashMode: flashMode, inputMode: .hints, terminal: true), .pass)
    }
    // The About window yields to a hint session over it: an open hint session
    // keeps every key even while the window is shown.
    XCTAssertEqual(
      decide(flashMode: .normal, inputMode: .hints, aboutWindowVisible: true, aboutOwns: false),
      .swallow)
    // Shown but not owning (activation in flight): INSERT stays transparent.
    XCTAssertEqual(
      decide(
        flashMode: .insert, inputMode: .passive, chord: true, aboutWindowVisible: true,
        aboutOwns: false),
      .pass)
  }

  /// A bare Escape closes a shown hover preview in either base mode; the
  /// command line and a hint session keep their own Escape.
  func testEscapeClosesAHoverPreview() {
    for flashMode: FlashMode in [.normal, .insert] {
      let inputMode: OverlayInputMode = flashMode == .normal ? .normal : .passive
      XCTAssertEqual(
        decide(flashMode: flashMode, inputMode: inputMode, escape: true, preview: true),
        .closeEphemeralPopup)
      XCTAssertNotEqual(
        decide(flashMode: flashMode, inputMode: inputMode, escape: true, preview: false),
        .closeEphemeralPopup)
    }
    XCTAssertEqual(
      decide(flashMode: .normal, inputMode: .commandLine, escape: true, preview: true), .pass)
    XCTAssertEqual(
      decide(flashMode: .insert, inputMode: .hints, escape: true, preview: true), .swallow)
    XCTAssertEqual(
      decide(flashMode: .normal, inputMode: .normal, escape: true, preview: true, terminal: true),
      .pass)
  }

  private func decide(
    flashMode: FlashMode, inputMode: OverlayInputMode, chord: Bool = false,
    escape: Bool = false, preview: Bool = false,
    terminal: Bool = false, aboutWindowVisible: Bool = false, aboutOwns: Bool = false,
    nativeSurfaceSuspended: Bool = false, dockView: Bool = false
  ) -> KeyboardCaptureTap.Decision {
    KeyboardCaptureTap.decide(
      isTerminal: terminal, flashMode: flashMode, inputMode: inputMode,
      aboutWindowVisible: aboutWindowVisible, aboutWindowOwnsKeyboard: aboutOwns,
      nativeSurfaceSuspended: nativeSurfaceSuspended, isModifiedChord: chord,
      isBareEscape: escape, ephemeralPopupShown: preview, dockViewShown: dockView)
  }

  /// While Mission Control or App Exposé is up, NORMAL keeps the keys it
  /// maps (`f` labels the Dock's view) and lets the rest reach the Dock:
  /// Escape closes Mission Control. A hint
  /// session still owns every key, and INSERT is unchanged.
  func testMissionControlGetsTheKeysNormalLeavesAlone() {
    for chord in [false, true] {
      XCTAssertEqual(
        decide(flashMode: .normal, inputMode: .normal, chord: chord, dockView: true),
        .swallowIfNativeSurfaceKeyIsMapped)
      XCTAssertEqual(
        decide(flashMode: .normal, inputMode: .normal, chord: chord, dockView: false), .swallow)
    }
    XCTAssertEqual(
      decide(flashMode: .normal, inputMode: .normal, escape: true, dockView: true),
      .swallowIfNativeSurfaceKeyIsMapped)
    XCTAssertEqual(decide(flashMode: .normal, inputMode: .hints, dockView: true), .swallow)
    XCTAssertEqual(decide(flashMode: .insert, inputMode: .passive, dockView: true), .pass)
    XCTAssertEqual(
      decide(flashMode: .insert, inputMode: .passive, chord: true, dockView: true),
      .swallowIfInsertChordIsMapped)
  }

  func testInsertModeSwallowsOnlyForAHintSession() {
    // INSERT is invisible to the tap — keys flow straight to the focused app —
    // until a hint session opens over it: the labels must reach the hints.
    for inputMode: OverlayInputMode in [.passive, .normal, .commandLine] {
      XCTAssertFalse(
        KeyboardCaptureTap.shouldSwallow(flashMode: .insert, inputMode: inputMode),
        "insert mode should not swallow (inputMode=\(inputMode))")
    }
    XCTAssertTrue(KeyboardCaptureTap.shouldSwallow(flashMode: .insert, inputMode: .hints))
  }

  /// Secure input (a focused password field) hides keys from the tap, so a
  /// hint session opened under it takes the key window instead: typed labels
  /// then reach Flash, never the password field.
  func testASessionOpenedUnderSecureInputUsesTheKeyWindow() {
    XCTAssertEqual(
      KeyboardCaptureTap.sessionCapture(tapInstalled: true, secureInputEnabled: false), .tap)
    XCTAssertEqual(
      KeyboardCaptureTap.sessionCapture(tapInstalled: true, secureInputEnabled: true), .keyWindow)
    for secure in [false, true] {
      XCTAssertEqual(
        KeyboardCaptureTap.sessionCapture(tapInstalled: false, secureInputEnabled: secure),
        .keyWindow, "without a tap the key window is the only capture")
    }
    XCTAssertEqual(KeyboardCaptureTap.SessionCapture.keyWindow.rawValue, "key_window")
  }

  /// The overlay routes hint keys through the tap only for a tap session;
  /// NORMAL stays on the tap whatever the last session used.
  func testTheTapOwnsHintsOnlyForATapSession() {
    let panel = OverlayPanel()
    panel.keyboardCaptureActive = true
    defer { panel.inputMode = .passive }
    panel.inputMode = .hints
    panel.hintSessionCapture = .tap
    XCTAssertTrue(panel.tapCapturesInput)
    panel.hintSessionCapture = .keyWindow
    XCTAssertFalse(panel.tapCapturesInput)
    panel.inputMode = .normal
    XCTAssertTrue(panel.tapCapturesInput)
    panel.inputMode = .commandLine
    XCTAssertFalse(panel.tapCapturesInput)
    panel.keyboardCaptureActive = false
    panel.inputMode = .normal
    XCTAssertFalse(panel.tapCapturesInput)
  }

  func testPassiveInputNeverSwallows() {
    for flashMode: FlashMode in [.normal, .insert] {
      XCTAssertFalse(KeyboardCaptureTap.shouldSwallow(flashMode: flashMode, inputMode: .passive))
    }
  }
  /// A release whose press NORMAL swallowed must be swallowed too: a terminal
  /// running the Kitty keyboard protocol encodes releases to the pty, so a
  /// stray release types an escape sequence into whatever is running there.
  func testSwallowedPressesSwallowTheirReleases() {
    var keys = KeyboardCaptureTap.SwallowedKeys()
    XCTAssertTrue(keys.isEmpty)
    keys.press(45, swallowed: true)
    XCTAssertTrue(keys.releaseIsSwallowed(45))
    XCTAssertTrue(keys.isEmpty, "a release consumes its pairing")
    XCTAssertFalse(keys.releaseIsSwallowed(45), "a second release is not ours")
  }

  /// A press that reached the app keeps its release, or the app is left with a
  /// key it believes is still held.
  func testPassedPressesKeepTheirReleases() {
    var keys = KeyboardCaptureTap.SwallowedKeys()
    keys.press(45, swallowed: false)
    XCTAssertFalse(keys.releaseIsSwallowed(45))
    // Mode changes mid-keypress do not re-decide: pairing follows the press.
    keys.press(8, swallowed: true)
    keys.press(45, swallowed: false)
    XCTAssertFalse(keys.releaseIsSwallowed(45))
    XCTAssertTrue(keys.releaseIsSwallowed(8))
    XCTAssertTrue(keys.isEmpty)
  }

  /// A release the tap never saw (a timeout disable, secure input turning on,
  /// the hyper key's dropped key-up) leaves a stale pairing. The next press of
  /// that key decides afresh, and its pairing replaces the stale one: a press
  /// the app received owes the app its release.
  func testAPassedPressReplacesAStaleSwallowedPairing() {
    var keys = KeyboardCaptureTap.SwallowedKeys()
    keys.press(45, swallowed: true)
    keys.press(45, swallowed: false)
    XCTAssertFalse(keys.releaseIsSwallowed(45), "the app is owed this release")
    XCTAssertTrue(keys.isEmpty)
    keys.press(45, swallowed: false)
    keys.press(45, swallowed: true)
    XCTAssertTrue(keys.releaseIsSwallowed(45))
  }

  /// A held key's autorepeat follows its press, not the mode of the moment: a
  /// press the app received keeps repeating there, and a swallowed press keeps
  /// its repeats from the app, routed only while the mode still reads that
  /// key — `t` opened a tab and entered INSERT, so its repeats type nothing.
  func testAutorepeatFollowsItsPress() {
    typealias Tap = KeyboardCaptureTap
    let routed = Tap.KeyDownOutcome.swallow(route: true)
    XCTAssertEqual(Tap.keyDownOutcome(held: nil, isRepeat: false) { routed }, routed)
    XCTAssertEqual(Tap.keyDownOutcome(held: nil, isRepeat: false) { .pass }, .pass)
    XCTAssertEqual(
      Tap.keyDownOutcome(held: nil, isRepeat: true) { routed }, routed,
      "a repeat whose press predates the tap decides like a press")
    XCTAssertEqual(Tap.keyDownOutcome(held: false, isRepeat: true) { routed }, .pass)
    XCTAssertEqual(Tap.keyDownOutcome(held: true, isRepeat: true) { routed }, routed)
    XCTAssertEqual(Tap.keyDownOutcome(held: true, isRepeat: true) { .pass }, .swallow(route: false))
    XCTAssertEqual(
      Tap.keyDownOutcome(held: true, isRepeat: false) { .pass }, .pass,
      "a new press of a key with a stale pairing decides afresh")
  }

  /// A decision that already acted on the key — the Escape that closes a
  /// hover preview — swallows it without routing it, press and repeats
  /// alike: no flag has to remember to drop the next routed key.
  func testASpentKeyIsSwallowedWithoutBeingRouted() {
    typealias Tap = KeyboardCaptureTap
    let spent = Tap.KeyDownOutcome.swallow(route: false)
    XCTAssertEqual(Tap.keyDownOutcome(held: nil, isRepeat: false) { spent }, spent)
    XCTAssertEqual(Tap.keyDownOutcome(held: true, isRepeat: true) { spent }, spent)
  }

  /// When macOS disables the tap on timeout or user input, releases the tap
  /// missed while disabled would leave stale swallowed pairings behind;
  /// re-enabling discards them just like `setSuspended`.
  func testSystemDisableClearsSwallowedKeyPairings() throws {
    for disableType: CGEventType in [.tapDisabledByTimeout, .tapDisabledByUserInput] {
      let tap = KeyboardCaptureTap(
        shouldSwallow: { _ in .swallow(route: false) },
        handle: { _ in })
      let keyDown = try XCTUnwrap(
        CGEvent(keyboardEventSource: nil, virtualKey: 45, keyDown: true))
      let keyUp = try XCTUnwrap(
        CGEvent(keyboardEventSource: nil, virtualKey: 45, keyDown: false))
      XCTAssertFalse(tap.passes(.keyDown, keyDown), "press is swallowed and recorded")
      tap.handleSystemDisable(disableType)
      XCTAssertTrue(
        tap.passes(.keyUp, keyUp),
        "stale pairing cleared on \(disableType.rawValue) so release passes through")
    }
  }

  /// The 128-bit `KeyCodeBitset` tracks key codes across both 64-bit halves
  /// (0...63 and 64...127) with zero heap allocations, and `SwallowedKeys`
  /// still handles rare out-of-range synthetic codes safely.
  func testKeyCodeBitsetTracksBothHalvesAndOverflowCodes() {
    var keys = KeyboardCaptureTap.SwallowedKeys()
    for code: Int64 in [0, 1, 63, 64, 65, 126, 127, 200] {
      keys.press(code, swallowed: true)
      XCTAssertEqual(keys.heldDecision(code), true, "code=\(code)")
    }
    XCTAssertFalse(keys.isEmpty)
    keys.press(64, swallowed: false)
    XCTAssertEqual(keys.heldDecision(64), false)
    XCTAssertFalse(keys.releaseIsSwallowed(64))
    for code: Int64 in [0, 1, 63, 65, 126, 127, 200] {
      XCTAssertTrue(keys.releaseIsSwallowed(code), "code=\(code)")
      XCTAssertNil(keys.heldDecision(code), "code=\(code)")
    }
    XCTAssertTrue(keys.isEmpty)
  }

  /// Regression for the `i`+`a` mode-transition drop race: when `i` in NORMAL
  /// is swallowed to enter INSERT, a rapid `a` arriving in the same run-loop
  /// turn (before the deferred `handle` commits `.insert`) must pass straight
  /// to the focused app instead of being swallowed and dropped, while `i`'s
  /// own autorepeat and key-up remain swallowed.
  func testRapidInsertTransitionPassesFollowUpKeyInSameRunLoopTurn() throws {
    var flashMode: FlashMode = .normal
    var inputMode: OverlayInputMode = .normal
    var handledKeyCodes: [UInt16] = []
    let keyCodeI: CGKeyCode = 34
    let keyCodeA: CGKeyCode = 0

    var tapRef: KeyboardCaptureTap?
    let tap = KeyboardCaptureTap(
      shouldSwallow: { event in
        let decision = KeyboardCaptureTap.decide(
          isTerminal: false, flashMode: flashMode, inputMode: inputMode,
          aboutWindowVisible: false, aboutWindowOwnsKeyboard: false,
          nativeSurfaceSuspended: false, isModifiedChord: false,
          speculativeMode: tapRef?.speculativeMode)
        guard decision == .swallow else { return .pass }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        return .swallow(route: true, speculative: code == Int64(keyCodeI) ? .insert : nil)
      },
      handle: { event in
        handledKeyCodes.append(event.keyCode)
        if event.keyCode == UInt16(keyCodeI) {
          flashMode = .insert
          inputMode = .passive
        }
      })
    tapRef = tap

    let iDown = try XCTUnwrap(
      CGEvent(keyboardEventSource: nil, virtualKey: keyCodeI, keyDown: true))
    let iRepeat = try XCTUnwrap(
      CGEvent(keyboardEventSource: nil, virtualKey: keyCodeI, keyDown: true))
    iRepeat.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
    let iUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: keyCodeI, keyDown: false))
    let aDown = try XCTUnwrap(
      CGEvent(keyboardEventSource: nil, virtualKey: keyCodeA, keyDown: true))
    let aUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: keyCodeA, keyDown: false))

    XCTAssertFalse(tap.passes(.keyDown, iDown), "`i` is swallowed in NORMAL")
    XCTAssertEqual(
      tap.speculativeMode, .insert, "tap synchronously tracks in-flight INSERT entry")
    XCTAssertEqual(handledKeyCodes, [], "deferred handle has not run yet in this run-loop turn")

    // Follow-up `a` arrives BEFORE `handle(i)` runs: must pass straight to the app.
    XCTAssertTrue(
      tap.passes(.keyDown, aDown), "`a` passes to the app without waiting on main.async")
    // Autorepeat and release of `i` must still be swallowed.
    XCTAssertFalse(tap.passes(.keyDown, iRepeat), "held `i` repeat never leaks into the app")
    XCTAssertFalse(tap.passes(.keyUp, iUp), "`i` release stays paired with its swallowed press")
    XCTAssertTrue(tap.passes(.keyUp, aUp), "`a` release passes to the app")

    let drained = expectation(description: "deferred tap handler ran")
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 5)

    XCTAssertEqual(flashMode, .insert)
    XCTAssertEqual(
      handledKeyCodes, [UInt16(keyCodeI)], "only `i` was routed; `a` was never dropped")
    XCTAssertNil(tap.speculativeMode)
  }

  /// Bug 8 regression: INSERT -> NORMAL (`cmd+ctrl+[` followed rapidly by `j`)
  /// sets `speculativeMode = .normal` synchronously so `j` is captured in
  /// NORMAL instead of leaking to the focused app during the main-queue hop.
  func testRapidInsertToNormalChordCapturesFollowUpKeyInSameRunLoopTurn() throws {
    var flashMode: FlashMode = .insert
    var inputMode: OverlayInputMode = .passive
    var handledKeyCodes: [UInt16] = []
    let keyCodeBracket: CGKeyCode = 33
    let keyCodeJ: CGKeyCode = 38

    var tapRef: KeyboardCaptureTap?
    let tap = KeyboardCaptureTap(
      shouldSwallow: { event in
        let flags = event.flags
        let isChord =
          flags.contains(.maskCommand) || flags.contains(.maskControl)
          || flags.contains(.maskAlternate)
        let decision = KeyboardCaptureTap.decide(
          isTerminal: false, flashMode: flashMode, inputMode: inputMode,
          aboutWindowVisible: false, aboutWindowOwnsKeyboard: false,
          nativeSurfaceSuspended: false, isModifiedChord: isChord,
          speculativeMode: tapRef?.speculativeMode)
        switch decision {
        case .swallow:
          return .swallow(route: true)
        case .swallowIfInsertChordIsMapped:
          return event.getIntegerValueField(.keyboardEventKeycode) == Int64(keyCodeBracket)
            ? .swallow(route: true) : .pass
        default:
          return .pass
        }
      },
      handle: { event in
        handledKeyCodes.append(event.keyCode)
        if event.keyCode == UInt16(keyCodeBracket) {
          flashMode = .normal
          inputMode = .normal
        }
      },
      predictTransition: { event, _ in
        event.keyCode == UInt16(keyCodeBracket) ? .normal : nil
      })
    tapRef = tap

    let backToNormal = try XCTUnwrap(
      CGEvent(keyboardEventSource: nil, virtualKey: keyCodeBracket, keyDown: true))
    backToNormal.flags = [.maskCommand, .maskControl]
    let jDown = try XCTUnwrap(
      CGEvent(keyboardEventSource: nil, virtualKey: keyCodeJ, keyDown: true))

    XCTAssertFalse(tap.passes(.keyDown, backToNormal), "mapped INSERT chord is swallowed")
    XCTAssertEqual(tap.speculativeMode, .normal)
    XCTAssertFalse(
      tap.passes(.keyDown, jDown), "follow-up `j` is swallowed synchronously instead of leaking")

    let drained = expectation(description: "deferred handlers ran")
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 5)
    XCTAssertEqual(flashMode, .normal)
    XCTAssertEqual(handledKeyCodes, [UInt16(keyCodeBracket), UInt16(keyCodeJ)])
    XCTAssertNil(tap.speculativeMode)
  }

  /// Bug 8 regression: NORMAL -> COMMAND (`:` followed rapidly by `q`) sets
  /// `speculativeMode = .command` so `q` is swallowed and routed in FIFO order
  /// into the command prompt rather than leaking to the app behind Flash.
  func testRapidNormalToCommandTransitionBuffersFollowUpKeyInSameRunLoopTurn() throws {
    let flashMode: FlashMode = .normal
    var inputMode: OverlayInputMode = .normal
    var handledKeyCodes: [UInt16] = []
    let keyCodeColon: CGKeyCode = 41
    let keyCodeQ: CGKeyCode = 12

    var tapRef: KeyboardCaptureTap?
    let tap = KeyboardCaptureTap(
      shouldSwallow: { _ in
        let decision = KeyboardCaptureTap.decide(
          isTerminal: false, flashMode: flashMode, inputMode: inputMode,
          aboutWindowVisible: false, aboutWindowOwnsKeyboard: false,
          nativeSurfaceSuspended: false, isModifiedChord: false,
          speculativeMode: tapRef?.speculativeMode)
        return decision == .swallow ? .swallow(route: true) : .pass
      },
      handle: { event in
        handledKeyCodes.append(event.keyCode)
        if event.keyCode == UInt16(keyCodeColon) {
          inputMode = .commandLine
        }
      },
      predictTransition: { event, current in
        guard current != .command else { return nil }
        return event.keyCode == UInt16(keyCodeColon) ? .command : nil
      })
    tapRef = tap

    let colonDown = try XCTUnwrap(
      CGEvent(keyboardEventSource: nil, virtualKey: keyCodeColon, keyDown: true))
    colonDown.flags = .maskShift
    let qDown = try XCTUnwrap(
      CGEvent(keyboardEventSource: nil, virtualKey: keyCodeQ, keyDown: true))

    XCTAssertFalse(tap.passes(.keyDown, colonDown), "`:` is swallowed in NORMAL")
    XCTAssertEqual(tap.speculativeMode, .command)
    XCTAssertFalse(
      tap.passes(.keyDown, qDown), "`q` is swallowed under speculative .command instead of leaking")

    let drained = expectation(description: "deferred handlers ran")
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 5)
    XCTAssertEqual(inputMode, .commandLine)
    XCTAssertEqual(handledKeyCodes, [UInt16(keyCodeColon), UInt16(keyCodeQ)])
    XCTAssertNil(tap.speculativeMode)
  }

  /// Bug 8 regression: `speculativeTransition(for:currentMode:)` covers all
  /// four transitions (NORMAL->INSERT, INSERT->NORMAL, HYPER->INSERT,
  /// NORMAL/INSERT/HYPER->COMMAND) as well as one-shot/sticky layers and HOLD
  /// returning to INSERT.
  func testSpeculativeTransitionClassifierCoversAllFourTransitions() {
    XCTAssertEqual(
      AppDelegate.speculativeTransition(for: .flashCommand(.insertMode), currentMode: .normal),
      .insert)
    XCTAssertEqual(
      AppDelegate.speculativeTransition(
        for: .flashCommand(.insertMode), currentMode: .hyper(restoreTo: .normal)),
      .insert)
    XCTAssertNil(
      AppDelegate.speculativeTransition(for: .flashCommand(.insertMode), currentMode: .disabled))
    XCTAssertEqual(
      AppDelegate.speculativeTransition(for: .flashCommand(.normalMode), currentMode: .insert),
      .normal)
    XCTAssertEqual(
      AppDelegate.speculativeTransition(for: .flashCommand(.leaveMode), currentMode: .insert),
      .normal)
    XCTAssertEqual(
      AppDelegate.speculativeTransition(for: .flashCommand(.commandMode), currentMode: .normal),
      .command)
    XCTAssertEqual(
      AppDelegate.speculativeTransition(
        for: .flashCommand(.flashlight(query: nil, restoreMode: true)), currentMode: .insert),
      .command)
    XCTAssertEqual(
      AppDelegate.speculativeTransition(
        for: .flashCommand(.commandMode), currentMode: .hyper(restoreTo: .normal)),
      .command)
    XCTAssertNil(
      AppDelegate.speculativeTransition(for: .flashCommand(.leaveMode), currentMode: .normal))

    let stickyFromInsert = Mode.layer(LayerMode(name: "nav", sticky: true, restoreTo: .insert))
    let oneshotFromInsert = Mode.layer(LayerMode(name: "nav", sticky: false, restoreTo: .insert))
    let oneshotFromNormal = Mode.layer(LayerMode(name: "nav", sticky: false, restoreTo: .normal))
    let holdFromInsert = Mode.hold(.primary, restoreTo: .insert)
    XCTAssertEqual(
      AppDelegate.speculativeTransition(
        for: .flashCommand(.leaveMode), currentMode: stickyFromInsert),
      .insert)
    XCTAssertNil(
      AppDelegate.speculativeTransition(for: .flashCommand(.undo), currentMode: stickyFromInsert))
    XCTAssertEqual(
      AppDelegate.speculativeTransition(for: .flashCommand(.undo), currentMode: oneshotFromInsert),
      .insert)
    XCTAssertNil(
      AppDelegate.speculativeTransition(for: .flashCommand(.undo), currentMode: oneshotFromNormal))
    XCTAssertEqual(
      AppDelegate.speculativeTransition(
        for: .flashCommand(.leaveMode), currentMode: holdFromInsert),
      .insert)
  }

  func testSwitcherModifierHoldDetectionAndReleaseCallback() throws {
    XCTAssertEqual(
      KeyboardCaptureTap.switcherHoldMask(from: [.maskAlternate, .maskShift]),
      [.maskAlternate])
    XCTAssertEqual(
      KeyboardCaptureTap.switcherHoldMask(from: [.maskCommand, .maskControl]),
      [.maskCommand, .maskControl])
    XCTAssertNil(KeyboardCaptureTap.switcherHoldMask(from: [.maskShift]))

    XCTAssertFalse(
      KeyboardCaptureTap.switcherHoldReleased(
        requiredFlags: [.maskAlternate], currentFlags: [.maskAlternate, .maskShift]))
    XCTAssertTrue(
      KeyboardCaptureTap.switcherHoldReleased(
        requiredFlags: [.maskAlternate], currentFlags: [.maskShift]))
    XCTAssertTrue(
      KeyboardCaptureTap.switcherHoldReleased(
        requiredFlags: [.maskCommand, .maskAlternate], currentFlags: [.maskCommand]))

    let released = expectation(description: "switcher modifier release callback fired")
    let tap = KeyboardCaptureTap(
      shouldSwallow: { _ in .swallow(route: false) },
      handle: { _ in },
      handleSwitcherModifierReleased: { released.fulfill() })

    // Zero-overhead passthrough when hold is inactive.
    XCTAssertFalse(tap.switcherHoldActive)
    let inactiveFlags = try XCTUnwrap(CGEvent(source: nil))
    inactiveFlags.type = .flagsChanged
    inactiveFlags.flags = []
    XCTAssertTrue(tap.passes(.flagsChanged, inactiveFlags))

    // Arm with Option held: still holding Option does not fire; releasing it does.
    tap.setSwitcherHoldModifiers([.maskAlternate])
    XCTAssertTrue(tap.switcherHoldActive)

    let stillHeld = try XCTUnwrap(CGEvent(source: nil))
    stillHeld.type = .flagsChanged
    stillHeld.flags = [.maskAlternate]
    XCTAssertTrue(tap.passes(.flagsChanged, stillHeld))
    XCTAssertTrue(tap.switcherHoldActive)

    let releasedEvent = try XCTUnwrap(CGEvent(source: nil))
    releasedEvent.type = .flagsChanged
    releasedEvent.flags = []
    XCTAssertTrue(tap.passes(.flagsChanged, releasedEvent))
    XCTAssertFalse(tap.switcherHoldActive, "clears immediately upon release")
    wait(for: [released], timeout: 2)
  }

}

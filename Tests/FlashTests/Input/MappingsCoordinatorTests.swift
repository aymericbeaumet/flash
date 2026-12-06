import AppKit
import Carbon.HIToolbox
import XCTest

@testable import flash

final class MappingsCoordinatorTests: XCTestCase {
  /// Chords the tap or the key window hand over are the user's physical
  /// presses: a held `ctrl+e` repeating every few milliseconds scrolls on
  /// every repeat, and a chord Flash just posted into another app cannot be
  /// echoed back through them, so neither Carbon heuristic applies.
  func testPhysicalChordsAreNeitherDebouncedNorTakenForEchoes() throws {
    let coordinator = MappingsCoordinator()
    var fired: [MappingCommand] = []
    coordinator.start { fired.append($0) }
    var mode = Config.Mode()
    mode.all = [ModeMapping(key: "ctrl+e", action: .flashCommand(.normalMode))]
    mode.recompileMappings()
    coordinator.apply(mode: mode)
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
        windowNumber: 0, context: nil, characters: "e", charactersIgnoringModifiers: "e",
        isARepeat: false, keyCode: UInt16(kVK_ANSI_E)))
    XCTAssertTrue(coordinator.handle(event: event))
    XCTAssertTrue(coordinator.handle(event: event))
    XCTAssertEqual(fired.count, 2, "fast repeats of a physical chord both fire")
    coordinator.noteSyntheticKey(virtualKey: UInt32(kVK_ANSI_E), flags: .maskControl)
    XCTAssertTrue(coordinator.handle(event: event))
    XCTAssertEqual(fired.count, 3, "a physical press is never an echo")
  }

  /// A full-screen app that hides the menu bar owns every chord: suspension
  /// unregisters the whole Carbon set, a table applied meanwhile registers
  /// nothing, and resuming registers the current table again.
  func testSuspensionReleasesEveryChordUntilItResumes() {
    _ = NSApplication.shared
    let coordinator = MappingsCoordinator()
    coordinator.start { _ in }
    defer { coordinator.setSuspended(true) }
    let chord = "ctrl+alt+shift+cmd+f19"
    var mode = Config.Mode()
    mode.all = [ModeMapping(key: chord, action: .flashCommand(.normalMode))]
    mode.recompileMappings()
    coordinator.apply(mode: mode)
    coordinator.apply(scope: .normal)
    drainMain()
    let registered = coordinator.registeredHotkeys
    XCTAssertTrue(registered.contains(chord))

    coordinator.setSuspended(true)
    XCTAssertEqual(coordinator.registeredHotkeys, [])
    coordinator.apply(mode: mode)
    coordinator.apply(scope: .insert)
    coordinator.apply(scope: .normal)
    drainMain()
    XCTAssertEqual(coordinator.registeredHotkeys, [], "nothing registers while suspended")

    coordinator.setSuspended(false)
    XCTAssertEqual(coordinator.registeredHotkeys, registered)
  }

  /// The 2048-bit inline bitset matches `activeMappings` across every modifier
  /// combination and falls back cleanly for raw overflow virtual keys (>= 128).
  func testHasMappingBitsetMatchesActiveMappingTableAcrossModifiersAndOverflowKeys() {
    let coordinator = MappingsCoordinator()
    coordinator.start { _ in }
    var mode = Config.Mode()
    mode.all = [
      ModeMapping(key: "cmd+e", action: .flashCommand(.normalMode)),
      ModeMapping(key: "ctrl+shift+f12", action: .flashCommand(.undo)),
      ModeMapping(key: "cmd+alt+0x85", action: .flashCommand(.redo)),
    ]
    mode.normal = [
      ModeMapping(key: "ctrl+d", action: .flashCommand(.scroll(.halfPageDown)))
    ]
    mode.insert = [
      ModeMapping(key: "alt+k", action: .flashCommand(.tabNext))
    ]
    mode.recompileMappings()
    coordinator.apply(mode: mode)
    coordinator.apply(scope: .normal)

    XCTAssertTrue(coordinator.hasMapping(virtualKey: UInt32(kVK_ANSI_E), cgFlags: .maskCommand))
    XCTAssertFalse(
      coordinator.hasMapping(virtualKey: UInt32(kVK_ANSI_E), cgFlags: [.maskCommand, .maskShift]))
    XCTAssertTrue(
      coordinator.hasMapping(virtualKey: UInt32(kVK_F12), cgFlags: [.maskControl, .maskShift]))
    XCTAssertTrue(
      coordinator.hasMapping(virtualKey: 0x85, cgFlags: [.maskCommand, .maskAlternate]))
    XCTAssertFalse(
      coordinator.hasMapping(virtualKey: 0x86, cgFlags: [.maskCommand, .maskAlternate]))
    XCTAssertTrue(coordinator.hasMapping(virtualKey: UInt32(kVK_ANSI_D), cgFlags: .maskControl))
    XCTAssertFalse(coordinator.hasMapping(virtualKey: UInt32(kVK_ANSI_K), cgFlags: .maskAlternate))
    XCTAssertTrue(
      coordinator.hasMapping(
        virtualKey: UInt32(kVK_ANSI_K), cgFlags: .maskAlternate, in: .insert))

    coordinator.apply(scope: .insert)
    XCTAssertFalse(coordinator.hasMapping(virtualKey: UInt32(kVK_ANSI_D), cgFlags: .maskControl))
    XCTAssertTrue(coordinator.hasMapping(virtualKey: UInt32(kVK_ANSI_K), cgFlags: .maskAlternate))
  }

  /// When the session keyboard tap is active, Carbon holds only `all`-mode
  /// fallback chords (for secure input); scoped chords are never registered
  /// with Carbon across NORMAL↔INSERT↔TEXT transitions, while `hasMapping` and
  /// `handle(event:)` continue resolving every scope's table immediately.
  func testTapActiveKeepsOnlyAllModeChordsAndSkipsScopedCarbonRegistrations() throws {
    _ = NSApplication.shared
    let coordinator = MappingsCoordinator()
    var fired: [MappingCommand] = []
    coordinator.start { fired.append($0) }
    defer { coordinator.setSuspended(true) }

    let allChord = "ctrl+alt+shift+cmd+f18"
    let normalChord = "ctrl+alt+shift+cmd+f17"
    let insertChord = "ctrl+alt+shift+cmd+f16"
    var mode = Config.Mode()
    mode.all = [ModeMapping(key: allChord, action: .flashCommand(.normalMode))]
    mode.normal = [ModeMapping(key: normalChord, action: .flashCommand(.undo))]
    mode.insert = [ModeMapping(key: insertChord, action: .flashCommand(.redo))]
    mode.recompileMappings()

    coordinator.setTapActive(true)
    coordinator.apply(mode: mode)
    coordinator.apply(scope: .normal)
    drainMain()

    XCTAssertEqual(coordinator.registeredHotkeys, [allChord])
    XCTAssertTrue(
      coordinator.hasMapping(
        virtualKey: UInt32(kVK_F17),
        cgFlags: [.maskControl, .maskAlternate, .maskShift, .maskCommand]))
    XCTAssertFalse(
      coordinator.hasMapping(
        virtualKey: UInt32(kVK_F16),
        cgFlags: [.maskControl, .maskAlternate, .maskShift, .maskCommand]))

    // Switching scopes updates the bitset + active table immediately with zero
    // Carbon registrations added for scoped chords.
    coordinator.apply(scope: .insert)
    XCTAssertEqual(coordinator.registeredHotkeys, [allChord])
    XCTAssertTrue(
      coordinator.hasMapping(
        virtualKey: UInt32(kVK_F16),
        cgFlags: [.maskControl, .maskAlternate, .maskShift, .maskCommand]))
    let insertEvent = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero,
        modifierFlags: [.control, .option, .shift, .command], timestamp: 0,
        windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
        isARepeat: false, keyCode: UInt16(kVK_F16)))
    XCTAssertTrue(coordinator.handle(event: insertEvent))
    XCTAssertEqual(fired, [.flashCommand(.redo)])

    coordinator.apply(scope: .text)
    coordinator.apply(scope: .normal)
    drainMain()
    XCTAssertEqual(coordinator.registeredHotkeys, [allChord])
  }

  private func drainMain() {
    let drained = expectation(description: "main queue drained")
    DispatchQueue.main.async { DispatchQueue.main.async { drained.fulfill() } }
    wait(for: [drained], timeout: 5)
  }
}

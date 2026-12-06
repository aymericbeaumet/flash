import AppKit
import CoreGraphics
import FlashCore
import os

/// A session-level `CGEventTap` for `keyDown` / `keyUp` events that lets Flash capture
/// NORMAL / hints keystrokes **without** making the overlay the key window.
///
/// The old model made the overlay key (and activated Flash) to receive normal-
/// mode keys. On current macOS that activation greys the focused app's window
/// controls and opens a race window during the normal→hints handoff where a key
/// can leak to the app. Intercepting at the HID/session level fixes both: the
/// focused app keeps its active appearance, and the swallow is deterministic
/// regardless of which window is key.
///
/// `shouldSwallow` decides per event (on the main thread — the tap source runs
/// in the main run loop). Returning true consumes the event and schedules
/// `handle`; returning false passes it through untouched (modified chords →
/// Carbon, INSERT → the focused app, command-line/modal → the key-window path).
/// It never logs, holds or keeps a key.
final class KeyboardCaptureTap {
  private var tap: CFMachPort?
  private var runLoopSource: CFRunLoopSource?
  private let shouldSwallow: (CGEvent) -> KeyDownOutcome
  private let handle: (NSEvent) -> Void
  private let handleKeyUp: (NSEvent) -> Void
  private let handleSwitcherModifierReleased: () -> Void
  /// Atomic hold-modifier mask armed strictly while `window switch` is open via
  /// a modifier chord. Nil whenever the switcher is closed so `.flagsChanged`
  /// exits immediately with zero allocation or main-queue work.
  private let switcherHoldState = OSAllocatedUnfairLock<CGEventFlags?>(initialState: nil)
  /// Whether a swallowed release with this key code is one the key-up handler
  /// wants (the hyper key). Other releases stay a bit clear: no `NSEvent`,
  /// no main-thread hop.
  private let keyUpMatters: (Int64) -> Bool
  /// Target mode predicted synchronously on a swallowed `keyDown` before the
  /// deferred `handle` closure runs on the main queue, closing run-loop races
  /// across rapid back-to-back keystrokes (`i`+`a`, `cmd+ctrl+[`+`j`,
  /// `HYPER`->`INSERT`, `:`+`q`).
  enum SpeculativeTapMode: Equatable, Sendable {
    case insert
    case normal
    case command
  }

  /// Synchronous transition predictor run on a swallowed `keyDown`'s `NSEvent`
  /// before the tap returns. Returns the new speculative mode when this key
  /// changes capture semantics, or nil to keep the current state.
  private let predictTransition: (NSEvent, SpeculativeTapMode?) -> SpeculativeTapMode?
  /// Speculative mode active between swallowing a mode-changing key and its
  /// deferred `handle` block committing the live mode.
  private(set) var speculativeMode: SpeculativeTapMode?
  private var speculativeToken: UInt64 = 0
  /// Releases pair with the presses this tap swallowed. Main-thread only: the
  /// tap source runs in the main run loop.
  private var swallowedKeys = SwallowedKeys()

  /// Zero-allocation 128-bit bitset covering all macOS virtual key codes
  /// (`0...127`) without requiring macOS 15's `UInt128`.
  struct KeyCodeBitset: Equatable {
    var lo: UInt64 = 0
    var hi: UInt64 = 0

    var isEmpty: Bool { lo == 0 && hi == 0 }

    @inline(__always)
    func contains(_ code: Int64) -> Bool {
      guard code >= 0, code < 128 else { return false }
      let bit = UInt64(1) &<< UInt64(code & 63)
      return code < 64 ? (lo & bit) != 0 : (hi & bit) != 0
    }

    @inline(__always)
    mutating func insert(_ code: Int64) {
      guard code >= 0, code < 128 else { return }
      let bit = UInt64(1) &<< UInt64(code & 63)
      if code < 64 { lo |= bit } else { hi |= bit }
    }

    @inline(__always)
    mutating func remove(_ code: Int64) {
      guard code >= 0, code < 128 else { return }
      let bit = UInt64(1) &<< UInt64(code & 63)
      if code < 64 { lo &= ~bit } else { hi &= ~bit }
    }
  }

  /// Which key releases must be swallowed: exactly those whose press was.
  ///
  /// A terminal running the Kitty keyboard protocol (any modern TUI editor
  /// turns it on) encodes key RELEASES to the pty, so passing the release of a
  /// key whose press NORMAL consumed leaks an escape sequence into the app.
  /// Pairing on the press rather than the current mode means a mode change
  /// mid-keypress can neither leak a release nor strand one an app is waiting
  /// for. Every press records its decision, so a press that reached the app
  /// replaces a stale swallowed pairing whose release the tap never saw (a
  /// timeout disable, secure input), and a held key's autorepeat can follow
  /// its press (`keyDownOutcome`). Extracted so the rule is unit-testable
  /// without a live `CGEventTap`.
  struct SwallowedKeys {
    private var heldMask = KeyCodeBitset()
    private var swallowedMask = KeyCodeBitset()
    /// Rare fallback for out-of-range synthetic key codes (`< 0` or `>= 128`).
    /// Stays nil in normal operation so presses and releases allocate nothing.
    private var overflow: [Int64: Bool]?

    var isEmpty: Bool { heldMask.isEmpty && (overflow?.isEmpty ?? true) }

    mutating func press(_ code: Int64, swallowed: Bool) {
      if code >= 0, code < 128 {
        heldMask.insert(code)
        if swallowed {
          swallowedMask.insert(code)
        } else {
          swallowedMask.remove(code)
        }
        return
      }
      var dict = overflow ?? [:]
      dict[code] = swallowed
      overflow = dict
    }

    mutating func releaseIsSwallowed(_ code: Int64) -> Bool {
      if code >= 0, code < 128 {
        let wasHeld = heldMask.contains(code)
        let wasSwallowed = swallowedMask.contains(code)
        heldMask.remove(code)
        swallowedMask.remove(code)
        return wasHeld && wasSwallowed
      }
      let result = overflow?.removeValue(forKey: code) ?? false
      if overflow?.isEmpty == true { overflow = nil }
      return result
    }

    /// The press decision of a key still held, nil when none was seen.
    func heldDecision(_ code: Int64) -> Bool? {
      if code >= 0, code < 128 {
        guard heldMask.contains(code) else { return nil }
        return swallowedMask.contains(code)
      }
      return overflow?[code]
    }
  }

  /// What one `keyDown` does, given the decision its press got.
  enum KeyDownOutcome: Equatable {
    case pass
    /// Swallowed; `route` sends it to the handler, false drops it.
    /// `speculative` optionally signals a synchronous mode transition inline
    /// before the deferred handler runs.
    case swallow(route: Bool, speculative: SpeculativeTapMode? = nil)
  }

  /// An autorepeat follows its press rather than the mode of the moment: a
  /// press the app received keeps repeating there, and a swallowed press
  /// keeps its repeats from the app — routed as the mode would route the
  /// key now, dropped once the mode no longer reads it, so a key whose press
  /// entered INSERT repeats nothing into the app. A fresh press, or a repeat
  /// whose press the tap never saw, decides. The decision itself names the
  /// routing: a swallowed key the decision already acted on (the Escape that
  /// closes a hover preview) is swallowed and not routed.
  static func keyDownOutcome(
    held: Bool?, isRepeat: Bool, decide: () -> KeyDownOutcome
  ) -> KeyDownOutcome {
    if isRepeat, let held {
      guard held else { return .pass }
      guard case .swallow(let route, let speculative) = decide() else {
        return .swallow(route: false)
      }
      return .swallow(route: route, speculative: speculative)
    }
    return decide()
  }

  init(
    shouldSwallow: @escaping (CGEvent) -> KeyDownOutcome,
    handle: @escaping (NSEvent) -> Void,
    handleKeyUp: @escaping (NSEvent) -> Void = { _ in },
    keyUpMatters: @escaping (Int64) -> Bool = { _ in false },
    predictTransition: @escaping (NSEvent, SpeculativeTapMode?) -> SpeculativeTapMode? = { _, _ in
      nil
    },
    handleSwitcherModifierReleased: @escaping () -> Void = {}
  ) {
    self.shouldSwallow = shouldSwallow
    self.handle = handle
    self.handleKeyUp = handleKeyUp
    self.keyUpMatters = keyUpMatters
    self.predictTransition = predictTransition
    self.handleSwitcherModifierReleased = handleSwitcherModifierReleased
  }

  /// True while `window switch` is open and awaiting release of its hold
  /// modifier. Read atomically by `.flagsChanged` so normal typing pays zero
  /// overhead when the switcher is closed.
  var switcherHoldActive: Bool {
    switcherHoldState.withLock { $0 != nil }
  }

  /// Arm (or clear with `nil`) the modifier mask whose release commits the
  /// active `window switch` selection.
  func setSwitcherHoldModifiers(_ flags: CGEventFlags?) {
    let mask = Self.switcherHoldMask(from: flags)
    switcherHoldState.withLock { $0 = mask }
  }

  static func switcherHoldMask(from flags: CGEventFlags?) -> CGEventFlags? {
    guard let flags else { return nil }
    let strict = flags.intersection([.maskCommand, .maskAlternate, .maskControl])
    return strict.isEmpty ? nil : strict
  }

  static func switcherHoldReleased(
    requiredFlags: CGEventFlags,
    currentFlags: CGEventFlags
  ) -> Bool {
    !currentFlags.contains(requiredFlags)
  }

  /// What the tap does with one `keyDown`, decided from state alone. The
  /// effects a decision needs — the secure-input check, the frontmost-app
  /// reconcile, a mapping lookup — are evaluated by the caller only for the
  /// decision that asks for them, cheapest first. Every swallow yields to a
  /// focused secure text field (password), whose keys always pass.
  enum Decision: Equatable {
    case pass
    case swallow
    /// INSERT: a modified chord is swallowed when an active mapping claims it
    /// in the actual frontmost app (reconciled first: the app switcher may
    /// have changed it without a notification yet).
    case swallowIfInsertChordIsMapped
    /// A native surface (a context menu, a suspended session, Mission
    /// Control over NORMAL) owns the keyboard: only a key a mapping or the
    /// NORMAL interpreter claims is swallowed.
    case swallowIfNativeSurfaceKeyIsMapped
    /// A bare Escape while a status-bar hover preview shows closes the
    /// preview, in any base mode, instead of reaching the app.
    case closeEphemeralPopup
    /// A bare Escape while dictation is actively recording cancels recording
    /// without pasting or leaking Escape to the focused app.
    case cancelDictation
  }

  /// The tap's single most security-sensitive decision, side-effect free so
  /// the whole mode × input × ownership table is unit-testable without a
  /// live `CGEventTap`.
  static func decide(
    isTerminal: Bool,
    flashMode: FlashMode,
    inputMode: OverlayInputMode,
    aboutWindowVisible: Bool,
    aboutWindowOwnsKeyboard: Bool,
    nativeSurfaceSuspended: Bool,
    isModifiedChord: Bool,
    isBareEscape: Bool = false,
    ephemeralPopupShown: Bool = false,
    dictationRecording: Bool = false,
    dockViewShown: Bool = false,
    speculativeMode: SpeculativeTapMode? = nil
  ) -> Decision {
    // A terminal popup's own view owns input (except bare Escape cancelling active dictation).
    if isBareEscape, dictationRecording, inputMode != .commandLine,
      !(aboutWindowVisible || nativeSurfaceSuspended)
    {
      return .cancelDictation
    }
    if isTerminal { return .pass }
    // Rapid follow-up keys while the command bar is opening (`:` + `q`) are
    // swallowed and queued FIFO behind the opener so they route into the
    // command line instead of leaking to the focused app.
    if speculativeMode == .command { return .swallow }
    let effectiveFlashMode: FlashMode
    let effectiveInputMode: OverlayInputMode
    switch speculativeMode {
    case .insert:
      effectiveFlashMode = .insert
      effectiveInputMode = inputMode == .normal ? .passive : inputMode
    case .normal:
      effectiveFlashMode = .normal
      effectiveInputMode = inputMode == .passive ? .normal : inputMode
    case .command, nil:
      effectiveFlashMode = flashMode
      effectiveInputMode = inputMode
    }
    let nativeSurfaceShown = aboutWindowVisible || nativeSurfaceSuspended
    // A hint session owns the keyboard in every base mode.
    if effectiveInputMode == .hints, !nativeSurfaceShown { return .swallow }
    // The command line takes Escape itself; anywhere else a shown preview
    // is what Escape closes.
    if isBareEscape, ephemeralPopupShown, effectiveInputMode != .commandLine, !nativeSurfaceShown {
      return .closeEphemeralPopup
    }
    // INSERT is transparent so typing flows to the focused app, but a modified
    // chord bound to an active mapping fires Flash's action on this fast path
    // (swallowed, so the app never sees it). The highest-rate branch: a bare
    // key returns here without any lookup.
    if effectiveFlashMode == .insert, !nativeSurfaceShown {
      return isModifiedChord ? .swallowIfInsertChordIsMapped : .pass
    }
    // The About window, while key, is a normal window: every key is its own,
    // so closing it never closes the app behind it.
    if aboutWindowOwnsKeyboard { return .pass }
    if nativeSurfaceSuspended { return .swallowIfNativeSurfaceKeyIsMapped }
    // Mission Control or App Exposé: NORMAL keeps the keys it maps (`f`
    // labels the Dock's view) and the Dock reads the rest, so Escape closes
    // it as it does without Flash.
    if dockViewShown, effectiveFlashMode == .normal, effectiveInputMode == .normal {
      return .swallowIfNativeSurfaceKeyIsMapped
    }
    return shouldSwallow(flashMode: effectiveFlashMode, inputMode: effectiveInputMode)
      ? .swallow : .pass
  }

  /// How one hint session receives its keys.
  enum SessionCapture: String, Equatable {
    /// This tap swallows and routes them.
    case tap
    /// The overlay takes the key window and reads them through `keyDown`.
    case keyWindow = "key_window"
  }

  /// Decided once, when a hint or grid session starts. Secure input (a
  /// focused password field) keeps keys from every event tap, so a session
  /// opened under it takes the key window: the labels the user types then
  /// land in Flash instead of the password field. Without a tap the key
  /// window is the only capture.
  static func sessionCapture(tapInstalled: Bool, secureInputEnabled: Bool) -> SessionCapture {
    tapInstalled && !secureInputEnabled ? .tap : .keyWindow
  }

  /// NORMAL and hints capture every key; INSERT and key-window surfaces are
  /// left untouched.
  static func shouldSwallow(flashMode: FlashMode, inputMode: OverlayInputMode) -> Bool {
    switch inputMode {
    case .hints:
      // A hint session owns every key whatever the base mode: hints opened
      // from INSERT or with advanced mode off must still get their labels.
      return true
    case .normal:
      return flashMode == .normal
    case .passive, .commandLine:
      return false
    }
  }

  /// Installed and enabled: neither the system nor a suspension switched it
  /// off.
  var isEnabled: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

  /// Switched off while a full-screen app is frontmost: still installed, but
  /// the session hands it no key, so that app's input never waits on Flash's
  /// main run loop.
  private(set) var isSuspended = false

  /// Switch the tap off or back on. A tap made while suspended starts off.
  func setSuspended(_ suspended: Bool) {
    guard suspended != isSuspended else { return }
    isSuspended = suspended
    // Releases the tap missed meanwhile leave every pairing stale.
    swallowedKeys = SwallowedKeys()
    speculativeToken &+= 1
    speculativeMode = nil
    guard let tap else { return }
    CGEvent.tapEnable(tap: tap, enable: !suspended)
    FlashLog.info("[tap] keyboard capture \(suspended ? "suspended" : "resumed")")
  }

  /// The system switched the tap off (a timeout or user input). Capture
  /// self-heals by switching it back on, unless Flash switched it off itself.
  static func reenablesAfterSystemDisable(suspended: Bool) -> Bool { !suspended }

  /// Create + install the tap. Returns false if the OS refused it (no
  /// Accessibility grant), so the caller can fall back to key-window capture.
  @discardableResult
  func start() -> Bool {
    guard tap == nil else { return true }
    // Keyboard only. Status-bar link clicks are handled by an ordinary app
    // window (`StatusLinkCatcherPanel`) through normal Cocoa hit-testing — the
    // tap deliberately never inspects or swallows mouse events, so native menus,
    // screenshots, and drags that begin in the bar band are untouched.
    let maskedTypes: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
    var mask: CGEventMask = 0
    for t in maskedTypes { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }
    let refcon = Unmanaged.passUnretained(self).toOpaque()
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: { _, type, event, refcon in
          KeyboardCaptureTap.dispatch(type: type, event: event, refcon: refcon)
        },
        userInfo: refcon)
    else {
      FlashLog.warn("[tap] keyboard capture tap could not be created (no accessibility grant?)")
      return false
    }
    tap = port
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    runLoopSource = source
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: port, enable: !isSuspended)
    FlashLog.info("[tap] keyboard capture tap installed suspended=\(isSuspended)")
    return true
  }

  /// Re-enable after the system switched the tap off (timeout or user input)
  /// and discard held-key pairings whose releases the tap may have missed
  /// while disabled.
  func handleSystemDisable(_ type: CGEventType) {
    guard Self.reenablesAfterSystemDisable(suspended: isSuspended) else { return }
    swallowedKeys = SwallowedKeys()
    speculativeToken &+= 1
    speculativeMode = nil
    FlashLog.warn(
      "[tap] re-enabled after "
        + "\(type == .tapDisabledByTimeout ? "timeout" : "user_input") disable")
    if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
  }

  private static func dispatch(
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
  ) -> Unmanaged<CGEvent>? {
    let passthrough = Unmanaged.passUnretained(event)
    guard let refcon else { return passthrough }
    let me = Unmanaged<KeyboardCaptureTap>.fromOpaque(refcon).takeUnretainedValue()
    // The system disables a tap that runs over its time budget; re-enable and
    // pass this event through so capture self-heals. A timeout disable is
    // direct evidence the main run loop (which hosts the tap source) stalled
    // past the OS budget — i.e. keyboard input went dead system-wide — so it
    // must leave a trace even though the recovery is automatic.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      me.handleSystemDisable(type)
      return passthrough
    }
    return me.passes(type, event) ? passthrough : nil
  }

  /// One key event, in the order the session delivers them: true passes it
  /// on, false swallows it. Main thread, inside the synchronous callback.
  func passes(_ type: CGEventType, _ event: CGEvent) -> Bool {
    // Pass Flash's own synthesized keys straight through. `key send` output
    // (`/`→⌘F, the ⌘⇧[ / ⌘⇧] tab chords, ⌘V, …) is posted with this tag and can
    // loop back through the session tap; re-capturing it in NORMAL mode would
    // re-trigger the mapping that sent it — an infinite replay. Mirrors the
    // synthetic-mouse-tag skip in the pointer monitors.
    if event.getIntegerValueField(.eventSourceUserData)
      == NormalModeDispatcher.syntheticKeyEventTag
    {
      return true
    }
    if type == .flagsChanged {
      // Zero overhead while `window switch` is closed: one atomic nil check.
      guard let requiredFlags = switcherHoldState.withLock({ $0 }) else {
        return true
      }
      if Self.switcherHoldReleased(requiredFlags: requiredFlags, currentFlags: event.flags) {
        switcherHoldState.withLock { $0 = nil }
        let release = handleSwitcherModifierReleased
        MainQueueCompletion<Void> { _ in release() }.deliver { () }
      }
      return true
    }
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    if type == .keyUp {
      guard swallowedKeys.releaseIsSwallowed(keyCode) else { return true }
      guard keyUpMatters(keyCode) else { return false }
      if let ns = NSEvent(cgEvent: event) {
        let keyUp = handleKeyUp
        MainQueueCompletion<Void> { _ in keyUp(ns) }.deliver { () }
      }
      return false
    }
    guard type == .keyDown else { return true }
    let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    let outcome = Self.keyDownOutcome(
      held: swallowedKeys.heldDecision(keyCode), isRepeat: isRepeat
    ) { shouldSwallow(event) }
    guard case .swallow(let route, let inlineSpeculative) = outcome else {
      swallowedKeys.press(keyCode, swallowed: false)
      return true
    }
    swallowedKeys.press(keyCode, swallowed: true)
    guard route else { return false }
    if let ns = NSEvent(cgEvent: event) {
      // Update speculative mode synchronously when this key transitions
      // between INSERT, NORMAL, and COMMAND so rapid follow-up keys arriving
      // before the deferred `handle` runs are never dropped or leaked.
      let predicted = inlineSpeculative ?? predictTransition(ns, speculativeMode)
      let token: UInt64?
      if let predicted {
        speculativeToken &+= 1
        speculativeMode = predicted
        token = speculativeToken
      } else {
        token = nil
      }
      // The swallow (returning false) is synchronous, so the key never
      // reaches the app; defer the (possibly heavy) handling so the callback
      // returns fast and the tap doesn't trip its time budget.
      let handle = handle
      MainQueueCompletion<Void> { [weak self] _ in
        handle(ns)
        if let token, let self, self.speculativeToken == token {
          self.speculativeMode = nil
        }
      }.deliver { () }
    }
    return false
  }
}

import AppKit
import CoreGraphics
import FlashCore

enum ActionDispatcher {
  /// The modifiers a hint click carries: the verb's preset ones plus whatever
  /// magic modifiers were held on the final hint key, preserved for every
  /// target. Terminal links add Shift as a transport requirement so the
  /// emulator handles the link instead of forwarding the click to tmux.
  static func hintClickModifiers(
    for target: JumpTarget,
    requested modifiers: ClickModifiers
  ) -> ClickModifiers {
    target.role == JumpTarget.terminalLinkRole ? modifiers.union(.shift) : modifiers
  }

  /// Serial queue for the timed parts of click synthesis (the settle pause and
  /// the mouse-down hold). Those sleeps space the posted CGEvents the way real
  /// hardware does — they are *inter-event* timing, not a main-thread
  /// requirement — so they must never run on the main run loop, which also
  /// services the keyboard capture tap. Serial so concurrent commits can't
  /// interleave their cursor warp/restore.
  /// Every synthesized pointer event and gesture posts here, in order.
  static let clickQueue = DispatchQueue(label: "flash.action.click", qos: .userInitiated)

  /// Termination must allow an already-posted mouse-down to reach its mouse-up.
  /// This barrier is shutdown-only; ordinary input never waits on the main thread.
  static func waitForPendingMouseEvents() {
    dispatchPrecondition(condition: .notOnQueue(clickQueue))
    clickQueue.sync {}
  }

  /// Owner of the smooth scroll still posting; a newer scroll bumps it and
  /// the older one's remaining steps drop out. Read and written only on
  /// `clickQueue`.
  private static var wheelGeneration: UInt64 = 0

  /// Post the steps of one line scroll (`SmoothScroll`) on `clickQueue`,
  /// each at its delay after the keypress. The queue stays free between
  /// steps — clicks never wait behind a scroll — and a later call supersedes
  /// whatever this one has left.
  static func postWheelSteps(_ steps: [SmoothScroll.Step], post: @escaping (Int32) -> Void) {
    let start = DispatchTime.now()
    clickQueue.async {
      wheelGeneration &+= 1
      let generation = wheelGeneration
      for step in steps {
        let postStep = {
          guard wheelGeneration == generation else { return }
          post(step.lines)
        }
        if step.delayMs <= 0 {
          postStep()
        } else {
          clickQueue.asyncAfter(
            deadline: start + .milliseconds(step.delayMs), execute: postStep)
        }
      }
    }
  }

  /// Drop what a smooth scroll has left, ahead of a scroll that is not a
  /// line step (`gg` / `G`, `h` / `l`) and must not be undone by it.
  static func cancelWheelSteps() {
    clickQueue.async { wheelGeneration &+= 1 }
  }

  /// Where the pointer is left once a committed gesture has been posted.
  enum PointerRestore: Equatable {
    /// On the gesture's last point, as a hardware click leaves it.
    case stay
    /// Back where it was when the gesture started posting.
    case gestureStart
    /// Back on this NSScreen point: where the mouse grid found the pointer
    /// before cursor-follow moved it.
    case point(ScreenPoint<NSSpace>)

    /// The restore a committed hint or grid gesture gets:
    /// `[hints] restore_pointer`, returning to the grid's origin when
    /// cursor-follow moved the pointer before the gesture.
    static func afterCommit(
      restorePointer: Bool, gridOrigin: ScreenPoint<NSSpace>?
    ) -> PointerRestore {
      guard restorePointer else { return .stay }
      return gridOrigin.map(PointerRestore.point) ?? .gestureStart
    }
  }

  /// Synthesize a real mouse click at `screenPoint` (NSScreen, bottom-left
  /// origin of primary screen). The pointer moves to the target and stays
  /// there, as with a hardware click, unless `restoring` sends it back. Every
  /// committed hint — Alacritty/tmux links, browser and native controls,
  /// plugin targets, grid cells — is delivered this way and interpreted by the
  /// app itself; there is deliberately no provider-owned activation or AXPress
  /// fallback.
  ///
  /// Returns `true` once the click is enqueued. The blocking posting (settle +
  /// mouse-down-hold sleeps, ~40–60ms) runs on `clickQueue`, off the main run
  /// loop, so it no longer starves the keyboard tap; `completion` (if supplied)
  /// runs on main after the click has been posted and the pointer restored.
  @discardableResult
  static func synthesizeClick(
    at screenPoint: ScreenPoint<NSSpace>,
    action: JumpAction,
    modifiers: ClickModifiers = [],
    restoring restore: PointerRestore = .stay,
    completion: (() -> Void)? = nil
  ) -> Bool {
    releaseHeldButtonBeforeGesture()
    // NSScreen / NSWorkspace are main-affine; resolve them on the calling thread
    // (callers invoke this on main) and hand the constants down to the queue.
    let screenH = ScreenSpace.primaryHeight
    let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
    clickQueue.async {
      let start = postSynthesizedClick(
        screenPoint: screenPoint, screenH: screenH, action: action, modifiers: modifiers,
        frontmostBundleID: frontmostBundleID)
      restorePointer(restore, gestureStart: start, screenH: screenH)
      if let completion { DispatchQueue.main.async(execute: completion) }
    }
    return true
  }

  /// Hover settle and mouse-down hold durations in microseconds for a
  /// synthesized click. Terminals (`terminal_emulators`, which resolve links
  /// from cached hover state and require a nonzero down/up interval for
  /// modified clicks) and modified clicks keep the full 20 ms settle and
  /// configured `clickHoldMs`; unmodified clicks on browsers and native apps
  /// use crisp minimal timing (2 ms settle, ≤ 3 ms hold).
  static func clickTimingUs(
    frontmostBundleID: String,
    modifiers: ClickModifiers,
    clickHoldMs: Int = FlashTunables.clickHoldMs,
    isTerminalEmulator: Bool? = nil
  ) -> (hoverSettleUs: useconds_t, mouseDownHoldUs: useconds_t) {
    let clampedHoldMs = max(0, clickHoldMs)
    let inTerminal = isTerminalEmulator ?? TerminalEmulators.contains(frontmostBundleID)
    if inTerminal || !modifiers.isEmpty {
      return (
        hoverSettleUs: 20_000,
        mouseDownHoldUs: useconds_t(clampedHoldMs * 1_000)
      )
    }
    return (
      hoverSettleUs: 2_000,
      mouseDownHoldUs: useconds_t(min(clampedHoldMs, 3) * 1_000)
    )
  }

  /// The blocking body of `synthesizeClick`, run on `clickQueue`: builds and
  /// posts the CGEvents with the inter-event sleeps the receiving app expects.
  /// Returns where the pointer was before the click (event space), nil when
  /// nothing was posted.
  @discardableResult
  private static func postSynthesizedClick(
    screenPoint: ScreenPoint<NSSpace>,
    screenH: CGFloat,
    action: JumpAction,
    modifiers: ClickModifiers,
    frontmostBundleID: String
  ) -> ScreenPoint<AXSpace>? {
    let cgPoint = screenPoint.toAX(primaryHeight: screenH)

    let source = SyntheticEventSources.session
    let originalCursor = pointerLocation(source: source) ?? cgPoint

    guard
      let events = clickEvents(
        at: cgPoint, from: originalCursor, action: action, modifiers: modifiers, source: source)
    else {
      FlashLog.error("[click] could not create CGEvent for synthesized click")
      return nil
    }
    let timing = clickTimingUs(frontmostBundleID: frontmostBundleID, modifiers: modifiers)
    warpCursor(to: cgPoint)
    events[0].post(tap: .cghidEventTap)
    if timing.hoverSettleUs > 0 { usleep(timing.hoverSettleUs) }
    for event in events.dropFirst() {
      event.post(tap: .cghidEventTap)
      if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type),
        timing.mouseDownHoldUs > 0
      {
        usleep(timing.mouseDownHoldUs)
      }
    }
    FlashLog.trace(
      "[click] synthesize at=(\(Int(screenPoint.x)),\(Int(screenPoint.y))) "
        + "action=\(action) flags=\(modifiers.cgEventFlags.rawValue) "
        + "modifiers=cmd:\(modifiers.contains(.command)) "
        + "shift:\(modifiers.contains(.shift)) ctrl:\(modifiers.contains(.control)) "
        + "alt:\(modifiers.contains(.option)) frontmost=\(frontmostBundleID)")
    return originalCursor
  }

  /// Put the pointer back after a posted gesture (`[hints] restore_pointer`),
  /// run on `clickQueue` behind the gesture's last event. The warp alone is
  /// invisible to the app under the pointer, so a tagged `mouseMoved` follows
  /// it, like `moveCursor`. Modifier flags are cleared: a magic modifier still
  /// held from the final hint key must not turn the move into a modified hover.
  private static func restorePointer(
    _ restore: PointerRestore, gestureStart: ScreenPoint<AXSpace>?, screenH: CGFloat
  ) {
    guard let gestureStart,
      let destination = restoreDestination(restore, gestureStart: gestureStart, screenH: screenH)
    else { return }
    // Let the release reach the app before the pointer leaves the target.
    usleep(20_000)
    let source = SyntheticEventSources.session
    let current = pointerLocation(source: source) ?? destination
    warpCursor(to: destination)
    guard let move = pointerMoveEvent(to: destination, from: current, source: source) else {
      return
    }
    move.flags = []
    move.post(tap: .cghidEventTap)
    let shown = destination.toNS(primaryHeight: screenH)
    FlashLog.trace("[click] restore_pointer to=(\(Int(shown.x)),\(Int(shown.y)))")
  }

  /// Where `restore` puts the pointer, in event space (top-left origin); nil
  /// when it stays. `gestureStart` is already in event space.
  static func restoreDestination(
    _ restore: PointerRestore, gestureStart: ScreenPoint<AXSpace>, screenH: CGFloat
  ) -> ScreenPoint<AXSpace>? {
    switch restore {
    case .stay: return nil
    case .gestureStart: return gestureStart
    case .point(let point): return point.toAX(primaryHeight: screenH)
    }
  }

  /// A tagged `mouseMoved` at `point` carrying the real delta from `origin`,
  /// both in event space, which the window server hit-tests like a genuine
  /// move (hover, tracking-area enter/exit). While `holding` a button it is
  /// that button's dragged event instead, so drop targets track it like a
  /// hardware drag.
  static func pointerMoveEvent(
    to point: ScreenPoint<AXSpace>, from origin: ScreenPoint<AXSpace>,
    holding button: MouseButtonKind? = nil, source: CGEventSource?
  ) -> CGEvent? {
    guard
      let move = CGEvent(
        mouseEventSource: source, mouseType: button?.draggedEventType ?? .mouseMoved,
        mouseCursorPosition: point.cgPoint, mouseButton: button?.cgButton ?? .left)
    else { return nil }
    clearInheritedMouseModifiers(on: move)
    move.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - origin.x).rounded()))
    move.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - origin.y).rounded()))
    move.setIntegerValueField(.eventSourceUserData, value: syntheticMouseEventTag)
    return move
  }

  /// A held button is an unmodified gesture even when its hotkey is still
  /// physically down. A Control+Command shortcut must not become a Control-click.
  static func clearInheritedMouseModifiers(on event: CGEvent) {
    event.flags = []
  }

  static func clickEvents(
    at point: ScreenPoint<AXSpace>,
    from origin: ScreenPoint<AXSpace>,
    action: JumpAction,
    modifiers: ClickModifiers,
    source: CGEventSource?
  ) -> [CGEvent]? {
    // Terminals resolve clickable links from cached hover state. Prime it with
    // the click's modifiers even when the cursor is already at the target.
    guard
      let move = CGEvent(
        mouseEventSource: source, mouseType: .mouseMoved,
        mouseCursorPosition: point.cgPoint, mouseButton: .left)
    else { return nil }
    move.flags = modifiers.cgEventFlags
    move.setIntegerValueField(.mouseEventDeltaX, value: Int64((point.x - origin.x).rounded()))
    move.setIntegerValueField(.mouseEventDeltaY, value: Int64((point.y - origin.y).rounded()))
    move.setIntegerValueField(.eventSourceUserData, value: syntheticMouseEventTag)
    var events = [move]

    let button: CGMouseButton
    let downType: CGEventType
    let upType: CGEventType
    switch action {
    case .rightClick:
      button = .right
      downType = .rightMouseDown
      upType = .rightMouseUp
    case .middleClick:
      button = .center
      downType = .otherMouseDown
      upType = .otherMouseUp
    case .leftClick, .doubleClick, .tripleClick:
      button = .left
      downType = .leftMouseDown
      upType = .leftMouseUp
    }

    let clickCount: Int
    switch action {
    case .doubleClick: clickCount = 2
    case .tripleClick: clickCount = 3
    case .leftClick, .rightClick, .middleClick: clickCount = 1
    }
    for clickIndex in 1...clickCount {
      for type in [downType, upType] {
        guard
          let event = CGEvent(
            mouseEventSource: source, mouseType: type, mouseCursorPosition: point.cgPoint,
            mouseButton: button)
        else { return nil }
        event.flags = modifiers.cgEventFlags
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
        event.setIntegerValueField(.eventSourceUserData, value: syntheticMouseEventTag)
        events.append(event)
      }
    }
    return events
  }

  /// Magic number stamped on every mouse event we synthesize so we can
  /// recognise our own events bouncing back through `NSEvent` monitors
  /// and drop them instead of recursing.
  static let syntheticMouseEventTag: Int64 = 0x46_4C_53_44  // "FLSD"

  /// Warp and immediately re-associate. A bare warp suppresses local HID
  /// movement for the source's suppression interval (0.25 s), which would eat
  /// the user's next physical nudge.
  private static func warpCursor(to point: ScreenPoint<AXSpace>) {
    CGWarpMouseCursorPosition(point.cgPoint)
    CGAssociateMouseAndMouseCursorPosition(1)
  }

  /// Where the pointer is, in event space, as a `CGEvent` on `source`
  /// reports it; nil when no event can be made.
  private static func pointerLocation(source: CGEventSource?) -> ScreenPoint<AXSpace>? {
    CGEvent(source: source).map { ScreenPoint<AXSpace>($0.location) }
  }

  /// Synthesize a continuous left-button drag from `from` to `to` (both
  /// NSScreen, bottom-left origin). Drop targets light up from the
  /// interpolated `leftMouseDragged` stream exactly as they do for a hardware
  /// drag, and the pointer stays at the drop point unless `restoring` sends it
  /// back. `modifiers` are held on every event so option-drag copy / cmd-drag
  /// semantics reach the receiving app.
  ///
  /// `completion` runs on the main thread after the gesture has been posted.
  @discardableResult
  static func synthesizeDrag(
    from: ScreenPoint<NSSpace>,
    to: ScreenPoint<NSSpace>,
    modifiers: ClickModifiers = [],
    restoring restore: PointerRestore = .stay,
    completion: (() -> Void)? = nil
  ) -> Bool {
    releaseHeldButtonBeforeGesture()
    let screenH = ScreenSpace.primaryHeight
    clickQueue.async {
      let start = postSynthesizedDrag(from: from, to: to, screenH: screenH, modifiers: modifiers)
      restorePointer(restore, gestureStart: start, screenH: screenH)
      if let completion { DispatchQueue.main.async(execute: completion) }
    }
    return true
  }

  /// The blocking body of `synthesizeDrag`, run on `clickQueue`. Returns where
  /// the pointer was before the drag (event space).
  private static func postSynthesizedDrag(
    from: ScreenPoint<NSSpace>,
    to: ScreenPoint<NSSpace>,
    screenH: CGFloat,
    modifiers: ClickModifiers
  ) -> ScreenPoint<AXSpace> {
    let start = from.toAX(primaryHeight: screenH)
    let end = to.toAX(primaryHeight: screenH)
    let source = SyntheticEventSources.session
    let flags = modifiers.cgEventFlags
    let previous = pointerLocation(source: source) ?? start

    func post(
      _ type: CGEventType, at point: ScreenPoint<AXSpace>, deltaFrom: ScreenPoint<AXSpace>? = nil
    ) {
      guard
        let event = CGEvent(
          mouseEventSource: source, mouseType: type, mouseCursorPosition: point.cgPoint,
          mouseButton: .left)
      else {
        FlashLog.error("[drag] could not create CGEvent for synthesized drag")
        return
      }
      event.flags = flags
      if let deltaFrom {
        event.setIntegerValueField(
          .mouseEventDeltaX, value: Int64((point.x - deltaFrom.x).rounded()))
        event.setIntegerValueField(
          .mouseEventDeltaY, value: Int64((point.y - deltaFrom.y).rounded()))
      }
      event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticMouseEventTag)
      event.post(tap: .cghidEventTap)
    }

    CGWarpMouseCursorPosition(start.cgPoint)
    CGAssociateMouseAndMouseCursorPosition(1)
    post(.mouseMoved, at: start, deltaFrom: previous)
    usleep(20_000)
    post(.leftMouseDown, at: start)
    // Dwell before the first movement: apps distinguish a drag from a sloppy
    // click by press duration + movement threshold, and Finder-style
    // spring-loading arms on the initial hold.
    usleep(60_000)
    var last = start
    for waypoint in dragWaypoints(from: start.cgPoint, to: end.cgPoint)
      .map({ ScreenPoint<AXSpace>($0) })
    {
      post(.leftMouseDragged, at: waypoint, deltaFrom: last)
      last = waypoint
      usleep(12_000)
    }
    // Dwell at the destination so hover-sensitive drop targets register the
    // pointer before the release commits the drop.
    usleep(60_000)
    post(.leftMouseUp, at: end)
    FlashLog.trace(
      "[drag] synthesize from=(\(Int(from.x)),\(Int(from.y))) "
        + "to=(\(Int(to.x)),\(Int(to.y))) flags=\(flags.rawValue)")
    return previous
  }

  /// Synthesize a two-click text selection: a plain click at `from` sets the
  /// caret, then a shift-click at `to` extends the selection — the standard
  /// macOS gesture, so it survives line wraps and never turns into an
  /// accidental drag of an already-selected range (which a down→dragged→up
  /// stream starting on a selection would). `modifiers` are applied to both
  /// clicks; shift is forced onto the second. The pointer stays at `to` unless
  /// `restoring` sends it back to where it was before the first click.
  ///
  /// `completion` runs on the main thread after both clicks have been posted.
  @discardableResult
  static func synthesizeSelection(
    from: ScreenPoint<NSSpace>,
    to: ScreenPoint<NSSpace>,
    modifiers: ClickModifiers = [],
    restoring restore: PointerRestore = .stay,
    completion: (() -> Void)? = nil
  ) -> Bool {
    releaseHeldButtonBeforeGesture()
    let screenH = ScreenSpace.primaryHeight
    let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
    clickQueue.async {
      let start = postSynthesizedClick(
        screenPoint: from, screenH: screenH, action: .leftClick, modifiers: modifiers,
        frontmostBundleID: frontmostBundleID)
      // Let the caret placement settle before extending — text views that are
      // still processing the first click interpret an instant shift-click as
      // one sloppy gesture instead of an extension.
      usleep(120_000)
      postSynthesizedClick(
        screenPoint: to, screenH: screenH, action: .leftClick,
        modifiers: modifiers.union(.shift),
        frontmostBundleID: frontmostBundleID)
      restorePointer(restore, gestureStart: start, screenH: screenH)
      if let completion { DispatchQueue.main.async(execute: completion) }
    }
    return true
  }

  /// The button `mouse button` or pointer mode's `v` holds down. Main thread
  /// only: every transition happens there, and the events it implies are
  /// queued on `clickQueue` in the same turn, so they post in order.
  private static var buttonHold = MouseButtonHold()

  static var heldButton: MouseButtonKind? { buttonHold.held?.button }

  /// Told, on main, each time the held button changes, with the hold now in
  /// place: HOLD follows it, whichever path pressed or
  /// released it — `mouse button`, pointer mode's `v`, an overlay cancel, a
  /// committed gesture freeing the buttons, quit.
  static var heldButtonDidChange: ((MouseButtonHold.Held?) -> Void)?

  /// Press, release, toggle or cancel `button` at `screenPoint` (NSScreen;
  /// the pointer's location for `mouse button`), held for `purpose`. A
  /// cancel drags back to where the button went down and lets go there.
  /// Returns what was posted.
  @discardableResult
  static func setMouseButton(
    _ state: MouseButtonState, _ button: MouseButtonKind, for purpose: ButtonHold,
    at screenPoint: ScreenPoint<NSSpace>
  ) -> [MouseButtonHold.Effect] {
    var releasePoint = screenPoint
    if state == .cancel, let held = buttonHold.held {
      // Queued on `clickQueue` ahead of the release below.
      let origin = ScreenPoint<NSSpace>(held.origin)
      moveCursor(to: origin)
      releasePoint = origin
    }
    let effects = buttonHold.apply(state, button, for: purpose, at: screenPoint.cgPoint)
    postButtonEffects(effects, at: releasePoint)
    if !effects.isEmpty { heldButtonDidChange?(buttonHold.held) }
    return effects
  }

  /// Let go of the held button, if any: Escape in a Flash overlay,
  /// `mode leave` and quit. Idempotent.
  @discardableResult
  static func releaseHeldButton(at screenPoint: ScreenPoint<NSSpace>) -> Bool {
    let effects = buttonHold.release()
    postButtonEffects(effects, at: screenPoint)
    if !effects.isEmpty { heldButtonDidChange?(nil) }
    return !effects.isEmpty
  }

  /// A committed click, drag or selection presses buttons of its own, so a
  /// held one is released first, where the pointer is, keeping every press
  /// paired with its release.
  private static func releaseHeldButtonBeforeGesture() {
    guard heldButton != nil else { return }
    releaseHeldButton(at: ScreenPoint<NSSpace>(NSEvent.mouseLocation))
  }

  private static func postButtonEffects(
    _ effects: [MouseButtonHold.Effect], at screenPoint: ScreenPoint<NSSpace>
  ) {
    guard !effects.isEmpty else { return }
    let screenH = ScreenSpace.primaryHeight
    let cgPoint = screenPoint.toAX(primaryHeight: screenH)
    clickQueue.async {
      let source = SyntheticEventSources.session
      for effect in effects {
        let button: MouseButtonKind
        let pressed: Bool
        switch effect {
        case .press(let pressedButton): (button, pressed) = (pressedButton, true)
        case .release(let releasedButton): (button, pressed) = (releasedButton, false)
        }
        guard
          let event = heldButtonEvent(
            button: button, pressed: pressed, at: cgPoint, source: source)
        else { continue }
        event.post(tap: .cghidEventTap)
        postedHeldButton = pressed ? button : nil
        FlashLog.trace("[button] \(pressed ? "press" : "release") button=\(button.rawValue)")
      }
    }
  }

  static func heldButtonEvent(
    button: MouseButtonKind, pressed: Bool, at point: ScreenPoint<AXSpace>,
    source: CGEventSource?
  ) -> CGEvent? {
    guard
      let event = CGEvent(
        mouseEventSource: source, mouseType: button.eventType(pressed: pressed),
        mouseCursorPosition: point.cgPoint, mouseButton: button.cgButton)
    else { return nil }
    clearInheritedMouseModifiers(on: event)
    event.setIntegerValueField(.mouseEventClickState, value: 1)
    event.setIntegerValueField(.eventSourceUserData, value: syntheticMouseEventTag)
    return event
  }

  /// The button whose press `clickQueue` posted and whose release it has
  /// not, confined to `clickQueue`. A delayed drag reads this rather than
  /// the main-thread hold, so it never lands after the release it follows.
  private static var postedHeldButton: MouseButtonKind?

  /// A text selection after a scroll: the page moved under a pointer that did not, and
  /// an app extends a drag selection only on a drag event. Re-posts the held
  /// button's drag where the pointer is, after the scroll's wheel steps and
  /// again once the app's own smooth scroll settles
  /// (`HoldSelection.catchUpDelays`). Nothing is posted once released.
  static func catchUpHeldSelection(afterScrollMs scrollMs: Int) {
    let start = DispatchTime.now()
    for delay in HoldSelection.catchUpDelays(scrollMs: scrollMs) {
      clickQueue.asyncAfter(deadline: start + .milliseconds(delay)) {
        guard let held = postedHeldButton, let location = pointerLocation(source: nil) else {
          return
        }
        pointerMoveEvent(
          to: location, from: location, holding: held, source: SyntheticEventSources.session)?
          .post(tap: .cghidEventTap)
      }
    }
  }

  /// Interpolated waypoints for a synthesized drag, excluding the start point
  /// and ending exactly on `to`. Roughly one waypoint per 40pt of travel,
  /// clamped to 2…`maxSteps` so short drags still produce a recognisable
  /// movement stream and long ones stay under ~200ms of dragged events.
  /// Pure and orientation-agnostic — operates on whatever coordinate space
  /// its inputs share.
  static func dragWaypoints(from: CGPoint, to: CGPoint, maxSteps: Int = 16) -> [CGPoint] {
    let dx = to.x - from.x
    let dy = to.y - from.y
    let distance = (dx * dx + dy * dy).squareRoot()
    let steps = max(2, min(maxSteps, Int(distance / 40)))
    return (1...steps).map { step in
      let fraction = CGFloat(step) / CGFloat(steps)
      return CGPoint(x: from.x + dx * fraction, y: from.y + dy * fraction)
    }
  }

  /// Move the visible pointer to `screenPoint` without clicking.
  ///
  /// A warp alone is invisible to the app under the pointer, so the
  /// destination never lights up its hover/highlight state. After the
  /// warp we deliver a single synthetic `mouseMoved` carrying the real
  /// delta from the old position, which the window server hit-tests like
  /// a genuine move (driving hover, tracking-area enter/exit, etc.).
  ///
  /// While a button is held (`mouse button`, pointer mode's `v`) the move is
  /// that button's drag, posted on `clickQueue` behind the press it follows,
  /// so pointer mode, `--move` commits and grid cursor-follow all drag.
  @discardableResult
  static func moveCursor(to screenPoint: ScreenPoint<NSSpace>) -> Bool {
    let screenH = ScreenSpace.primaryHeight
    let cgPoint = screenPoint.toAX(primaryHeight: screenH)
    let source = SyntheticEventSources.session
    let previous = pointerLocation(source: source) ?? cgPoint
    // The warp is immediate on every path: the next keystroke (a HOLD
    // `j`, a HOLD nudge) reads the pointer where this one left it, even
    // while the drag event is still queued behind the press it follows.
    warpCursor(to: cgPoint)
    if let held = heldButton {
      clickQueue.async {
        pointerMoveEvent(to: cgPoint, from: previous, holding: held, source: source)?
          .post(tap: .cghidEventTap)
      }
      return true
    }
    pointerMoveEvent(to: cgPoint, from: previous, source: source)?.post(tap: .cghidEventTap)
    return true
  }

}

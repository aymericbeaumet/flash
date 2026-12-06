import AppKit

enum OverlayKeyAction: Equatable {
  case cancel
  case backspace
  case commit(String, ClickModifiers)
  /// Tab / Shift-Tab: the same click on another surface.
  case switchSurface(HintSurfaceSwitch)
  case ignore
}

enum OverlayInputMode: Equatable {
  /// INSERT or disabled with nothing of Flash's on screen: keys belong to the
  /// focused app, and only mapped chords reach Flash.
  case passive
  /// A hint session (or its discovery walk) owns every key, in any base mode.
  case hints
  case normal
  case commandLine
}

/// Which interpreter owns keys while a hint session is up: label typing, the
/// mouse grid, or the one sub-state the session is in. A projection of
/// `HintSession`, pushed by the coordinator whenever the session changes.
enum HintKeyRoute: Equatable {
  case labels
  /// The mouse grid's keys, and whether the pointer follows its region.
  case grid(MouseGrid.Shape, cursorFollows: Bool)
  case search
  case pointer
  /// `mouse text`: the letter (or Space for word starts) before its hint label.
  case bigram
  /// `alert confirm`: the next key answers the question on screen.
  case confirmation
  /// `window switch`: the window list's labels and navigation keys.
  case switcher
}

/// Shared key-code and modifier primitives for the hint-session interpreters.
private enum OverlayKeyCode {
  static let escape: UInt16 = 53
  static let delete: UInt16 = 51
  static let returnKey: UInt16 = 36
  static let keypadEnter: UInt16 = 76
  static let space: UInt16 = 49
  static let tab: UInt16 = 48
  static let leftArrow: UInt16 = 123
  static let rightArrow: UInt16 = 124
  static let downArrow: UInt16 = 125
  static let upArrow: UInt16 = 126

  static let strictModifiers: NSEvent.ModifierFlags = [.command, .control, .option]

  static func isReturn(_ keyCode: UInt16) -> Bool {
    keyCode == returnKey || keyCode == keypadEnter
  }

  static func isCommitKey(_ keyCode: UInt16) -> Bool {
    isReturn(keyCode) || keyCode == space
  }

  static func arrowDirection(_ keyCode: UInt16) -> MouseGrid.Direction? {
    switch keyCode {
    case leftArrow: return .left
    case rightArrow: return .right
    case downArrow: return .down
    case upArrow: return .up
    default: return nil
    }
  }

  static func navigationDirection(_ char: Character, arrows: Alphabet.Navigation)
    -> MouseGrid.Direction?
  {
    switch char {
    case arrows.left: return .left
    case arrows.right: return .right
    case arrows.down: return .down
    case arrows.up: return .up
    default: return nil
    }
  }

  static func direction(keyCode: UInt16, char: Character?, arrows: Alphabet.Navigation)
    -> MouseGrid.Direction?
  {
    if let arrow = arrowDirection(keyCode) { return arrow }
    return char.flatMap { navigationDirection($0, arrows: arrows) }
  }

  static func strict(_ modifierFlags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
    modifierFlags.intersection(.modifierKeys).intersection(strictModifiers)
  }

  static func clickModifiers(
    for modifierFlags: NSEvent.ModifierFlags, magicModifiers: ClickModifiers
  ) -> ClickModifiers {
    ClickModifiers(
      eventFlags: modifierFlags.intersection(.modifierKeys), allowed: magicModifiers.union(.shift))
  }

  /// Validates that every held strict modifier (Cmd/Ctrl/Opt) is permitted by
  /// `magicModifiers`, returning the click modifiers (always allowing Shift)
  /// or `nil` when an unpermitted chord should cancel.
  static func validatedClickModifiers(
    for modifierFlags: NSEvent.ModifierFlags, magicModifiers: ClickModifiers
  ) -> ClickModifiers? {
    let flags = modifierFlags.intersection(.modifierKeys)
    let strictFlags = flags.intersection(strictModifiers)
    guard magicModifiers.isSuperset(of: ClickModifiers(eventFlags: strictFlags)) else {
      return nil
    }
    return ClickModifiers(eventFlags: flags, allowed: magicModifiers.union(.shift))
  }
}

/// The one keystroke a confirmation reads. Only `y` on the reference layout,
/// bare or shifted, accepts; every other key — Escape, `n`, Return, a chord —
/// closes the question without running anything.
enum ConfirmationInterpreter {
  static func accepts(charactersIgnoringModifiers: String?, modifierFlags: NSEvent.ModifierFlags)
    -> Bool
  {
    let flags = modifierFlags.intersection(.modifierKeys)
    guard flags.subtracting(.shift).isEmpty else { return false }
    return charactersIgnoringModifiers?.lowercased() == "y"
  }
}

/// One keystroke of the mouse grid.
enum MouseGridKeyCommand: Equatable {
  /// A cell's key, with the modifiers that ride a click it commits.
  case cell(Character, ClickModifiers)
  /// Bisect's home-row cluster: keep that half.
  case half(MouseGrid.Direction, ClickModifiers)
  /// Space: zoom into the centre pseudo-cell (or click its centre).
  case centre(ClickModifiers)
  /// Return: click the centre of the current region.
  case commitHere(ClickModifiers)
  /// Backspace: undo the last grid keystroke.
  case back
  /// Cmd- or Opt-Backspace: back to the whole display.
  case reset
  /// Arrows: slide the region by its own size.
  case move(MouseGrid.Direction)
  /// Shift-arrows: put the pointer on that edge of the region.
  case snap(MouseGrid.Direction)
  /// Tab / Shift-Tab: the next / previous display.
  case screen(Int)
  /// `` ` ``: toggle cursor-follow.
  case toggleFollow
  case cancel
}

enum MouseGridInputInterpreter {
  /// Key → grid command. `typed` is the key's character with Shift removed
  /// (see `OverlayPanel.gridTypedCharacters`); cells match by character, so
  /// remapped keyboards keep working. Escape, keys outside the grid and
  /// Command/Control/Option chords outside `magicModifiers` cancel.
  static func command(
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    typed: String?,
    shape: MouseGrid.Shape,
    magicModifiers: ClickModifiers
  ) -> MouseGridKeyCommand {
    let flags = modifierFlags.intersection(.modifierKeys)
    let strict = flags.intersection(OverlayKeyCode.strictModifiers)
    switch keyCode {
    case OverlayKeyCode.escape:
      return .cancel
    case OverlayKeyCode.delete:
      if !strict.isDisjoint(with: [.command, .option]) { return .reset }
      return strict.isEmpty ? .back : .cancel
    default:
      break
    }
    guard
      let click = OverlayKeyCode.validatedClickModifiers(
        for: flags, magicModifiers: magicModifiers)
    else { return .cancel }
    if OverlayKeyCode.isReturn(keyCode) { return .commitHere(click) }
    if keyCode == OverlayKeyCode.space { return .centre(click) }
    if keyCode == OverlayKeyCode.tab { return .screen(flags.contains(.shift) ? -1 : 1) }
    if let arrow = OverlayKeyCode.arrowDirection(keyCode) {
      return flags.contains(.shift) ? .snap(arrow) : .move(arrow)
    }
    guard let key = typed?.lowercased().first else { return .cancel }
    if key == "`" { return .toggleFollow }
    if case .bisect(let navigation) = shape,
      let direction = OverlayKeyCode.navigationDirection(key, arrows: navigation)
    {
      return .half(direction, click)
    }
    return shape.keys.contains { $0.contains(key) } ? .cell(key, click) : .cancel
  }
}

/// One keystroke of `mouse text`, before the hint label. Shift changes
/// the letter (smart case); it does not ride the click. Space switches an
/// empty query to word-start labels. Command, Control and Option are swallowed.
/// The label that follows is typed on the hint route, so this interpreter never
/// commits.
enum HintBigramCommand: Equatable {
  case append(Character)
  case wordStarts
  case backspace
  case cancel
}

/// What an EasyMotion key does besides the query and the hint label.
/// Escape stays with the interpreters (`cancel`). The leader and a mapping
/// that enters another mode end the jump first, then run.
enum BigramCaptureExit: Equatable {
  case stay
  case leader
  case mode(MappingCommand)
}

enum BigramCapture {
  static func exit(isLeader: Bool, chord: MappingCommand?, typed: MappingCommand?)
    -> BigramCaptureExit
  {
    if isLeader { return .leader }
    let action = chord ?? typed
    if action?.command?.changesMode == true, let action {
      return .mode(action)
    }
    return .stay
  }
}

enum HintBigramInterpreter {
  static func command(
    keyCode: UInt16,
    characters: String?,
    modifierFlags: NSEvent.ModifierFlags
  ) -> HintBigramCommand? {
    let strict = OverlayKeyCode.strict(modifierFlags)
    if keyCode == OverlayKeyCode.escape { return .cancel }
    if keyCode == OverlayKeyCode.delete { return strict.isEmpty ? .backspace : nil }
    if OverlayKeyCode.isReturn(keyCode) || keyCode == OverlayKeyCode.tab
      || OverlayKeyCode.arrowDirection(keyCode) != nil
    {
      // Return, tab and arrows are not characters of the query.
      return nil
    }
    guard strict.isEmpty else { return nil }
    if keyCode == OverlayKeyCode.space { return .wordStarts }
    guard let char = characters?.first else { return nil }
    if char == " " { return .wordStarts }
    guard !char.isNewline,
      char.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
    else { return nil }
    return .append(char)
  }
}

/// One keystroke of the `--search` sub-state (seek & click) or live `/` pivot:
/// type visible label text to filter the discovered targets, Tab / Shift-Tab /
/// Up / Down move the selection, Return commits it with the pending action, and
/// `Cmd+<label>` picks a visible hint label directly without leaving search.
enum HintSearchCommand: Equatable {
  case append(Character)
  case backspace
  /// Step selection forward (`+1`: Tab / Down) or backward (`-1`: Shift-Tab / Up).
  case step(Int)
  /// Hybrid instant pick (`Cmd+<label char>`).
  case pickLabel(Character)
  case commit
  case cancel
}

enum HintSearchInterpreter {
  static func command(
    keyCode: UInt16,
    charactersIgnoringModifiers: String?,
    modifierFlags: NSEvent.ModifierFlags
  ) -> HintSearchCommand? {
    let flags = modifierFlags.intersection(.modifierKeys)
    let strict = OverlayKeyCode.strict(flags)
    if keyCode == OverlayKeyCode.escape { return .cancel }
    if OverlayKeyCode.isReturn(keyCode) { return .commit }
    if keyCode == OverlayKeyCode.tab {
      guard strict.isEmpty else { return nil }
      return .step(flags.contains(.shift) ? -1 : 1)
    }
    if keyCode == OverlayKeyCode.downArrow { return strict.isEmpty ? .step(1) : nil }
    if keyCode == OverlayKeyCode.upArrow { return strict.isEmpty ? .step(-1) : nil }
    if keyCode == OverlayKeyCode.delete { return strict.isEmpty ? .backspace : nil }
    if strict == .command,
      let char = charactersIgnoringModifiers?.lowercased().first,
      !char.isWhitespace, !char.isNewline,
      char.isLetter || char.isNumber
    {
      return .pickLabel(char)
    }
    guard strict.isEmpty,
      let char = charactersIgnoringModifiers?.first
    else { return nil }
    if char == " " { return .append(" ") }
    guard !char.isWhitespace, !char.isNewline else { return nil }
    return .append(char)
  }

  /// Filter and rank targets by their visible text using `FuzzyMatcher`:
  /// exact containment > ordered subsequence > typo match, descending by score
  /// with original order as a deterministic tie-breaker. An empty query keeps
  /// everything in its original order.
  static func filter(_ hints: [AssignedHint], query: String) -> [AssignedHint] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return hints }
    let normalizedQuery = NormalModeDispatcher.normalizedSearchText(trimmed)
    if normalizedQuery.isEmpty {
      let needle = trimmed.lowercased()
      return hints.filter { searchText($0).contains(needle) }
    }
    let prepared = NormalModeDispatcher.PreparedFuzzyQuery(normalized: normalizedQuery)
    var scored: [(index: Int, score: Int, hint: AssignedHint)] = []
    scored.reserveCapacity(hints.count)
    for (index, hint) in hints.enumerated() {
      var bestScore: Int?
      if let label = hint.target.accessibilityLabel, !label.isEmpty {
        let normalizedLabel = NormalModeDispatcher.normalizedSearchText(label)
        if let score = NormalModeDispatcher.fuzzyScore(
          prepared: prepared, normalizedCandidate: normalizedLabel)
        {
          bestScore = max(bestScore ?? score, score + 25)
        }
      }
      if let url = hint.target.url, !url.isEmpty {
        let normalizedURL = NormalModeDispatcher.normalizedSearchText(url)
        if let score = NormalModeDispatcher.fuzzyScore(
          prepared: prepared, normalizedCandidate: normalizedURL)
        {
          bestScore = max(bestScore ?? score, score)
        }
      }
      if bestScore == nil, let role = hint.target.role, !role.isEmpty {
        let shortRole = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        for candidate in [shortRole, role] {
          let normalizedRole = NormalModeDispatcher.normalizedSearchText(candidate)
          if let score = NormalModeDispatcher.fuzzyScore(
            prepared: prepared, normalizedCandidate: normalizedRole)
          {
            bestScore = max(bestScore ?? (score - 10), score - 10)
          }
        }
      }
      if bestScore == nil, normalizedQuery.contains(" ") {
        let combined = NormalModeDispatcher.normalizedSearchText(searchText(hint))
        if let score = NormalModeDispatcher.fuzzyScore(
          prepared: prepared, normalizedCandidate: combined)
        {
          bestScore = score - 10
        }
      }
      if let score = bestScore {
        scored.append((index: index, score: score, hint: hint))
      }
    }
    scored.sort { lhs, rhs in
      if lhs.score != rhs.score { return lhs.score > rhs.score }
      return lhs.index < rhs.index
    }
    return scored.map(\.hint)
  }

  static func searchText(_ hint: AssignedHint) -> String {
    let role = hint.target.role
    let shortRole: String? =
      role.flatMap { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 }
    return [hint.target.accessibilityLabel, hint.target.url, shortRole, role]
      .compactMap { $0 }
      .joined(separator: " ")
      .lowercased()
  }

  static func subsequenceMatch(_ text: String, _ query: String) -> Bool {
    var cursor = query.startIndex
    for char in text {
      guard cursor < query.endIndex else { return true }
      if char == query[cursor] {
        cursor = query.index(after: cursor)
      }
    }
    return cursor >= query.endIndex
  }
}

/// One keystroke of pointer mode (`mouse pointer`): freestyle cursor control
/// with vim movement, in-place clicks, a drag toggle, and a committing click.
enum PointerModeCommand: Equatable {
  /// Unit direction in NSScreen coordinates (+y is up); `fine` (shift held)
  /// moves by the 2px precision step regardless of acceleration.
  case move(dx: Int, dy: Int, fine: Bool)
  case clickLeft
  case clickMiddle
  case clickRight
  /// Return / space: left click, then exit pointer mode; NORMAL recaptures,
  /// as after a mouse-grid commit.
  case commitClick
  /// `v`: press the primary button in place; the next toggle releases it —
  /// movement in between is a drag.
  case toggleDrag
  case exit
}

enum PointerModeInterpreter {
  static func command(
    keyCode: UInt16,
    charactersIgnoringModifiers: String?,
    modifierFlags: NSEvent.ModifierFlags,
    arrows: Alphabet.Navigation = .qwerty
  ) -> PointerModeCommand? {
    if keyCode == OverlayKeyCode.escape { return .exit }
    if OverlayKeyCode.isCommitKey(keyCode) { return .commitClick }
    let char = charactersIgnoringModifiers?.lowercased().first
    if let direction = OverlayKeyCode.direction(keyCode: keyCode, char: char, arrows: arrows) {
      let fine = modifierFlags.contains(.shift)
      switch direction {
      case .left: return .move(dx: -1, dy: 0, fine: fine)
      case .right: return .move(dx: 1, dy: 0, fine: fine)
      case .down: return .move(dx: 0, dy: -1, fine: fine)
      case .up: return .move(dx: 0, dy: 1, fine: fine)
      }
    }
    switch char {
    case "m": return .clickLeft
    case ",": return .clickMiddle
    case ".": return .clickRight
    case "v": return .toggleDrag
    case "q": return .exit
    default: return nil
    }
  }

  /// Pixels for one movement keystroke. Sustained autorepeat accelerates from
  /// the base step by `acceleration` per repeat toward `maximum`; shift
  /// always moves by the 2px fine step. The defaults are `[hints]
  /// pointer_step`, `pointer_acceleration` and `pointer_max_step`.
  static func step(
    streak: Int, fine: Bool, base: Int = 12, acceleration: Int = 6, maximum: Int = 90
  ) -> CGFloat {
    if fine { return 2 }
    let ceiling = CGFloat(max(1, max(base, maximum)))
    return min(
      CGFloat(max(1, base)) + CGFloat(max(0, streak)) * CGFloat(max(0, acceleration)), ceiling)
  }

  /// A movement within `windowMs` of the previous one (autorepeat cadence)
  /// extends the acceleration streak; a pause resets it.
  static func nextStreak(previous: Int, sinceLastMoveMs: Int?, windowMs: Int = 120) -> Int {
    guard let ms = sinceLastMoveMs, ms <= windowMs else { return 0 }
    return previous + 1
  }
}

enum OverlayInputInterpreter {
  static func action(
    keyCode: UInt16,
    modifierFlags: NSEvent.ModifierFlags,
    charactersIgnoringModifiers: String?,
    magicModifiers: ClickModifiers = .defaultMagic
  ) -> OverlayKeyAction {
    if keyCode == OverlayKeyCode.escape || keyCode == OverlayKeyCode.space
      || OverlayKeyCode.arrowDirection(keyCode) != nil
    {
      return .cancel
    }

    let independentModifiers = modifierFlags.intersection(.modifierKeys)
    let strictModifiers = independentModifiers.intersection(OverlayKeyCode.strictModifiers)
    guard
      let clickModifiers = OverlayKeyCode.validatedClickModifiers(
        for: independentModifiers, magicModifiers: magicModifiers)
    else { return .cancel }

    if keyCode == OverlayKeyCode.delete {
      return strictModifiers.isEmpty ? .backspace : .cancel
    }
    // Tab moves the same click to the grid; Shift-Tab widens it to the screen
    // and back. A chord on Tab is nothing the labels know.
    if keyCode == OverlayKeyCode.tab {
      guard strictModifiers.isEmpty else { return .cancel }
      return .switchSurface(independentModifiers.contains(.shift) ? .scope : .grid)
    }

    guard let chars = charactersIgnoringModifiers, !chars.isEmpty else {
      return .ignore
    }
    return .commit(chars, clickModifiers)
  }
}

/// Hint typing lives in a custom NSPanel subclass so character input is
/// strictly scoped to the overlay window. Normal-mode mappings are interpreted
/// through `processNormalModeKey`; configured modified mappings are handled by
/// the Carbon registry outside the panel.
extension OverlayPanel {
  override func keyUp(with event: NSEvent) {
    if !keyboardCaptureActive, coordinator?.handleLeaderKeyUp(event) == true { return }
    super.keyUp(with: event)
  }

  override func keyDown(with event: NSEvent) {
    if inputMode == .commandLine {
      super.keyDown(with: event)
      return
    }
    if !handleOverlayKeyEvent(event) {
      super.keyDown(with: event)
    }
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if inputMode == .normal {
      return handleOverlayKeyEvent(event, swallowIgnored: true)
    }

    if inputMode == .commandLine {
      if coordinator?.overlayDidHandleMapping(event) == true { return true }
      if handleCommandLineControlKey(event) { return true }
      if handleCommandLineEditingShortcut(event) { return true }
      return super.performKeyEquivalent(with: event)
    }
    if coordinator?.overlayDidHandleMapping(event) == true {
      return true
    }

    let modifiers = event.modifierFlags.intersection(.modifierKeys)
    guard
      modifiers.contains(.command) || modifiers.contains(.option) || modifiers.contains(.control)
    else {
      return super.performKeyEquivalent(with: event)
    }
    return handleOverlayKeyEvent(event, swallowIgnored: modifiers.contains(.command))
  }

  /// Evaluates `event` through `NormalModeInterpreter` with sequence/repeat
  /// timeout handling. When `commitState` is `false` (synchronous tap
  /// prediction), computes the exact transition without mutating pending state
  /// or emitting logs and caches it for the immediate deferred dispatch of the
  /// same event.
  func evaluateNormalModeTransition(
    for event: NSEvent,
    now: Date = Date(),
    suppressTimeout: Bool = false,
    commitState: Bool,
    precomputedKeys: KeyCharacters? = nil
  ) -> NormalModeTransition {
    var pending = normalModePending
    var repeatAnchor = normalModeRepeatAnchor
    let pendingBeforeTimeout = pending
    let repeatAnchorBeforeTimeout = repeatAnchor

    if commitState, let cached = predictedNormalEvaluation {
      predictedNormalEvaluation = nil
      if cached.eventTimestamp == event.timestamp,
        cached.keyCode == event.keyCode,
        cached.modifierFlagsRaw == event.modifierFlags.rawValue,
        cached.pendingBefore == pendingBeforeTimeout,
        cached.repeatAnchorBefore == repeatAnchorBeforeTimeout,
        cached.evaluationRevision == normalModeEvaluationRevision,
        cached.recordingMacro == normalModeRecordingMacro,
        cached.suppressTimeout == suppressTimeout
      {
        let transition = cached.transition
        FlashLog.trace(
          "[input] normal pending_before=\(pendingBeforeTimeout) "
            + "pending_after=\(transition.pending) action=\(transition.action?.diagnosticDescription ?? "nil") "
            + "repeat=\(transition.repeatCount) repeat_anchor=\(transition.repeatAnchor ?? "nil")")
        normalModePending = transition.pending
        normalModeRepeatAnchor = transition.repeatAnchor
        if !transition.pending.isEmpty {
          normalModePendingUpdatedAt = now
        }
        if transition.repeatAnchor != nil {
          normalModeRepeatAnchorUpdatedAt = now
        }
        return transition
      }
    }

    if !suppressTimeout,
      NormalModeInterpreter.pendingSequenceTimedOut(
        pending: pending,
        lastInputAt: normalModePendingUpdatedAt,
        now: now,
        timeoutMs: normalModeSequenceTimeoutMs)
    {
      // A mapping prefix expires; what Vim itself waits on (a count, a
      // register, a mark or macro name, a character search) waits for this key.
      let expired = NormalModeInterpreter.expiredPending(
        pending, mappings: normalModeMappings)
      if commitState {
        FlashLog.trace(
          "[input] normal pending_timeout pending=\(pending) kept=\(expired == pending) "
            + "timeout_ms=\(normalModeSequenceTimeoutMs)")
        normalModePending = expired
      }
      pending = expired
    }
    if !suppressTimeout,
      NormalModeInterpreter.pendingSequenceTimedOut(
        pending: repeatAnchor ?? "",
        lastInputAt: normalModeRepeatAnchorUpdatedAt,
        now: now,
        timeoutMs: normalModeSequenceTimeoutMs)
    {
      if commitState {
        FlashLog.trace(
          "[input] normal repeat_timeout anchor=\(repeatAnchor ?? "nil") "
            + "timeout_ms=\(normalModeSequenceTimeoutMs)")
        normalModeRepeatAnchor = nil
      }
      repeatAnchor = nil
    }
    let keys = precomputedKeys ?? keyCharacters(for: event)
    let transition = NormalModeInterpreter.interpret(
      pending: pending,
      repeatAnchor: repeatAnchor,
      keyCode: event.keyCode,
      modifierFlags: event.modifierFlags,
      characters: keys.characters,
      charactersIgnoringModifiers: keys.ignoringModifiers,
      mappings: normalModeMappings,
      recordingMacro: normalModeRecordingMacro)
    if commitState {
      FlashLog.trace(
        // No key codes or characters: NORMAL swallows whatever the user types,
        // and the log must never record keystrokes (hard constraint 2).
        "[input] normal pending_before=\(pendingBeforeTimeout) "
          + "pending_after=\(transition.pending) action=\(transition.action?.diagnosticDescription ?? "nil") "
          + "repeat=\(transition.repeatCount) repeat_anchor=\(transition.repeatAnchor ?? "nil")")
      normalModePending = transition.pending
      normalModeRepeatAnchor = transition.repeatAnchor
      if !transition.pending.isEmpty {
        normalModePendingUpdatedAt = now
      }
      if transition.repeatAnchor != nil {
        normalModeRepeatAnchorUpdatedAt = now
      }
    } else {
      predictedNormalEvaluation = PredictedNormalEvaluation(
        eventTimestamp: event.timestamp,
        keyCode: event.keyCode,
        modifierFlagsRaw: event.modifierFlags.rawValue,
        pendingBefore: pendingBeforeTimeout,
        repeatAnchorBefore: repeatAnchorBeforeTimeout,
        evaluationRevision: normalModeEvaluationRevision,
        recordingMacro: normalModeRecordingMacro,
        suppressTimeout: suppressTimeout,
        transition: transition)
    }
    return transition
  }

  /// Pure main-actor tap prediction helper shared by `AppDelegate.predictTapTransition`:
  /// resolves the `MappingCommand` that `event` will dispatch in HYPER or NORMAL
  /// without mutating pending sequence state.
  func predictHyperOrNormalAction(
    for event: NSEvent,
    effectiveMode: Mode,
    currentSpeculative: KeyboardCaptureTap.SpeculativeTapMode?,
    hyperMatcher: HyperKeyMatcher?,
    leaderAtom: String?,
    sequenceTimeoutMs: Int,
    whichKeyShown: Bool,
    mappingAction: (NSEvent) -> MappingCommand?
  ) -> MappingCommand? {
    if effectiveMode.isHyper {
      let keys = keyCharacters(for: event)
      if let matcher = hyperMatcher, matcher.mayMatch(keyCode: Int64(event.keyCode)) {
        if NormalModeInterpreter.isHyperKey(
          matcher: matcher,
          keyCode: event.keyCode,
          modifierFlags: event.modifierFlags,
          characters: keys.characters,
          charactersIgnoringModifiers: keys.ignoringModifiers)
        {
          return nil
        }
      }
      let now = Date()
      var currentHyperPending = hyperPending
      var currentFallbackPending = leaderFallbackPending
      if !whichKeyShown {
        if NormalModeInterpreter.pendingSequenceTimedOut(
          pending: currentHyperPending, lastInputAt: hyperPendingUpdatedAt, now: now,
          timeoutMs: sequenceTimeoutMs)
        {
          currentHyperPending = ""
        }
        if let fallback = currentFallbackPending,
          NormalModeInterpreter.pendingSequenceTimedOut(
            pending: fallback, lastInputAt: leaderFallbackUpdatedAt, now: now,
            timeoutMs: sequenceTimeoutMs)
        {
          currentFallbackPending = nil
        }
      }
      let atom = hyperMatcher?.atom
      let result = HyperKeyRouter.route(
        hyperPending: currentHyperPending,
        leaderFallbackPending: currentFallbackPending,
        leaderAtom: leaderAtom == atom ? atom : nil,
        keyCode: event.keyCode,
        modifierFlags: event.modifierFlags,
        characters: keys.characters,
        charactersIgnoringModifiers: keys.ignoringModifiers,
        hyperMappings: hyperModeMappings,
        normalMappings: normalModeMappings)
      return result.transition.action
    }

    guard effectiveMode.flashMode == .normal,
      inputMode == .normal || currentSpeculative == .normal
    else { return nil }

    var precomputedKeys: KeyCharacters?
    if let matcher = hyperMatcher, matcher.mayMatch(keyCode: Int64(event.keyCode)) {
      let keys = keyCharacters(for: event)
      precomputedKeys = keys
      if NormalModeInterpreter.isHyperKey(
        matcher: matcher,
        keyCode: event.keyCode,
        modifierFlags: event.modifierFlags,
        characters: keys.characters,
        charactersIgnoringModifiers: keys.ignoringModifiers)
      {
        return nil
      }
    }

    let strict = event.modifierFlags.intersection([.command, .control, .option])
    if !strict.isEmpty,
      !NormalModeInterpreter.pendingClaimsKey(
        normalModePending, event: event, mappings: normalModeMappings),
      let action = mappingAction(event)
    {
      return action
    }

    return evaluateNormalModeTransition(
      for: event, suppressTimeout: whichKeyShown, commitState: false,
      precomputedKeys: precomputedKeys
    ).action
  }

  /// Runs one key through the normal-mode interpreter and dispatches the
  /// resulting action while the overlay panel owns keyboard input.
  func processNormalModeKey(_ event: NSEvent) {
    guard let coordinator = coordinator else { return }
    // The tap path claims the leader hold before it gets here. The key-window
    // fallback is the only other reader of NORMAL keys.
    if !keyboardCaptureActive, coordinator.handleLeaderHoldKeyDown(event) { return }
    let transition = evaluateNormalModeTransition(for: event, commitState: true)
    coordinator.overlayDidHandleNormalMode(
      transition.action,
      repeatCount: transition.repeatCount)
  }

  /// Route a key delivered by the global keyboard tap (NORMAL / hints capture
  /// that no longer relies on key-window focus). The tap already decided this
  /// key is ours; here we just dispatch it the same way `keyDown` /
  /// `performKeyEquivalent` would when the panel owned the key event.
  @discardableResult
  func handleTapCapturedKey(_ event: NSEvent) -> Bool {
    switch inputMode {
    case .normal:
      processNormalModeKey(event)
      return true
    case .hints:
      return handleOverlayKeyEvent(event)
    case .commandLine:
      return handleBufferedCommandLineKey(event)
    case .passive:
      return false
    }
  }

  /// Delivers a rapid key swallowed while the command line was still opening
  /// (`SpeculativeTapMode.command`, e.g. `:` followed immediately by `q`) so it
  /// lands in the prompt instead of being dropped or leaking to the app behind.
  private func handleBufferedCommandLineKey(_ event: NSEvent) -> Bool {
    let strict = OverlayKeyCode.strict(event.modifierFlags)
    if OverlayKeyCode.isReturn(event.keyCode) {
      let flags = event.modifierFlags.intersection(.modifierKeys)
      if flags.contains(.option), !flags.contains(.command), !flags.contains(.control) {
        coordinator?.overlayDidSubmitCommandLine(commandLineText, variant: .option)
        return true
      }
      if strict.isEmpty {
        if flags.contains(.shift) {
          coordinator?.overlayDidSubmitCommandLine(commandLineText, variant: .shift)
        } else {
          coordinator?.overlayDidSubmitCommandLine(commandLineText)
        }
        return true
      }
    }
    if strict.isEmpty {
      if event.keyCode == OverlayKeyCode.escape {
        if coordinator?.overlayDidCancelDictationIfRecording() == true {
          return true
        }
        coordinator?.overlayDidCancelCommandLine()
        return true
      }
    }
    if handleCommandLineEditingShortcut(event) { return true }
    if let editor = commandTextField.currentEditor() as? NSTextView {
      editor.keyDown(with: event)
      return true
    }
    guard strict.isEmpty else { return false }
    if event.keyCode == OverlayKeyCode.tab {
      return coordinator?.overlayDidInsertCommandLineSelection() ?? false
    }
    if event.keyCode == OverlayKeyCode.delete {
      guard commandLineCursorIndex > 0, commandLineCursorIndex <= commandLineText.count else {
        return false
      }
      var updated = commandLineText
      let removeAt = updated.index(updated.startIndex, offsetBy: commandLineCursorIndex - 1)
      updated.remove(at: removeAt)
      coordinator?.overlayDidUpdateCommandLine(
        updated, cursorIndex: commandLineCursorIndex - 1, resetSelection: true)
      return true
    }
    guard let chars = event.characters, !chars.isEmpty,
      chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
    else { return false }
    var updated = commandLineText
    let clamped = min(max(commandLineCursorIndex, 0), updated.count)
    let insertAt = updated.index(updated.startIndex, offsetBy: clamped)
    updated.insert(contentsOf: chars, at: insertAt)
    coordinator?.overlayDidUpdateCommandLine(
      updated, cursorIndex: clamped + chars.count, resetSelection: true)
    return true
  }

  @discardableResult
  private func handleOverlayKeyEvent(_ event: NSEvent, swallowIgnored: Bool = false) -> Bool {
    guard let coordinator = coordinator else { return false }
    if event.keyCode == OverlayKeyCode.escape,
      event.modifierFlags.intersection(.modifierKeys).isEmpty,
      coordinator.overlayDidCancelDictationIfRecording()
    {
      return true
    }
    if inputMode == .normal {
      return handleNormalModeKeyEvent(event)
    }

    if inputMode == .commandLine { return false }

    // Escape and a mode change end an EasyMotion jump. The letter and its
    // hint must not keep the keyboard once the user has left that jump.
    if coordinator.overlayEndsBigramCapture(for: event) { return true }

    // Labels, the grid, pointer and adjustment read keys by position on the
    // reference layout; search matches visible text, so it keeps what was
    // actually typed.
    let keys = keyCharacters(for: event)
    let flags = event.modifierFlags.intersection(.modifierKeys)
    // A sub-state owns every key while active — including chords that would
    // otherwise hit the Carbon mapping registry, so a stray mapping can't fire
    // mid-session.
    switch hintKeyRoute {
    case .labels:
      break
    case .grid(let shape, _):
      // Mappings keep their precedence (a mapped chord can replace the grid),
      // then the grid owns every other key.
      if coordinator.overlayDidHandleMapping(event) { return true }
      let typed = Self.gridTypedCharacters(
        shiftHeld: flags.contains(.shift),
        unshifted: keys.unshifted,
        ignoringModifiers: keys.ignoringModifiers)
      coordinator.overlayDidGrid(
        MouseGridInputInterpreter.command(
          keyCode: event.keyCode, modifierFlags: flags, typed: typed, shape: shape,
          magicModifiers: magicModifiers))
      return true
    case .search:
      let searchChars =
        flags.contains(.command) ? keys.ignoringModifiers : event.charactersIgnoringModifiers
      if let command = HintSearchInterpreter.command(
        keyCode: event.keyCode,
        charactersIgnoringModifiers: searchChars,
        modifierFlags: flags)
      {
        coordinator.overlayDidSearch(
          command,
          clickModifiers: OverlayKeyCode.clickModifiers(for: flags, magicModifiers: magicModifiers))
      }
      return true
    case .pointer:
      if let command = PointerModeInterpreter.command(
        keyCode: event.keyCode,
        charactersIgnoringModifiers: keys.ignoringModifiers,
        modifierFlags: flags,
        arrows: keyboardNavigation)
      {
        coordinator.overlayDidPointer(command)
      }
      return true
    case .bigram:
      if let command = HintBigramInterpreter.command(
        keyCode: event.keyCode,
        characters: keys.characters,
        modifierFlags: flags)
      {
        coordinator.overlayDidBigram(command)
      }
      return true
    case .confirmation:
      // The question owns every key, mapped chords included: nothing else may
      // fire while the user is deciding.
      coordinator.overlayDidConfirm(
        accepted: ConfirmationInterpreter.accepts(
          charactersIgnoringModifiers: keys.ignoringModifiers,
          modifierFlags: flags))
      return true
    case .switcher:
      // The list owns every key: no mapping fires while a window is being
      // chosen.
      guard let switching = coordinator as? OverlayWindowSwitching else { return true }
      if let command = WindowSwitcherInterpreter.command(
        keyCode: event.keyCode, typed: keys.ignoringModifiers,
        modifierFlags: flags)
      {
        switching.overlayDidSwitchWindow(command)
      }
      return true
    }

    // Plain unmodified letters can never match a modified native mapping;
    // skip the Carbon/mappings table lookup on the hint-typing hot path.
    let isPlainUnmodifiedLetter =
      flags.isEmpty
      && keys.ignoringModifiers.map { $0.count == 1 && $0.first?.isLetter == true } == true
    if !isPlainUnmodifiedLetter, coordinator.overlayDidHandleMapping(event) {
      return true
    }

    // Hardcoded dismissal keys. Not configurable on purpose: arrows /
    // escape / space are common "abort what I was about to do" signals in
    // every macOS app, and matching that intuition keeps the overlay out of
    // the user's way. The mouse grid gives them meanings of its own through
    // its own route above. Scrolling is handled separately by a global event
    // monitor (see OverlayPanel.installScrollMonitor).
    switch OverlayInputInterpreter.action(
      keyCode: event.keyCode,
      modifierFlags: flags,
      charactersIgnoringModifiers: keys.ignoringModifiers,
      magicModifiers: magicModifiers)
    {
    case .cancel:
      coordinator.overlayDidCancel()
      return true
    case .backspace:
      coordinator.overlayDidUpdatePrefix("__BACKSPACE__")
      return true
    case .commit(let chars, let clickModifiers):
      coordinator.overlayDidCommit(prefix: chars, clickModifiers: clickModifiers)
      return true
    case .switchSurface(let kind):
      (coordinator as? OverlaySurfaceSwitching)?.overlayDidSwitchSurface(kind)
      return true
    case .ignore:
      return swallowIgnored
    }
  }

  /// How the interpreters read `event`: its own characters, or those of
  /// `[app] keyboard_layout`'s reference layout (one table lookup).
  func keyCharacters(for event: NSEvent) -> KeyCharacters {
    KeyCharacters.read(
      layout: keyboardLayout, keyCode: event.keyCode, modifierFlags: event.modifierFlags,
      characters: event.characters, ignoringModifiers: event.charactersIgnoringModifiers,
      unshifted: { event.characters(byApplyingModifiers: []) })
  }

  /// The character a grid key selects. With Shift held the event's
  /// characters are shifted (Shift-1 is `!`), so the key is re-read without
  /// modifiers and Shift only rides the click. Without Shift the event's own
  /// characters stand: synthesized events (the native oracle posts key code 0
  /// with a unicode string) carry text a key-code translation would lose.
  static func gridTypedCharacters(
    shiftHeld: Bool, unshifted: String?, ignoringModifiers: String?
  ) -> String? {
    guard shiftHeld, let unshifted, !unshifted.isEmpty else { return ignoringModifiers }
    return unshifted
  }

  private func handleNormalModeKeyEvent(_ event: NSEvent) -> Bool {
    guard let coordinator else { return false }
    // A half-typed sequence, mark, macro or register name reads the next key
    // itself, unless a chord no mapping continues it with breaks it
    // (`NormalModeInterpreter.pendingClaimsKey`).
    if !NormalModeInterpreter.pendingClaimsKey(
      normalModePending, event: event, mappings: normalModeMappings),
      coordinator.overlayDidHandleMapping(event)
    {
      return true
    }
    // Anything unclaimed is interpreted or consumed by `NormalModeInterpreter`,
    // keeping NORMAL hermetic.
    processNormalModeKey(event)
    return true
  }

  /// Handles `⌘a` / `⌘c` / `⌘x` / `⌘v` / `⌘z` / `⌘⇧z` while the
  /// command-line is up, and `⌘p`, which pins the selected clipboard row. AppKit normally wires these via the Edit menu
  /// (which translates the key equivalent into the matching action and
  /// invokes it on the responder chain), but Flash is `LSUIElement` and
  /// ships no main menu — there's nothing to do the translation, and
  /// the field editor's standard implementations never get a chance to
  /// run. We do the translation here for the small set of edit
  /// shortcuts everyone expects from a single-line text input.
  private func handleCommandLineEditingShortcut(_ event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.modifierKeys)
    guard modifiers.contains(.command) else { return false }
    // ⌘+Return / ⌘+Keypad-Enter: force-submit the selected flashlight
    // candidate (insert canonical token if it's a bang, then dispatch /
    // open). Plain Return is insert-first and only opens inferred
    // finishers; `<cmd+cr>` is the explicit "act on this now" signal.
    if event.keyCode == 36 || event.keyCode == 76 {
      coordinator?.overlayDidForceSubmitCommandLineSelection()
      return true
    }
    // Cmd+1..Cmd+9: instant jump to visible Flashlight row 1..9.
    if modifiers.intersection([.control, .option, .shift]).isEmpty,
      let rowIndex = WindowSwitcherInterpreter.digitRowIndex(
        keyCode: event.keyCode, typed: event.charactersIgnoringModifiers)
    {
      if coordinator?.overlayDidSelectCommandLineIndex(rowIndex) == true {
        return true
      }
    }
    // The user's Karabiner Unix bindings translate Ctrl-E into Cmd-Right
    // (and Ctrl-A into Cmd-Left) before the event reaches us. Those modified
    // arrow events are eligible for `performKeyEquivalent`, so let the
    // command field's editor consume them here instead of letting the panel
    // swallow them before `doCommandBy:` can see the corresponding selector.
    if modifiers.intersection([.control, .option]).isEmpty,
      !modifiers.contains(.shift),
      let editor = commandTextField.currentEditor() as? NSTextView
    {
      switch event.keyCode {
      case 123:  // Cmd-Left
        editor.moveToBeginningOfLine(nil)
        commandLineCursorIndex = commandTextFieldCursorIndex()
        return true
      case 124:  // Cmd-Right
        editor.setSelectedRange(
          NSRange(location: editor.string.utf16.count, length: 0))
        commandLineCursorIndex = commandTextFieldCursorIndex()
        return true
      default:
        break
      }
    }
    guard
      let char = event.charactersIgnoringModifiers?.lowercased().first,
      let editor = commandTextField.currentEditor() as? NSTextView
    else { return false }
    let isShift = modifiers.contains(.shift)
    switch char {
    case "p" where !isShift:
      // Pin the selected clipboard history row; nothing else uses ⌘P here.
      return coordinator?.overlayDidTogglePinOfCommandLineSelection() ?? false
    case "a" where !isShift:
      editor.selectAll(nil)
    case "c" where !isShift:
      editor.copy(nil)
    case "x" where !isShift:
      editor.cut(nil)
    case "v" where !isShift:
      editor.pasteAsPlainText(nil)
    case "z" where !isShift:
      editor.undoManager?.undo()
    case "z" where isShift:
      editor.undoManager?.redo()
    default:
      return false
    }
    return true
  }
}

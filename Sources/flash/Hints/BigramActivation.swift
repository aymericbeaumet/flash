import AppKit
import FlashCore

extension AppDelegate {
  private var bigramSearcher: BigramSearch {
    if bigramSearch == nil {
      bigramSearch = BigramSearch(queue: monitor.axQueue)
    }
    return bigramSearch!
  }

  func activateMouseText(_ command: MouseCommand, contextOverride: AppContext?) {
    guard prepareHintActivation(.text(command, contextOverride)) else { return }
    let base = focusedAboutContext() ?? contextOverride ?? currentNonFlashActivationContext()
    guard let base else {
      FlashLog.debug("[bigram] no_context")
      endHintActivationEmpty(bundleIdentifier: nil, path: "no_context", surface: "bigram")
      applyModeOverlay()
      return
    }
    guard let context = monitor.hintContext(inFrontOf: base) else {
      // An authentication prompt is in front: nothing is walked or clicked.
      endHintActivationEmpty(
        bundleIdentifier: base.bundleIdentifier, path: "refused_surface", surface: "bigram")
      applyModeOverlay()
      return
    }
    guard !context.frontWindowFrame.isNull, !context.frontWindowFrame.isInfinite,
      !context.frontWindowFrame.isEmpty
    else {
      FlashLog.debug("[bigram] no_window pid=\(context.processID)")
      endHintActivationEmpty(
        bundleIdentifier: context.bundleIdentifier, path: "no_window", surface: "bigram")
      applyModeOverlay()
      return
    }
    guard isAccessibilityTrusted() else {
      promptForAccessibility()
      FlashLog.debug("[bigram] accessibility_denied pid=\(context.processID)")
      endHintActivationEmpty(
        bundleIdentifier: context.bundleIdentifier, path: "accessibility_denied",
        surface: "bigram", countsForApp: false)
      applyModeOverlay()
      return
    }
    switch command {
    case .click, .move, .gesture, .drag, .select: break
    default:
      endHintActivationEmpty(
        bundleIdentifier: context.bundleIdentifier, path: "bad_command", surface: "bigram",
        countsForApp: false)
      applyModeOverlay()
      return
    }

    hintSession.command = command
    hintSession.surface = .targets
    hintSession.phase = .bigram
    hintSession.bigramQuery = ""
    hintSession.bigramWordStarts = false
    hintSession.prefix = ""
    hintSession.sourceAppPID = context.processID
    applyModeOverlay()
    let screenH = ScreenSpace.primaryHeight
    let windowEntries = WindowSnapshot.readEntries(primaryH: screenH)
    let syntheticOccluders = currentSyntheticOccluders()
    bigramSearcher.start(
      context: context, screenH: screenH,
      discoverFrame: { [weak self] context in
        guard let self else { return context.frontWindowFrame }
        return self.monitor.providerFrame(for: context, primaryH: screenH)
      },
      discoverDiscoveryFrame: { [weak self] context in
        guard let self else {
          return AppMonitor.DiscoveryFrame(
            providerContext: context,
            visibleRegions: context.frontWindowFrame.isNull ? [] : [context.frontWindowFrame],
            occlusion: nil)
        }
        return self.monitor.resolveDiscoveryFrame(
          for: context, primaryH: screenH, windowEntries: windowEntries,
          syntheticOccluders: syntheticOccluders)
      },
      requestTextGrid: { [weak self] context, reply in
        guard let self else { return reply(nil) }
        self.monitor.requestTextGrid(for: context, completion: reply)
      },
      deliver: { [weak self] result in
        self?.presentBigramMatches(result)
      })
  }

  func presentBigramMatches(_ result: BigramSearch.Result) {
    guard result.generation == bigramSearch?.currentGeneration else { return }
    guard case .bigram = hintSession.phase else { return }
    if result.isWordStarts {
      guard hintSession.bigramWordStarts else { return }
    } else {
      guard !hintSession.bigramWordStarts, hintSession.bigramQuery == result.query else { return }
    }
    let panel = self.overlay!
    let (statusBarYields, letterSurfaces) = MainActor.assumeIsolated {
      (panel.statusBarYieldsToNativeMenuBar, panel.statusBarLetterSurfaces())
    }
    let barVisible = statusBarVisible && !statusBarYields && !frontmostAppIsFullScreen
    let barLetters: [(target: JumpTarget, popup: StatusBarPopupRegion?)] =
      result.isWordStarts
      ? []
      : Self.statusBarLetterTargets(
        query: result.query, command: hintSession.command,
        surfaces: letterSurfaces,
        activeWindowFrame: result.windowFrame,
        barVisible: barVisible)
    for letter in barLetters {
      if let popup = letter.popup {
        hintSession.statusBarPopupSnapshots[letter.target.id] = popup
      }
    }
    let targets = result.targets + barLetters.map(\.target)
    FlashLog.debug(
      "[bigram] matches=\(targets.count) word_starts=\(result.isWordStarts) "
        + "query_len=\(result.query.count) runs=\(result.runCount) "
        + "status_letters=\(barLetters.count)")
    guard !targets.isEmpty else { return }
    // For character jumps, the label is always a bigram (or longer, once
    // matches outgrow the alphabet). For Space word-starts, use the normal
    // configured minLength so single-key labels stay available.
    let hints =
      result.isWordStarts
      ? assignHints(targets, region: result.windowFrame)
      : assignHints(
        targets, minLength: max(2, config.hints.minLength), region: result.windowFrame)
    guard !hints.isEmpty else { return }
    hintSession.hints = hints
    hintSession.prefix = ""
    hintSession.phase = .labels(anchor: nil)
    if !barLetters.isEmpty {
      MainActor.assumeIsolated { panel.captureStatusBarHintSnapshot() }
    }
    presentHints(
      hints, prepared: .miss, outcome: .miss, bundleIdentifier: result.bundleIdentifier,
      surface: "bigram")
  }

  func overlayEndsBigramCapture(for event: NSEvent) -> Bool {
    guard hintSession.isBigramCapture else { return false }
    let strict = event.modifierFlags.intersection([.command, .control, .option])
    // Bare Escape is the interpreters' cancel, for the query and the labels.
    if event.keyCode == 53, strict.isEmpty { return false }
    let panel = self.overlay!
    let (keys, normalMappings) = MainActor.assumeIsolated {
      (panel.keyCharacters(for: event), panel.normalModeMappings)
    }
    let isLeader =
      config.mode.resolvedHyperMatcher.map {
        NormalModeInterpreter.isHyperKey(
          matcher: $0,
          keyCode: event.keyCode,
          modifierFlags: event.modifierFlags,
          characters: keys.characters,
          charactersIgnoringModifiers: keys.ignoringModifiers)
      } ?? false
    let chord = strict.isEmpty ? nil : mappings.action(for: event)
    let typed: MappingCommand? =
      strict.isEmpty
      ? NormalModeInterpreter.interpret(
        pending: "",
        keyCode: event.keyCode,
        modifierFlags: event.modifierFlags,
        characters: keys.characters,
        charactersIgnoringModifiers: keys.ignoringModifiers,
        mappings: normalMappings
      ).action
      : nil
    switch BigramCapture.exit(isLeader: isLeader, chord: chord, typed: typed) {
    case .stay:
      return false
    case .leader:
      cancelOverlay()
      _ = handleLeaderHoldKeyDown(event)
      return true
    case .mode(let action):
      cancelOverlay()
      performMappingCommand(action)
      return true
    }
  }

  func overlayDidBigram(_ command: HintBigramCommand) {
    cancelPostClickInsertProbe(reason: "key")
    switch command {
    case .cancel:
      cancelOverlay()
    case .backspace:
      guard case .bigram = hintSession.phase else { return }
      if hintSession.bigramWordStarts {
        hintSession.bigramWordStarts = false
        bigramSearch?.setQuery("")
        return
      }
      guard var query = hintSession.bigramQuery, !query.isEmpty else { return }
      query.removeLast()
      hintSession.bigramQuery = query
      bigramSearch?.setQuery(query)
    case .wordStarts:
      guard case .bigram = hintSession.phase,
        !hintSession.bigramWordStarts,
        let query = hintSession.bigramQuery, query.isEmpty
      else { return }
      hintSession.bigramWordStarts = true
      bigramSearch?.setWordStarts()
    case .append(let character):
      guard case .bigram = hintSession.phase,
        !hintSession.bigramWordStarts,
        var query = hintSession.bigramQuery, query.isEmpty
      else { return }
      query.append(character)
      hintSession.bigramQuery = query
      bigramSearch?.setQuery(query)
    }
  }

  /// Backspace on the first hint label of a bigram session returns to the
  /// query with its last character removed.
  func retreatFromBigramLabels() {
    let panel = self.overlay!
    MainActor.assumeIsolated { panel.hide() }
    bigramSearch?.setQuery(hintSession.bigramQuery ?? "")
  }
}

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FlashCore
import FlashProviders

/// Activation pipeline: from a `URLCommand` (CLI / Apple Event / native
/// mapping) to the OverlayPanel showing hint chips. Handles the
/// activation generation token, the prepared-model lookup, and the
/// no-targets / accessibility-revoked exit paths.
extension AppDelegate {
  static let statusBarHoverHintRole = "FlashStatusBarHover"
  static let statusBarProviderID = "statusbar"

  // MARK: Activation

  func activateMouseTarget(
    _ command: MouseCommand, contextOverride: AppContext?, preferredPID: pid_t? = nil,
    forceOCR: Bool = false
  ) {
    let request: HintActivationRequest =
      forceOCR ? .targetOCR(command, contextOverride) : .target(command, contextOverride)
    guard prepareHintActivation(request) else { return }
    activate(
      command: command,
      contextOverride: focusedAboutContext() ?? contextOverride,
      preferredPID: preferredPID,
      forceOCR: forceOCR)
  }

  /// Shape `mouse grid` draws for `config`: keyboard matrix (`grid`) or
  /// halves and quadrants (`bisect`).
  static func mouseGridShape(for config: Config) -> MouseGrid.Shape {
    switch config.hints.gridStyle {
    case .grid:
      return .keyboard(config.resolvedMouseGridKeys)
    case .bisect:
      return .bisect(Alphabet.navigation(layoutName: config.positionLayoutName))
    }
  }

  func activateMouseGrid(_ request: MouseGridRequest, contextOverride: AppContext?) {
    guard prepareHintActivation(.grid(request, contextOverride)) else { return }
    let context = contextOverride ?? currentNonFlashContext() ?? normalModeContext()
    let layouts = WindowMover.screenLayouts(
      statusBarReservesSpace: statusBarVisible, statusBarMonitor: config.statusBar.monitor)
    let pointer = NSEvent.mouseLocation
    let shape = Self.mouseGridShape(for: config)
    // `--zoom-to-depth` starts under the pointer, so on the pointer's display.
    guard
      let start = MouseGrid.initialRegion(
        context: request.zoomToDepth == nil ? context : nil, layouts: layouts, pointer: pointer,
        includeStatusBar: statusBarVisible)
    else {
      applyModeOverlay()
      return
    }
    var root = start.root
    var screenIndex = start.screenIndex
    if request.windowScoped,
      let windowFrame =
        overlay.activeWindowBorderFrame
        ?? context.flatMap({ activeWindowBorder.frames[$0.processID] })
        ?? context.flatMap({ ctx in
          windowLayoutManager.preparedWindows.first(where: {
            $0.pid == ctx.processID && $0.isFocused
          })?.frame
            ?? windowLayoutManager.preparedWindows.first(where: { $0.pid == ctx.processID })?.frame
        }),
      windowFrame.width >= MouseGrid.minimumTerminalSize,
      windowFrame.height >= MouseGrid.minimumTerminalSize
    {
      let ownerIndex = WindowMover.screenIndex(forFrame: windowFrame, screens: layouts)
      let clipped = windowFrame.intersection(layouts[ownerIndex].frame)
      if !clipped.isNull,
        clipped.width >= MouseGrid.minimumTerminalSize,
        clipped.height >= MouseGrid.minimumTerminalSize
      {
        root = clipped
        screenIndex = ownerIndex
      } else {
        root = windowFrame
        screenIndex = ownerIndex
      }
    }
    var navigation = MouseGrid.Navigation(root: root, screenIndex: screenIndex)
    if let depth = request.zoomToDepth {
      navigation.zoom(
        toward: pointer, depth: depth, shape: shape, steps: config.hints.mouseGridSteps)
    }
    var session = hintSession
    session.sourceAppPID = context?.processID
    session.command = request.mouse
    session.surface = .grid
    session.gridShape = shape
    session.gridCursorFollows = config.hints.mouseGridCursorFollow
    session.prefix = ""
    hintSession = session
    let panel = self.overlay!
    let debugConfig = config.debug
    let gridOpacity = Float(config.hints.mouseGridOpacity)
    MainActor.assumeIsolated {
      panel.debugConfig = debugConfig
      panel.mouseGridOpacity = gridOpacity
    }
    displayMouseGrid(navigation)
  }

  private func activate(
    command: MouseCommand, contextOverride: AppContext?, preferredPID: pid_t? = nil,
    forceOCR: Bool = false
  ) {
    MainThreadActivity.note("activation")
    FlashLog.trace(
      "[activation] begin command=\(command) mode=\(flashMode) "
        + "hints=\(hintSession.hints.count) in_flight=\(activationInFlight) gen=\(activationGen)")
    // Mission Control or App Exposé shrinks every window into a thumbnail:
    // the Dock's view is what is on screen to press.
    if let view = missionControlView {
      activateMissionControlHints(command, view: view)
      return
    }

    let resolved: AppMonitor.ActivationTarget?
    if let contextOverride {
      resolved = monitor.activationTarget(overriding: contextOverride)
    } else {
      resolved = currentNonFlashActivationTarget(preferredPID: preferredPID)
    }
    guard let target = resolved else {
      FlashLog.debug("[activation] no target app")
      FlashLog.trace(
        "[activation] no_context mode=\(flashMode) target_override=\(contextOverride != nil)")
      endHintActivationEmpty(bundleIdentifier: nil, path: "no_context", surface: "targets")
      applyModeOverlay()
      return
    }
    if target.fallback == nil, flashMode == .normal, target.context.processID != getpid() {
      normalModeTargetPID = target.context.processID
    }
    // An authentication prompt in front refuses hints: nothing behind it is
    // walked or clicked either, so no command answers it for the user.
    if let refusedBy = target.refusedBy {
      FlashLog.debug("[activation] refused_surface bundle=\(refusedBy)")
      endHintActivationEmpty(
        bundleIdentifier: refusedBy, path: "refused_surface", surface: "targets")
      applyModeOverlay()
      return
    }
    // A context menu the target app reported open is what `f` labels.
    let walkRoot = AppContext.WalkRoot.activation(
      openMenuPID: nativeSurfaceOwnership.openMenuPID, targetPID: target.context.processID,
      tapLive: keyboardCaptureTap != nil && !secureInputObserved)
    let context =
      walkRoot == .openMenus
      ? AppContext(
        bundleIdentifier: target.context.bundleIdentifier, processID: target.context.processID,
        runningApp: target.context.runningApp, frontWindowFrame: target.context.frontWindowFrame,
        allScreensFrame: target.context.allScreensFrame, displays: target.context.displays,
        walkRoot: .openMenus,
        menus: nativeSurfaceOwnership.openMenus,
        accessibilityTreeWoken: target.context.accessibilityTreeWoken)
      : target.context
    FlashLog.debug(
      "[activation] target pid=\(context.processID) bundle=\(context.bundleIdentifier) "
        + "source=\(contextOverride == nil ? "focused" : "override") root=\(walkRoot)"
    )
    hintSession.sourceAppPID = context.processID
    hintSession.command = command
    hintSession.surface = .targets

    let panel = self.overlay!
    let debugConfig = config.debug
    MainActor.assumeIsolated {
      panel.debugConfig = debugConfig
    }

    if !isAccessibilityTrusted() {
      promptForAccessibility()
      FlashLog.debug(
        "[activation] accessibility_denied pid=\(context.processID) "
          + "bundle=\(context.bundleIdentifier)"
      )
      endHintActivationEmpty(
        bundleIdentifier: context.bundleIdentifier, path: "accessibility_denied",
        surface: "targets", countsForApp: false)
      applyModeOverlay()
      return
    }

    if forceOCR {
      let hasPermission =
        registry.ocrSource?.hasScreenRecordingPermission
        ?? OCRHintSource.defaultScreenRecordingPermissionCheck()
      if !hasPermission {
        promptForScreenRecordingForOCR()
        FlashLog.debug(
          "[activation] screen_recording_denied pid=\(context.processID) "
            + "bundle=\(context.bundleIdentifier)")
        endHintActivationEmpty(
          bundleIdentifier: context.bundleIdentifier, path: "screen_recording_denied",
          surface: "targets", countsForApp: false)
        applyModeOverlay()
        return
      }
    }

    // Synchronous prepared-model fast path: check BEFORE `applyModeOverlay()`
    // so a prepared hit transitions directly into visible hints in one pass
    // without painting an intermediate empty `.hints` surface.
    if !forceOCR,
      let prepared = monitor.tryPreparedDiscovery(
        context: context, windowEntries: target.windowEntries)
    {
      finishTargetActivation(
        prepared.hints, discovery: prepared.outcome, context: context, command: command,
        generation: activationLifecycle.generation, syncModeSurfaceWithoutRender: true)
      return
    }

    let myGen = activationLifecycle.begin()
    // Route through the single projection-driven writer (which yields `.hints`
    // while a walk is in flight) instead of a direct `overlay.inputMode` poke, so
    // inputMode + capture can't drift from the mode.
    applyModeOverlay()
    FlashLog.trace(
      "[activation] dispatch_discover gen=\(myGen) pid=\(context.processID) "
        + "bundle=\(context.bundleIdentifier)")
    // A repair still waiting on the app stops once this activation is gone.
    let isCurrent: () -> Bool = { [weak self] in
      self?.activationLifecycle.isCurrent(myGen) ?? false
    }
    let finish: (AppContext, [AssignedHint], DiscoveryOutcome) -> Void = {
      [weak self] context, discovered, discovery in
      self?.finishTargetActivation(
        discovered, discovery: discovery, context: context, command: command, generation: myGen)
    }
    monitor.discoverAsync(
      context: context, windowEntries: target.windowEntries, forceOCR: forceOCR,
      isCurrent: isCurrent
    ) { [weak self] discovered, discovery in
      guard let self else { return }
      // A covering surface with nothing to press (a volume or brightness
      // display, a panel still drawing) gives `f` back to the app it covers.
      if discovered.isEmpty, let fallback = target.fallback, isCurrent() {
        FlashLog.debug(
          "[activation] covering_empty pid=\(context.processID) "
            + "bundle=\(context.bundleIdentifier) fallback_pid=\(fallback.processID)")
        self.hintSession.sourceAppPID = fallback.processID
        // Strip the empty covering surface's PID from `windowEntries` so an
        // invisible/backdrop cover cannot zero out the underlying app's
        // `visibleRegions` during the fallback walk.
        let fallbackEntries = Self.windowEntriesExcludingCover(
          target.windowEntries, coverPID: context.processID)
        self.monitor.discoverAsync(
          context: fallback, windowEntries: fallbackEntries,
          extraIgnoringPids: [context.processID], forceOCR: forceOCR, isCurrent: isCurrent
        ) { discovered, discovery in
          finish(fallback, discovered, discovery)
        }
        return
      }
      finish(context, discovered, discovery)
    }
  }

  /// The end of a target activation: what discovery found over `context`,
  /// with the status bar's spans, labelled and shown.
  private func finishTargetActivation(
    _ discovered: [AssignedHint], discovery: DiscoveryOutcome, context: AppContext,
    command: MouseCommand, generation myGen: UInt64,
    syncModeSurfaceWithoutRender: Bool = false
  ) {
    self.activationLifecycle.complete(token: myGen)
    // `--copy-url` and `--copy-text` label only the targets with a URL or
    // text to copy, relabelled so they get the shortest labels; none left is
    // an empty discovery.
    let hints: [AssignedHint]
    switch command {
    case .copyURL:
      hints = self.assignHints(
        Self.urlTargets(discovered.map(\.target)), region: context.frontWindowFrame)
    case .copyText:
      hints = self.assignHints(
        Self.textTargets(discovered.map(\.target)), region: context.frontWindowFrame)
    default:
      hints = discovered
    }
    FlashLog.trace(
      "[activation] discover_complete gen=\(myGen) current_gen=\(self.activationGen) "
        + "hints=\(hints.count) mode=\(self.flashMode)")
    // The walk is done; gate is open for the next activation
    // regardless of whether *this* walk's result is still relevant. A stale
    // activation's probe went with its session; the current session's
    // probe belongs to the activation that replaced it.
    guard self.activationLifecycle.isCurrent(myGen) else {
      FlashLog.debug(
        "[activation] stale_generation pid=\(context.processID) "
          + "bundle=\(context.bundleIdentifier)"
      )
      return
    }
    // Click and move hints (`f`, `mf`) also label the status bar's
    // interactive spans, but only on the active window's screen and only when
    // Flash's status bar is actually visible (not yielded to the native menu
    // bar or hidden behind a full-screen app).
    let panel = self.overlay!
    let (statusBarYields, statusBarInteractions) = MainActor.assumeIsolated {
      (panel.statusBarYieldsToNativeMenuBar, panel.statusBarInteractionsByScreen)
    }
    let barVisible =
      self.statusBarVisible && !statusBarYields && !self.frontmostAppIsFullScreen
    let statusBarHints = Self.statusBarHintTargets(
      for: command, screens: statusBarInteractions,
      activeWindowFrame: context.frontWindowFrame, barVisible: barVisible)
    let statusBarTargets = statusBarHints.map(\.target)
    for hint in statusBarHints {
      if let popup = hint.popup {
        self.hintSession.statusBarPopupSnapshots[hint.target.id] = popup
      }
    }

    if hints.isEmpty {
      // Empty result is also the symptom of accessibility
      // permission being revoked between activations: AX walks
      // silently return [] when the process is no longer trusted.
      // Cheap to re-check — and we want the permission banner to
      // appear instead of the user staring at nothing. Surface it
      // regardless of any status-bar links (which don't need AX).
      if !PermissionCheck.isAccessibilityTrusted {
        self.cachedAccessibilityTrusted = false
        self.promptForAccessibility()
        FlashLog.debug(
          "[activation] accessibility_revoked pid=\(context.processID) "
            + "bundle=\(context.bundleIdentifier)"
        )
        self.endHintActivationEmpty(
          bundleIdentifier: context.bundleIdentifier, path: "accessibility_revoked",
          surface: "targets", countsForApp: false)
        self.applyModeOverlay()
        return
      }
      if statusBarTargets.isEmpty {
        FlashLog.debug(
          "[activation] no_targets pid=\(context.processID) "
            + "bundle=\(context.bundleIdentifier)"
        )
        self.endHintActivationEmpty(
          bundleIdentifier: context.bundleIdentifier, path: discovery.path, surface: "targets")
        self.applyModeOverlay()
        return
      }
    }
    // Keep app targets' prepared labels untouched whenever status-bar targets
    // can receive disjoint prefix-free labels incrementally, avoiding a full
    // main-thread HintAssigner pass over all app targets on prepared hits.
    let displayHints: [AssignedHint]
    if statusBarTargets.isEmpty {
      displayHints = hints
    } else if hints.isEmpty {
      displayHints = self.assignHints(statusBarTargets, region: context.frontWindowFrame)
    } else {
      displayHints = self.assignAppendingHints(
        existing: hints, additional: statusBarTargets, region: context.frontWindowFrame)
    }
    self.hintSession.hints = displayHints
    self.hintSession.prefix = ""
    if syncModeSurfaceWithoutRender {
      let mode = self.modeStore.mode
      let surface = ModeSurface(
        label: self.modeLabelText(mode.label),
        style: mode.badgeStyle,
        barVisible: self.statusBarVisible && !self.frontmostAppIsFullScreen,
        capturesInput: false)
      MainActor.assumeIsolated {
        panel.setModeSurface(surface, render: false)
      }
    }
    if !statusBarTargets.isEmpty {
      MainActor.assumeIsolated { panel.captureStatusBarHintSnapshot() }
    }
    // An app that yielded nothing while status-bar segments still show is
    // logged as shown, with `outcome=empty`: the activation drew hints, but
    // the app's discovery found none.
    self.presentHints(
      displayHints, prepared: discovery.prepared,
      outcome: HintLatencyProbe.outcome(discovery, appHints: hints.count),
      bundleIdentifier: context.bundleIdentifier, surface: "targets", missReason: discovery.miss,
      missContext: discovery.missContext)
    if command.isSearch {
      // Seek & click: the panel routes subsequent keys to the search
      // interpreter instead of hint-prefix typing.
      self.hintSession.phase = .search(.init(allHints: displayHints))
      self.updateSearchSelectionMarker()
    }
    FlashLog.debug(
      "[activation] displayed pid=\(context.processID) "
        + "bundle=\(context.bundleIdentifier) hints=\(displayHints.count) "
        + "status_segments=\(statusBarTargets.count)"
    )
  }

  /// Assign prefix-free hint labels over `targets` using the active alphabet —
  /// the same policy `AppMonitor` uses, so a re-assembled hint set (app targets
  /// + status-bar links) stays consistent with a plain discovery result.
  /// `previous` keeps the labels of targets that persist (`--multi`).
  /// `region` is the window or screen the targets were found in, which
  /// `[hints] label_order` measures against; nil uses their bounding box.
  func assignHints(
    _ targets: [JumpTarget], preserving previous: [AssignedHint] = [], minLength: Int? = nil,
    region: CGRect? = nil
  ) -> [AssignedHint] {
    return HintAssigner.assign(
      targets: targets,
      alphabet: HintAlphabet(config.resolvedAlphabet),
      minLength: minLength ?? config.hints.minLength,
      order: config.hints.labelOrder,
      region: region,
      preserving: previous)
  }

  func assignAppendingHints(
    existing: [AssignedHint], additional: [JumpTarget], region: CGRect? = nil
  ) -> [AssignedHint] {
    return HintAssigner.assignAppending(
      existing: existing,
      additional: additional,
      alphabet: HintAlphabet(config.resolvedAlphabet),
      minLength: config.hints.minLength,
      order: config.hints.labelOrder,
      region: region)
  }

  /// Hint targets for the interactive spans of the Flash status bar on the
  /// active window's screen (`OverlayPanel.statusBarHintRegions`), each with
  /// the popup a pointer on it opens. Every click and move session gets the
  /// same targets — `f` and `cf` included — and only the commit differs
  /// (`statusBarHintCommit`). Empty when the bar is hidden or the active
  /// window is on a screen without a bar.
  /// The targets `mouse target --copy-url` labels: those carrying a URL.
  static func urlTargets(_ targets: [JumpTarget]) -> [JumpTarget] {
    targets.filter { !($0.url ?? "").isEmpty }
  }

  /// The targets `mouse target --copy-text` labels: those with text.
  static func textTargets(_ targets: [JumpTarget]) -> [JumpTarget] {
    targets.filter { !($0.accessibilityLabel ?? "").trimmed.isEmpty }
  }

  /// Drop entries belonging to an empty covering surface before falling back
  /// to the app underneath so the cover cannot occlude the fallback walk.
  static func windowEntriesExcludingCover(
    _ entries: [WindowSnapshot.Entry]?, coverPID: pid_t
  ) -> [WindowSnapshot.Entry]? {
    entries?.filter { $0.pid != coverPID }
  }

  static func statusBarHintTargets(
    for command: MouseCommand, screens: [StatusBarScreenInteractions],
    activeWindowFrame windowFrame: CGRect, barVisible: Bool = true
  ) -> [(target: JumpTarget, popup: StatusBarPopupRegion?)] {
    guard barVisible else { return [] }
    switch command {
    case .click, .move: break
    default: return []
    }
    guard !screens.isEmpty, !windowFrame.isNull else { return [] }
    func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
      let r = a.intersection(b)
      return r.isNull ? 0 : r.width * r.height
    }
    guard
      let best = screens.max(by: {
        overlapArea($0.screenFrame, windowFrame) < overlapArea($1.screenFrame, windowFrame)
      }),
      overlapArea(best.screenFrame, windowFrame) > 0
    else { return [] }
    return best.hints.enumerated().map { idx, region in
      // A short frame on the visible text: its 2pt height makes `chipFrame`
      // centre the chip on the bar band's midline and anchor it to the text's
      // leading edge (the text is wider than a chip), and its centre is the
      // text's centre, where the commit acts.
      let text = region.textBounds
      let frame = CGRect(
        x: text.minX, y: region.point.y - 1, width: max(text.width, 1), height: 2)
      switch region.action {
      case .click(let url):
        return (
          JumpTarget(
            id: "statusbar_click_\(idx)_\(url.absoluteString)",
            frame: frame,
            role: "AXLink",
            url: url.absoluteString,
            providerID: statusBarProviderID),
          region.popup
        )
      case .hover(let popup):
        return (
          JumpTarget(
            id: "statusbar_hover_\(idx)_\(popup.name)",
            frame: frame,
            role: statusBarHoverHintRole,
            url: nil,
            providerID: statusBarProviderID),
          region.popup
        )
      }
    }
  }

  /// What committing a status-bar hint does: what the pointer would do there.
  enum StatusBarHintCommit: Equatable {
    /// Follow the link or range action the hint carried.
    case follow(URL)
    /// Move the pointer onto the span's text, opening the popup it hovers.
    case hover
    /// Right-click: pin the popup under the span. A span with no popup does
    /// nothing, the same as a physical right-click on the bar.
    case pin
  }

  /// Where a status-bar hint acts. `f` uses the rendered hint chip's centre
  /// clamped inside the span (falling back to the span's centre when no chip
  /// frame is supplied). `s` uses the same point as a window letter: one point
  /// left of the glyph centre.
  static func statusBarHintPoint(
    _ frame: CGRect, bigram: Bool, chipFrame: CGRect? = nil, selectingThrough: Bool = false
  ) -> CGPoint {
    if bigram {
      return BigramMatcher.clickPoint(in: frame, selectingThrough: selectingThrough)
    }
    if let chipFrame {
      return clampPointInside(CGPoint(x: chipFrame.midX, y: chipFrame.midY), rect: frame)
    }
    return CGPoint(x: frame.midX, y: frame.midY)
  }

  /// A primary click follows a link or range. A right-click pins the popup.
  /// A move, or a primary click on popup-only text, hovers.
  static func statusBarHintCommit(command: MouseCommand, url: URL?) -> StatusBarHintCommit {
    if case .click(.rightClick, _) = command { return .pin }
    if case .click(.leftClick, _) = command, let url { return .follow(url) }
    return .hover
  }

  /// One hint per matching glyph on the status bar of the active window's
  /// screen — the bar `f` adds to the window. A glyph inside an interactive
  /// span carries that span's link or popup, so committing it does what `f`
  /// does there. A glyph on plain bar text still jumps: the commit moves the
  /// pointer onto the letter. Every click and move uses the same glyphs as
  /// `f`'s spans, on the same midline, so the chips line up.
  static func statusBarLetterTargets(
    query: String, command: MouseCommand, surfaces: [StatusBarLetterSurface],
    activeWindowFrame windowFrame: CGRect, barVisible: Bool = true
  ) -> [(target: JumpTarget, popup: StatusBarPopupRegion?)] {
    guard barVisible else { return [] }
    switch command {
    case .click, .move: break
    default: return []
    }
    guard query.count == 1, !surfaces.isEmpty, !windowFrame.isNull else { return [] }
    func overlapArea(_ screen: CGRect) -> CGFloat {
      let hit = screen.intersection(windowFrame)
      return hit.isNull ? 0 : hit.width * hit.height
    }
    guard
      let surface = surfaces.max(by: {
        overlapArea($0.screenFrame) < overlapArea($1.screenFrame)
      }),
      overlapArea(surface.screenFrame) > 0
    else { return [] }
    var located: [(frame: CGRect, region: StatusBarHintRegion?)] = []
    for run in surface.runs {
      let haystack = run.text as NSString
      for occurrence in BigramMatcher.occurrences(in: run.text, query: query) {
        let prefix = haystack.substring(to: occurrence.location)
        let slice = haystack.substring(
          with: NSRange(location: occurrence.location, length: occurrence.length))
        let columns = StatusFormatCells.width(slice, styles: false)
        guard columns > 0 else { continue }
        let before = StatusFormatCells.width(prefix, styles: false)
        let width = CGFloat(columns) * run.cellWidth
        let originX: CGFloat
        if run.centered {
          let total = CGFloat(StatusFormatCells.width(run.text, styles: false)) * run.cellWidth
          originX = run.frame.midX - total / 2
        } else {
          originX = run.frame.minX
        }
        // The same 2pt midline `f` uses for a span, so the chip centres on
        // the bar instead of anchoring to the top of a taller run.
        let frame = CGRect(
          x: originX + CGFloat(before) * run.cellWidth, y: run.frame.midY - 1,
          width: width, height: 2)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        located.append((frame, statusBarRegion(containing: center, among: surface.regions)))
      }
    }
    return located.enumerated().map { ordinal, item in
      let popup = item.region?.popup
      switch item.region?.action {
      case .click(let url):
        return (
          JumpTarget(
            id: "statusbar_letter_\(ordinal)_\(url.absoluteString)",
            frame: item.frame,
            role: "AXLink",
            url: url.absoluteString,
            providerID: statusBarProviderID),
          popup
        )
      case .hover, nil:
        let name = popup?.name ?? "text"
        return (
          JumpTarget(
            id: "statusbar_letter_\(ordinal)_\(name)",
            frame: item.frame,
            role: statusBarHoverHintRole,
            url: nil,
            providerID: statusBarProviderID),
          popup
        )
      }
    }
  }

  /// The interactive span a letter sits in. A link inside a popup wins over
  /// the popup's own hover span, and a smaller span wins over a larger one.
  private static func statusBarRegion(
    containing point: CGPoint, among regions: [StatusBarHintRegion]
  ) -> StatusBarHintRegion? {
    func rank(_ region: StatusBarHintRegion) -> (Int, CGFloat) {
      let click: Int
      if case .click = region.action {
        click = 0
      } else {
        click = 1
      }
      return (click, region.rect.width * region.rect.height)
    }
    return regions.filter { $0.rect.containsInclusive(point) }.min { lhs, rhs in
      let left = rank(lhs)
      let right = rank(rhs)
      if left.0 != right.0 { return left.0 < right.0 }
      return left.1 < right.1
    }
  }

  /// `mouse target --scope=screen`: hints across the front-most surface of
  /// every app on the focused window's screen. Runs the explicit slower path
  /// (`discoverScreenAsync`) — the focused-app prepared model is never used,
  /// and each app's walk completes whole or is dropped whole.
  func activateScreenScopeHints(_ command: MouseCommand) {
    guard prepareHintActivation(.screen(command)) else { return }
    // Mission Control already shows every app on every display.
    if let view = missionControlView {
      activateMissionControlHints(command, view: view)
      return
    }
    guard let context = currentNonFlashContext() ?? normalModeContext() else {
      FlashLog.debug("[screen] no target app")
      applyModeOverlay()
      return
    }
    hintSession.sourceAppPID = context.processID
    hintSession.command = command
    hintSession.surface = .targets
    hintSession.prefix = ""
    let panel = self.overlay!
    let debugConfig = config.debug
    MainActor.assumeIsolated { panel.debugConfig = debugConfig }
    if !isAccessibilityTrusted() {
      promptForAccessibility()
      applyModeOverlay()
      return
    }
    let myGen = activationLifecycle.begin()
    applyModeOverlay()
    // A walk still stepping through apps stops once this activation is gone.
    let isCurrent: () -> Bool = { [weak self] in
      self?.activationLifecycle.isCurrent(myGen) ?? false
    }
    monitor.discoverScreenAsync(focusedContext: context, isCurrent: isCurrent) {
      [weak self] hints in
      guard let self else { return }
      self.activationLifecycle.complete(token: myGen)
      guard self.activationLifecycle.isCurrent(myGen) else { return }
      guard !hints.isEmpty else {
        FlashLog.debug("[screen] no_targets")
        self.endHintActivationEmpty(
          bundleIdentifier: context.bundleIdentifier, path: "screen_scope", surface: "screen")
        self.applyModeOverlay()
        return
      }
      self.hintSession.hints = hints
      self.hintSession.prefix = ""
      self.presentHints(
        hints, prepared: .miss, outcome: .miss, bundleIdentifier: context.bundleIdentifier,
        surface: "screen")
      FlashLog.debug("[screen] displayed hints=\(hints.count)")
    }
  }

  /// `scroll target`: hint-label the focused window's scroll areas.
  /// Committing runs the `move` command — the pointer lands inside the
  /// chosen area, and `Scroller.scrollWheelPoint` already prefers the cursor's
  /// position, so every subsequent scroll verb targets that area with no
  /// Scroller state at all. A single area short-circuits to a direct move.
  func activateScrollTargetHints() {
    guard prepareHintActivation(.scroll) else { return }
    guard let context = currentNonFlashContext() ?? normalModeContext() else {
      applyModeOverlay()
      return
    }
    let token = activationLifecycle.begin()
    applyModeOverlay()
    let pid = context.processID
    let screenH = ScreenSpace.primaryHeight
    let windowEntries = WindowSnapshot.readEntries(primaryH: screenH)
    let displayFrames = MainActor.assumeIsolated {
      OverlayPanel.currentScreenSnapshot().screens.map(\.frame)
    }
    let syntheticOccluders = currentSyntheticOccluders()
    let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let allowLag = monitor.allowFrontmostLayerLag(for: pid)
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let walked = AccessibilityProvider.walkedWindow(
        pid: pid, bundleIdentifier: context.bundleIdentifier, screenH: screenH)
      let visibleRegions: [CGRect]?
      if let windowEntries {
        let snapshot = WindowSnapshot.build(
          entries: windowEntries,
          focusedPid: pid,
          frontmostPID: frontmostPID,
          ignoringPids: [getpid()],
          walkedWindowFrame: walked?.frame
            ?? (context.frontWindowFrame.isNull ? nil : context.frontWindowFrame),
          walkedWindowNumber: walked?.windowNumber ?? context.activeWindowNumber,
          displayFrames: displayFrames.isEmpty ? nil : displayFrames,
          syntheticOccluders: syntheticOccluders,
          allowFrontmostLayerLag: allowLag)
        visibleRegions = snapshot.visibleRegions[pid] ?? []
      } else {
        visibleRegions = nil
      }
      let targets = NormalModeDispatcher.scrollAreaTargets(
        pid: pid, screenH: screenH, bundleIdentifier: context.bundleIdentifier,
        visibleRegions: visibleRegions)
      DispatchQueue.main.async {
        guard let self, self.activationLifecycle.complete(token: token) else { return }
        guard !targets.isEmpty else {
          FlashLog.debug("[scroll] no_scroll_areas pid=\(pid)")
          self.endHintActivationEmpty(
            bundleIdentifier: context.bundleIdentifier, path: "no_scroll_areas",
            surface: "scroll")
          self.applyModeOverlay()
          return
        }
        if targets.count == 1, let target = targets.first {
          let rect = target.effectiveVisibleFrame
          let point = CGPoint(x: rect.midX, y: rect.midY)
          self.resolveHintPoints([(target, point)]) { owner, points in
            owner.chromeParkedPointer = nil
            _ = ActionDispatcher.moveCursor(to: ScreenPoint<NSSpace>(points[0]))
            owner.applyModeOverlay()
          }
          return
        }
        self.hintSession.sourceAppPID = pid
        self.hintSession.command = .move
        self.hintSession.surface = .targets
        self.hintSession.prefix = ""
        self.overlay.debugConfig = self.config.debug
        let hints = self.assignHints(targets, region: context.frontWindowFrame)
        self.activationLifecycle.invalidate()
        self.hintSession.hints = hints
        self.applyModeOverlay()
        self.presentHints(
          hints, prepared: .miss, outcome: .miss, bundleIdentifier: context.bundleIdentifier,
          surface: "scroll")
        FlashLog.debug("[scroll] displayed pid=\(pid) areas=\(hints.count)")
      }
    }
  }

  func isAccessibilityTrusted() -> Bool {
    if cachedAccessibilityTrusted { return true }
    let trusted = PermissionCheck.isAccessibilityTrusted
    if trusted { cachedAccessibilityTrusted = true }
    return trusted
  }

  /// `departure` is what a dismissal observer saw. A commit that raised its
  /// target is waiting for exactly that app's activation, and for the focus
  /// loss the raise causes: those are its handoff, not the user leaving, so
  /// the gesture keeps its ownership and posts. Every other departure, and a
  /// cancel with no departure (Escape, a config reload), cancels as before.
  func cancelOverlay(departure: ActivationLifecycle<HintActivationRequest>.Departure? = nil) {
    let panel = self.overlay!
    let inputMode = MainActor.assumeIsolated { panel.inputMode }
    FlashLog.trace(
      "[overlay] cancel hints=\(hintSession.hints.count) in_flight=\(activationInFlight) "
        + "mode=\(flashMode) gen=\(activationGen) input=\(inputMode)")
    if inputMode == .commandLine {
      finishCommandLineInteraction(reason: "cancel_overlay")
      return
    }
    if let departure, activationLifecycle.isHandoff(departure) {
      FlashLog.trace("[overlay] cancel_skipped reason=commit_handoff departure=\(departure)")
      return
    }
    // Dismissal observers fire on every app switch, including when no
    // transient overlay is up. Short-circuit when nothing transient is
    // showing so idle app switches do not tear down and re-render the
    // persistent overlay twice.
    if !hintSession.isActive && !activationInFlight {
      whichKeyDeadline.cancel()
      let hasTransient = MainActor.assumeIsolated { panel.hasTransientOverlay }
      guard hasTransient || whichKeyShown else { return }
      hideWhichKey()
      if hasTransient {
        MainActor.assumeIsolated { panel.hide() }
        applyModeOverlay()
      }
      return
    }
    // A session that took the key window (secure input) hands activation
    // back to the app it covered; a commit does so by raising its target.
    let returnsActivation = hintSession.capture == .keyWindow && keyboardCaptureTap != nil
    // Escape out of a hint, grid, pointer, search or adjust session lets go
    // of a button `mouse button` or `v` holds.
    releaseHeldMouseButton(reason: "overlay_cancel")
    whichKeyDeadline.cancel()
    whichKeyShown = false
    invalidateActivation(reason: "cancel_overlay")
    MainActor.assumeIsolated { panel.hide(renderPersistent: false) }
    clearHintSessionState()
    applyModeOverlay()
    if returnsActivation { returnActivationToCoveredApp(reason: "key_window_hints_cancel") }
  }

  func promptForAccessibility() {
    // Open the Privacy & Security → Accessibility pane directly.
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      let now = Date()
      if let last = lastPermissionPromptAt, now.timeIntervalSince(last) < 5 {
        // Settings was already opened recently; don't re-open.
      } else {
        NSWorkspace.shared.open(
          url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        lastPermissionPromptAt = now
      }
    }
    let lines = [
      "Flash needs Accessibility permission",
      "to find clickable elements and click them.",
      "",
      "System Settings → Privacy & Security → Accessibility",
      "has been opened: turn Flash on there.",
      "",
      "Not in the list? Click '+' and add:",
      Bundle.main.bundlePath,
      "",
      "Already listed and on (e.g. after an update)?",
      "Remove it with '−' and add it again,",
      "or toggle it off and on.",
    ]
    // Outlives teardown: System Settings activating must not dismiss the
    // instructions the user is about to follow there.
    let panel = self.overlay!
    let message = lines.joined(separator: "\n")
    MainActor.assumeIsolated {
      panel.displayBanner(message, durationMs: 10_000, outlivesTeardown: true)
    }
  }

  /// Triggered only when the user explicitly runs `mouse target --ocr` without
  /// Screen Recording permission. Automatic OCR fallback never prompts.
  func promptForScreenRecordingForOCR() {
    if NSClassFromString("XCTestCase") == nil {
      _ = CGRequestScreenCaptureAccess()
    }
    let lines = [
      "Flash needs Screen Recording permission",
      "for local Vision OCR hints (`mouse target --ocr`).",
      "",
      "Allow Flash in System Settings → Privacy & Security → Screen Recording,",
      "then restart Flash if macOS asks.",
    ]
    let panel = self.overlay!
    let message = lines.joined(separator: "\n")
    MainActor.assumeIsolated {
      panel.displayBanner(message, durationMs: 8_000, outlivesTeardown: true)
    }
  }

  /// Without the grant nothing works, and a first-run user may have no mapping
  /// yet to reach the walkthrough, so launch shows it. `AXIsProcessTrusted`
  /// stays a read-only query: no system prompt.
  func checkAccessibilityAtLaunch() {
    guard !PermissionCheck.isAccessibilityTrusted else {
      // Seed the activation-path cache so the very first activation doesn't
      // pay the AX IPC cost to rediscover a grant from a prior session.
      cachedAccessibilityTrusted = true
      return
    }
    FlashLog.warn(
      "[ax] accessibility permission not granted. "
        + "Grant it in System Settings → Privacy & Security → Accessibility "
        + "for \(Bundle.main.bundlePath).")
    awaitingAccessibilityGrant = true
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(accessibilityTrustListDidChange(_:)),
      name: Self.accessibilityTrustListDidChangeNotification, object: nil,
      // AppKit suspends distributed delivery while the app is inactive, which
      // for an accessory app is nearly always.
      suspensionBehavior: .deliverImmediately)
    promptForAccessibility()
  }

  /// Posted by the system whenever any app's Accessibility grant changes.
  /// Undocumented but long-standing; if it never arrives, a restart still
  /// picks the grant up.
  static let accessibilityTrustListDidChangeNotification = Notification.Name(
    "com.apple.accessibility.api")

  /// The notification can precede the trust database it announces, so the
  /// grant is checked on the next turn and once more shortly after.
  static let accessibilityGrantCheckDelaysMs = [0, 1_000]

  @objc private func accessibilityTrustListDidChange(_ note: Notification) {
    for delayMs in Self.accessibilityGrantCheckDelaysMs {
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
        [weak self] in self?.finishLaunchIfAccessibilityGranted()
      }
    }
  }

  /// Completes what launch skipped without the grant. AX observers and
  /// prepared models need nothing here: they retry on the next focus change,
  /// which leaving System Settings provides.
  private func finishLaunchIfAccessibilityGranted() {
    guard awaitingAccessibilityGrant, PermissionCheck.isAccessibilityTrusted else { return }
    awaitingAccessibilityGrant = false
    DistributedNotificationCenter.default().removeObserver(
      self, name: Self.accessibilityTrustListDidChangeNotification, object: nil)
    cachedAccessibilityTrusted = true
    FlashLog.info("[ax] accessibility granted while running")
    startKeyboardCaptureTap()
  }
}

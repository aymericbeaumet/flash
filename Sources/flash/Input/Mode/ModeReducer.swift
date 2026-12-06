import Foundation

// The pure, total transition function — the entire decision authority for the
// mode. Given the current `ModeState` (or `Mode`) and a classified `ModeEvent`,
// it returns the next state plus the AppKit effects to apply. No AppKit, no
// clock, no I/O.
//
// Invariants guaranteed here (and pinned by `ModeReducerTests`):
//  - Launch order: `.uninitialized` ignores `.advancedModeChanged` and every
//    non-startup event, so `.startup` always prepares the keyboard capture tap
//    before entering `.normal`. Once `.running`, `.startup` is a no-op.
//  - Insert stickiness: only explicit keyboard requests (`enterNormal`,
//    `leaveMode`) and disabling advanced mode leave `.insert`.
//  - Global/sticky: `.focusedAppChanged` never flips insert↔normal; it only
//    exits VISUAL (whose selection belonged to the previous app) and refreshes
//    recapture for capturing modes.
//  - Single-layer `leaveMode`: peels one layer per call — terminal/command,
//    then active hints, then ephemeral status preview popup, then the active
//    mode layer (INSERT, HYPER, HOLD, VISUAL, user layer).
//  - Hold fidelity: entering HOLD from INSERT preserves `.insert` as
//    `restoreTo` and returns there on `.buttonReleased`.
//  - Advanced gate: `.enterNormal` / `.enterInsert` / `.enterLayer` are
//    refused while `.disabled`.
enum ModeReducer {

  /// Lifecycle-aware state-machine transition used by `ModeStore`.
  static func reduce(_ state: ModeState, _ event: ModeEvent) -> (ModeState, [ModeEffect]) {
    switch state.lifecycle {
    case .uninitialized:
      guard case .startup(let advancedEnabled) = event else {
        return (state, [])
      }
      let next: Mode = advancedEnabled ? .normal : .disabled
      return (
        ModeState(mode: next, lifecycle: .running),
        [.prepareKeyboardCapture] + enterEffects(for: next)
      )

    case .running:
      if case .startup = event {
        return (state, [])
      }
      let (nextMode, effects) = reduceRunning(state.mode, event)
      return (ModeState(mode: nextMode, lifecycle: .running), effects)
    }
  }

  /// Convenience pure transition over `Mode` (running lifecycle; `.startup`
  /// computes initial mode and `.prepareKeyboardCapture`).
  static func reduce(_ state: Mode, _ event: ModeEvent) -> (Mode, [ModeEffect]) {
    if case .startup(let advancedEnabled) = event {
      let next: Mode = advancedEnabled ? .normal : .disabled
      return (next, [.prepareKeyboardCapture] + enterEffects(for: next))
    }
    return reduceRunning(state, event)
  }

  private static func reduceRunning(_ state: Mode, _ event: ModeEvent) -> (Mode, [ModeEffect]) {
    switch event {
    case .enterInsert:
      // Advanced mode off → no normal mode exists, so there is nothing to
      // enter insert *from*; stay put.
      guard state.advancedEnabled else { return closeDisabledSurface(state) }
      let next = Mode.insert
      return (next, terminalDeparture(state) + enterEffects(for: next))

    case .enterNormal:
      // The advanced gate: cannot enter NORMAL when the feature is off.
      guard state.advancedEnabled else { return closeDisabledSurface(state) }
      let departure =
        terminalDeparture(state)
        + (state.isTerminal
          ? state.terminalReturnPID.map { [ModeEffect.restoreCoveredApp(pid: $0)] } ?? [] : [])
      return (.normal, departure + enterEffects(for: .normal))

    case .leaveMode(let hasHints, let hasPreviewPopup):
      // 1. Modal terminal / command surfaces close first.
      if case .terminal = state {
        return reduceRunning(state, .closeTerminal(restoresApp: true))
      }
      if case .command = state {
        return reduceRunning(state, .closeCommand(reason: "leave_mode"))
      }
      // 2. Active hints dismiss in place without leaving the underlying mode
      //    (including HOLD, VISUAL, HYPER, layers, INSERT, NORMAL, disabled).
      if hasHints {
        switch state {
        case .insert, .normal, .disabled, .layer:
          return (state, enterEffects(for: state))
        case .hold, .visual, .hyper:
          return (state, [.clearTransientHintState, .renderSurface])
        case .terminal, .command:
          break
        }
      }
      // 3. An ephemeral status-bar preview popup consumes `leaveMode` without
      //    falling through to also exit INSERT, HOLD, VISUAL, or a layer.
      if hasPreviewPopup {
        return (state, [.dismissPreviewPopup])
      }
      // 4. Peel one mode layer.
      switch state {
      case .insert:
        return reduceRunning(state, .enterNormal)
      case .hyper:
        return reduceRunning(state, .exitHyper)
      case .hold:
        return reduceRunning(state, .buttonReleased)
      case .visual:
        return reduceRunning(state, .leaveVisual)
      case .layer(let layer):
        return leave(layer)
      case .normal, .disabled, .terminal, .command:
        return (state, [])
      }

    case .openCommand(let restoreMode):
      let restoreTo = restoreMode ? state.asReturnMode : defaultSurfaceReturn(from: state)
      let next = Mode.command(restoreTo: restoreTo)
      return (next, terminalDeparture(state) + enterEffects(for: next))

    case .openTerminal(let returnPID):
      // A popup focused from TERMINAL replaces the shown one and keeps the
      // app captured first: the mode value already holds it.
      guard !state.isTerminal else { return (state, []) }
      let next = Mode.terminal(restoreTo: state.asReturnMode, returnPID: returnPID)
      return (next, enterEffects(for: next))

    case .closeTerminal(let restoresApp):
      guard case .terminal(let restoreTo, let returnPID) = state else { return (state, []) }
      let effects = enterEffects(for: restoreTo.mode)
      let activation: [ModeEffect] =
        restoresApp ? returnPID.map { [.restoreCoveredApp(pid: $0)] } ?? [] : []
      return (restoreTo.mode, [.hideTerminalPopup] + activation + effects)

    case .closeCommand:
      guard case .command(let restoreTo) = state else { return (state, []) }
      let next = restoreTo.mode
      return (next, enterEffects(for: next))

    case .advancedModeChanged(let enabled):
      if case .command(let restoreTo) = state {
        let base: ReturnMode = enabled ? (restoreTo == .disabled ? .normal : restoreTo) : .disabled
        return (.command(restoreTo: base), [.renderSurface])
      }
      if case .terminal(let restoreTo, let returnPID) = state {
        let base: ReturnMode =
          enabled
          ? (restoreTo == .disabled ? .normal : restoreTo) : .disabled
        return (.terminal(restoreTo: base, returnPID: returnPID), [.renderSurface])
      }
      if enabled {
        // Enabling advanced mode starts persistent NORMAL, as startup does.
        // An existing mode survives label/config refreshes.
        if case .disabled = state {
          let next = Mode.normal
          return (next, enterEffects(for: next))
        }
        return (state, [.renderSurface])
      }
      return (.disabled, enterEffects(for: .disabled))

    case .startup:
      return (state, [])

    case .focusedAppChanged:
      // Sticky/global: never flips insert↔normal. Only capturing surfaces
      // refresh recapture, and VISUAL exits because its selection belonged to
      // the previous app.
      switch state {
      case .normal, .command, .hyper, .hold, .layer:
        return (state, [.scheduleRecapture])
      case .visual:
        return (.normal, [.renderSurface, .scheduleRecapture])
      case .insert, .disabled, .terminal:
        return (state, [])
      }

    case .enterHyper:
      // HYPER is entered from idle NORMAL. INSERT keeps typing the key,
      // and command / terminal surfaces keep their own input.
      guard case .normal = state else { return (state, []) }
      let next = Mode.hyper(restoreTo: .normal)
      return (next, enterEffects(for: next))

    case .exitHyper:
      guard case .hyper(let restoreTo) = state else { return (state, []) }
      // Paint the restored label only. The full enter-effects of NORMAL
      // would dismiss hints and recapture on every leader release.
      return (restoreTo.mode, [.renderSurface])

    case .buttonHeld(let hold, let button):
      // HOLD captures like NORMAL while a button is held. From INSERT (an
      // all-mode `mode hold` chord) the hold takes the keyboard as NORMAL entry
      // does and preserves `.insert` so releasing returns to INSERT. From a
      // layer, HOLD preserves the layer's base return mode.
      switch state {
      case .normal:
        return (hold.mode(button: button, restoreTo: .normal), [.renderSurface])
      case .layer(let layer):
        return (hold.mode(button: button, restoreTo: layer.restoreTo), [.renderSurface])
      case .insert:
        return (hold.mode(button: button, restoreTo: .insert), enterEffects(for: .normal))
      case .hold(_, let restoreTo):
        return (hold.mode(button: button, restoreTo: restoreTo), [.renderSurface])
      default:
        return (state, [])
      }

    case .buttonReleased:
      guard case .hold(_, let restoreTo) = state else { return (state, []) }
      switch restoreTo {
      case .normal:
        return (.normal, [.renderSurface])
      case .insert:
        return (.insert, enterEffects(for: .insert))
      case .disabled:
        return (.disabled, enterEffects(for: .disabled))
      }

    case .enterLayer(let name, let sticky):
      // A layer captures like NORMAL, so it needs advanced mode as NORMAL
      // does.
      guard state.advancedEnabled else { return closeDisabledSurface(state) }
      if state.layer?.name == name { return (state, []) }
      let next = Mode.layer(
        LayerMode(name: name, sticky: sticky, restoreTo: state.asReturnMode))
      // Leaving a popup this way activates the app it covered, as
      // `mode normal` does: the layer reads keys over that app.
      let departure =
        terminalDeparture(state)
        + (state.terminalReturnPID.map { [ModeEffect.restoreCoveredApp(pid: $0)] } ?? [])
      return (next, departure + enterEffects(for: next))

    case .layerMappingFired:
      guard let layer = state.layer, !layer.sticky else { return (state, []) }
      return leave(layer)

    case .layersChanged(let declared):
      guard let layer = state.layer else { return (state, []) }
      guard let sticky = declared[layer.name] else { return leave(layer) }
      guard sticky != layer.sticky else { return (state, []) }
      var next = layer
      next.sticky = sticky
      return (.layer(next), [])

    case .enterVisual(let kind):
      // VISUAL is NORMAL with a selection: it starts from NORMAL (the text
      // table's `v` and `V`) and switches kind within itself; only the pill
      // and the table change.
      switch state {
      case .normal, .visual: return (.visual(kind), [.renderSurface])
      default: return (state, [])
      }

    case .leaveVisual:
      guard state.isVisual else { return (state, []) }
      return (.normal, [.renderSurface])
    }
  }

  /// Leave a layer for the base mode it was entered from. Both capture
  /// NORMAL's way, so back in NORMAL only the pill changes, as when HYPER
  /// ends; INSERT hands the keyboard back. Neither drops a hint session: a
  /// one-shot layer leaves just before its command runs, and that command
  /// may be the one that starts it.
  private static func leave(_ layer: LayerMode) -> (Mode, [ModeEffect]) {
    switch layer.restoreTo {
    case .normal:
      return (.normal, [.renderSurface])
    case .insert:
      return (.insert, [.prepareModeEntry, .hideOverlayIfIdle, .renderSurface])
    case .disabled:
      return (.disabled, enterEffects(for: .disabled))
    }
  }

  /// The effects to apply when landing in a given mode. Uniform across every
  /// path that reaches that mode — how you got there does not change the sync
  /// work, which is what makes behavior predictable.
  static func enterEffects(for mode: Mode) -> [ModeEffect] {
    switch mode {
    case .normal:
      return [
        .prepareModeEntry, .clearTransientHintState, .renderSurface,
        .scheduleRecapture,
      ]
    case .insert:
      // Hide transient hint content BEFORE rendering so the surface (badge +
      // active-window border) is drawn last and survives the hide.
      return [
        .prepareModeEntry, .clearTransientHintState, .hideOverlayIfIdle,
        .renderSurface,
      ]
    case .disabled:
      return [
        .prepareModeEntry, .clearTransientHintState, .hideOverlayIfIdle,
        .renderSurface,
      ]
    case .command:
      // Command surfaces keep all-mode and command-specific modified mappings.
      // Hint cleanup belongs to their content setup (`enterCommandLineMode`).
      return [.prepareModeEntry, .renderSurface, .scheduleRecapture]
    case .layer:
      // A layer takes the keyboard as NORMAL does, from whichever mode it
      // was entered.
      return enterEffects(for: .normal)
    case .terminal:
      return [
        .prepareModeEntry, .clearTransientHintState,
        .hideOverlayIfIdle, .renderSurface,
      ]
    case .hyper, .hold, .visual:
      // Keep the NORMAL mapping scope and the hint session. The pill is the
      // only thing that changes; Carbon registrations stay put so a hold does
      // not churn hotkey registrations.
      return [.renderSurface]
    }
  }

  /// Default close target for a surface opened without `restoreMode`: NORMAL,
  /// or disabled when advanced mode is off (so flashlight works without a
  /// normal-mode binding and never strands the user in a phantom NORMAL).
  private static func defaultSurfaceReturn(from state: Mode) -> ReturnMode {
    if state.asReturnMode == .disabled { return .disabled }
    return .normal
  }

  private static func terminalDeparture(_ state: Mode) -> [ModeEffect] {
    state.isTerminal ? [.hideTerminalPopup] : []
  }

  private static func closeDisabledSurface(_ state: Mode) -> (Mode, [ModeEffect]) {
    switch state {
    case .terminal: return reduceRunning(state, .closeTerminal(restoresApp: true))
    case .command: return reduceRunning(state, .closeCommand(reason: "advanced_disabled"))
    case .hyper, .layer, .visual, .hold: return (.disabled, enterEffects(for: .disabled))
    case .disabled: return (state, [])
    case .normal, .insert:
      preconditionFailure("Enabled mode has disabled eligibility")
    }
  }
}

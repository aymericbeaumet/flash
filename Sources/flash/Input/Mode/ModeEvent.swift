import Foundation

// Every input that is ALLOWED to change the mode, each classified by origin.
// If it is not a case here, it cannot move the mode.
//
// INSERT is entered through `.enterInsert(InsertEntry)` — either explicitly
// (`mode insert`) or automatically on typing-intent actions (primary hint
// commits on inputs/terminals, mouse grid/bigram/pointer/repeat commits on
// inputs/terminals, physical left-clicks on inputs/terminals, and typing-intent
// commands once dispatched successfully). Closing a command line, popup, hold,
// or layer opened from INSERT restores it. Leaving INSERT is always explicit
// (`enterNormal`, `leaveMode`) or disabling advanced mode — app/focus changes
// never kick the user out of INSERT.
enum ModeEvent: Equatable, Sendable {
  // MARK: User-explicit & smart typing-intent

  /// Release capture so typing goes straight to the focused app.
  case enterInsert(InsertEntry)

  /// The user's explicit normal-mode hotkey / mapped `.normalMode`. Leaving
  /// a popup this way activates the app it covered, read from the mode.
  case enterNormal

  /// Peel exactly one active transient surface/layer, or leave INSERT for
  /// NORMAL. Precedence: terminal/command surface -> active hints -> ephemeral
  /// status preview popup -> mode layer (INSERT/HYPER/HOLD/VISUAL/layer).
  case leaveMode(hasHints: Bool, hasPreviewPopup: Bool = false)

  /// `:` / flashlight / `enterCommand`. `restoreMode` mirrors the
  /// `restore_mode=1` verbs: when true the surface returns to the entry mode,
  /// otherwise it returns to NORMAL (or to disabled when advanced mode is off).
  case openCommand(restoreMode: Bool)

  /// Command-line submit or cancel — both close the surface to its `restoreTo`.
  case closeCommand(reason: String)

  /// A popup's local view became the input owner: `mode terminal`, a
  /// click on a popup body, or a pinned status label. `returnPID` is the app
  /// the popup covers; it lives in the mode for as long as TERMINAL does.
  case openTerminal(returnPID: pid_t?)

  /// Restore the base mode; an explicit dismissal (`restoresApp`) reactivates
  /// the app the mode captured, a focus loss does not.
  case closeTerminal(restoresApp: Bool)

  // MARK: System

  /// Config reload changed whether a normal-mode hotkey is bound. Ignored
  /// before `.startup` so launch never renders a capturing surface before the
  /// keyboard capture tap is prepared.
  case advancedModeChanged(enabled: Bool)

  /// First config load — prepare keyboard capture and pick the initial mode.
  /// Idempotent once running.
  case startup(advancedEnabled: Bool)

  /// Workspace/app/space activation. Exits VISUAL (whose selection belonged to
  /// the previous app) and refreshes recapture; NEVER flips insert↔normal.
  case focusedAppChanged(pid: pid_t)

  /// A mouse button is now held for `hold` (`mouse button --mode`,
  /// `mode hold`, pointer mode's `v`): HOLD. Accepted from
  /// `.normal`, `.insert`, `.layer`, and `.hold`, preserving `.insert` as
  /// `restoreTo` when entered from INSERT.
  case buttonHeld(ButtonHold, button: MouseButtonKind = .primary)

  /// The held button was released. Returns to `restoreTo` (NORMAL or INSERT).
  /// Ignored outside HOLD.
  case buttonReleased

  /// The hyper key went down. Only accepted from `.normal`.
  case enterHyper

  /// The hyper key was released. Returns to the mode hyper was entered from.
  /// Ignored unless the current mode is `.hyper`.
  case exitHyper

  /// `mode layer --name=<name>`: read keys from that layer's table until
  /// Escape or `mode leave` returns to the base mode it was entered from.
  /// `sticky` is the layer's setting. Refused while advanced mode is off;
  /// entering the layer already active changes nothing.
  case enterLayer(name: String, sticky: Bool)

  /// A mapping is about to run in a layer. A one-shot layer
  /// (`sticky = false`) leaves first, so the command runs in the base mode
  /// as if typed there; a sticky layer stays. The caller does not send it
  /// for a mode command, which decides the mode itself.
  case layerMappingFired

  /// A config load declared these layers (name → `sticky`). The active
  /// layer takes its new setting, or is left when its table is gone.
  case layersChanged([String: Bool])

  /// `mode visual [--line]` began a selection in the focused text: VISUAL
  /// from NORMAL, or the other kind from VISUAL.
  case enterVisual(VisualKind)

  /// VISUAL ended: an operator ran, Escape, `v`/`V` again, or the focus
  /// moved. Back to NORMAL; ignored outside VISUAL.
  case leaveVisual
}

/// Every classified origin that may enter INSERT mode.
enum InsertEntry: String, CaseIterable, Equatable, Sendable {
  /// Explicit `mode insert` (`i`, `cmd+ctrl+i`, user mappings).
  case explicitCommand = "explicit_command"
  /// Primary `f` (`mouse target`) on a text input, terminal (except
  /// `FlashTerminalLink`), or disguised wrapper that focuses a new editable
  /// element.
  case hintInputCommit = "hint_input_commit"
  /// Primary `F` (`mouse grid`), `s` (`mouse bigram`), `mouse pointer`, or
  /// `mouse repeat` landing on a text input or terminal.
  case mouseGridInputCommit = "mouse_grid_input_commit"
  /// Physical primary left-click on an external app text input or terminal.
  case physicalClick = "physical_click"
  /// Typing-intent commands once dispatched successfully: `app find` (`/`),
  /// `tab new` (`t`), `input focus` (`gi`), `pane split_vertical` /
  /// `pane split_horizontal`, and `window new` in a browser/terminal or
  /// focusing an editable field.
  case typingCommand = "typing_command"
}

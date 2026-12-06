import Foundation

// The single source of truth for "what surface is Flash in right now".
//
// Every UI-facing fact — overlay input routing, status-bar label, badge style,
// keyboard capture, and the active Carbon mapping scope — is a PURE PROJECTION
// of `Mode`. Nothing derived is stored, so nothing can drift.
//
// Transitions happen only through `ModeReducer.reduce` in response to a
// classified `ModeEvent`. There is no path that mutates `Mode` directly.
//
// Note: this file (and everything under `Sources/flash/App/Mode/`) is
// deliberately AppKit-free. `ModeReducerTests` asserts this — purity is what
// makes the state machine exhaustively unit-testable.

/// Whether the mode state machine has completed its startup transition.
/// Before `.startup`, config-reload events (`.advancedModeChanged`,
/// `.layersChanged`) are ignored so startup always prepares the keyboard
/// capture tap before entering `.normal` (preventing key-window focus steal
/// at launch).
enum ModeLifecycle: Equatable, Sendable {
  case uninitialized
  case running
}

/// Complete state owned by `ModeStore`.
struct ModeState: Equatable, Sendable {
  var mode: Mode
  var lifecycle: ModeLifecycle

  init(mode: Mode = .disabled, lifecycle: ModeLifecycle = .uninitialized) {
    self.mode = mode
    self.lifecycle = lifecycle
  }
}

enum Mode: Equatable, Sendable {
  /// Advanced mode is OFF (the user has not bound a normal-mode hotkey).
  /// Behaves like a non-capturing insert; the only way out is the config
  /// enabling advanced mode. Keeping this as its own case makes the illegal
  /// "advanced-off but in NORMAL" combination unrepresentable.
  case disabled

  /// Keyboard is handed to the focused app until an explicit mode change.
  case insert

  /// The overlay owns the keyboard and interprets keys as commands.
  case normal

  /// The command line (`:`, flashlight included). `restoreTo` records where
  /// to land when it closes.
  case command(restoreTo: ReturnMode)

  /// A popup's local terminal view owns keyboard input; global mappings are
  /// suspended. Entered by `mode terminal` or by focusing a popup, and
  /// left by `mode leave`, which closes the popup. `returnPID` is the app the
  /// popup covers, captured as the mode is entered: an explicit close
  /// activates it, and it is forgotten with the mode, so no later popup or
  /// INSERT exit can activate an app a popup once covered.
  case terminal(restoreTo: ReturnMode, returnPID: pid_t?)

  /// Dragging with a mouse button held (`mode hold`, Command-Control-H
  /// by default): pointer moves drag what was grabbed, Return drops it where
  /// the pointer is and Escape puts it back. `[mode.hold.mappings]` is read
  /// before NORMAL's. `restoreTo` preserves INSERT when entered from INSERT
  /// via an all-mode chord.
  case hold(MouseButtonKind, restoreTo: ReturnMode)

  /// Momentary layer while `mode.normal.hyper` is physically held. The default
  /// key is `<leader>`. Mappings come from `[mode.hyper.mappings]`. Releasing
  /// the key returns to `restoreTo` (NORMAL). A clean tap of the leader still
  /// arms a `<leader>` sequence.
  case hyper(restoreTo: ReturnMode)

  /// A user-defined key table (`[mode.layers.<name>]`), entered by
  /// `mode layer --name=<name>`: only its mappings and `[mode.all]`'s act,
  /// every other key is swallowed as in NORMAL, and Escape or `mode leave`
  /// returns to the base mode it was entered from.
  case layer(LayerMode)

  /// Vim's Visual mode in the focused text (`mode visual`, `v` and `V` in
  /// text): NORMAL's capture, a selection the motions grow from an anchor
  /// (`VisualSession`), and operators that copy or paste over it.
  /// It ends in NORMAL (or INSERT), and whenever the focus moves.
  case visual(VisualKind)
}

/// `v` selects characters, `V` whole lines.
enum VisualKind: String, CaseIterable, Equatable, Sendable {
  case charwise
  case linewise
}

/// A layer as it was entered: which table, whether it stays after a
/// mapping, and the base mode it returns to.
struct LayerMode: Equatable, Sendable {
  /// The `[mode.layers.<name>]` table the keys are read from.
  var name: String
  /// Stay after a mapping runs (the default, i3's binding modes); false
  /// leaves after one mapping (`sticky = false`).
  var sticky: Bool
  /// Where Escape and `mode leave` return: the base mode it was entered
  /// from. A layer entered from HYPER, HOLD or another layer returns to
  /// that mode's own base.
  var restoreTo: ReturnMode
}

/// What a held mouse button means, which is the mode it enters.
enum ButtonHold: String, CaseIterable, Equatable, Sendable {
  case hold

  func mode(button: MouseButtonKind = .primary, restoreTo: ReturnMode = .normal) -> Mode {
    .hold(button, restoreTo: restoreTo)
  }
}

/// Where a transient surface (command / modal / hold) returns to when it closes.
/// A restricted projection of `Mode` — you can only return to a base mode.
enum ReturnMode: Equatable, Sendable {
  case disabled
  case insert
  case normal

  var mode: Mode {
    switch self {
    case .disabled: return .disabled
    case .insert: return .insert
    case .normal: return .normal
    }
  }
}

extension Mode {
  /// The base (non-surface) mode this collapses to, used to compute the
  /// `restoreTo` for a surface opened from here.
  var asReturnMode: ReturnMode {
    switch self {
    case .disabled: return .disabled
    case .insert: return .insert
    case .normal, .visual: return .normal
    case .hold(_, let restoreTo): return restoreTo
    // Surfaces nest at most one deep in practice; collapse to their own base.
    case .command(let restoreTo), .hyper(let restoreTo):
      return restoreTo
    case .terminal(let restoreTo, _):
      return restoreTo
    case .layer(let layer):
      return layer.restoreTo
    }
  }

  /// The app the focused popup covers; nil outside TERMINAL.
  var terminalReturnPID: pid_t? {
    if case .terminal(_, let returnPID) = self { return returnPID }
    return nil
  }

  var isInsert: Bool {
    if case .insert = self { return true }
    return false
  }

  var isNormal: Bool { self == .normal }

  var isCommand: Bool {
    if case .command = self { return true }
    return false
  }

  var isHyper: Bool {
    if case .hyper = self { return true }
    return false
  }

  var isHold: Bool {
    if case .hold = self { return true }
    return false
  }

  /// Which mouse button is held in HOLD; nil outside HOLD.
  var heldMouseButton: MouseButtonKind? {
    if case .hold(let button, _) = self { return button }
    return nil
  }

  /// VISUAL's kind; nil outside it.
  var visualKind: VisualKind? {
    if case .visual(let kind) = self { return kind }
    return nil
  }

  var isVisual: Bool { visualKind != nil }

  /// The active layer; nil outside one.
  var layer: LayerMode? {
    if case .layer(let layer) = self { return layer }
    return nil
  }

  var isLayer: Bool { layer != nil }

  var canToggleHoldMode: Bool {
    switch self {
    case .normal, .insert, .hold, .layer: return true
    default: return false
    }
  }

  /// The held button's purpose in HOLD; nil in every other mode.
  var buttonHold: ButtonHold? {
    switch self {
    case .hold: return .hold
    default: return nil
    }
  }

  var isTerminal: Bool {
    if case .terminal = self { return true }
    return false
  }

  var advancedEnabled: Bool { asReturnMode != .disabled }
}

import CoreGraphics
import Darwin
import FlashCore
import Foundation

/// The transient "hints are showing / mouse-grid in progress" content. Grouping
/// these into one value means the session reset is a single assignment
/// (`hintSession = HintSession()`), so a newly added field can't leak across
/// activations by being forgotten in a hand-maintained reset list — the bug the
/// old `clearHintSessionState()` comment warned about.
struct HintSession {
  /// Where the hints came from: discovered targets, or the mouse grid's cells.
  enum Surface { case targets, grid }

  /// The verb that opened the session — button, click count, the preset
  /// modifiers, and the session shape (move, drag, select, multi, adjust,
  /// search). Magic modifiers held on the final hint key are unioned with the
  /// preset ones at commit.
  var command: MouseCommand = .click(.leftClick, modifiers: [])
  var surface: Surface = .targets
  /// The activation that produced this session, so Tab and Shift-Tab can
  /// restart the same click on another surface (`HintSurfaceSwitching`).
  var request: HintActivationRequest?
  /// The activation a surface switch came from. Backspace with nothing left
  /// to undo returns to it; nil for a session opened directly.
  var origin: HintActivationRequest?
  var hints: [AssignedHint] = []
  var prefix: String = ""
  var sourceAppPID: pid_t?
  /// The Dock view whose targets this session labels (Mission Control or
  /// App Exposé, `MissionControlSurface`); nil for an app's targets.
  var missionControl: DockView?
  /// How this session's keys arrive, fixed when it starts
  /// (`KeyboardCaptureTap.sessionCapture`).
  var capture = KeyboardCaptureTap.SessionCapture.tap
  /// Armed when the activation starts, spent by its first display.
  var latencyProbe: HintLatencyProbe?
  /// The surface whose first labels went out as `core:hints.shown`; nil
  /// until the session draws.
  var shownSurface: String?
  /// It committed a target (`core:hints.committed`), so its end is not a
  /// cancellation.
  var committed = false
  var statusBarPopupSnapshots: [String: StatusBarPopupRegion] = [:]
  /// Where the mouse grid is and how it got there; nil outside the grid.
  var grid: MouseGrid.Navigation?
  /// The grid's key layout, fixed for the session.
  var gridShape = MouseGrid.Shape.keyboard([])
  /// Whether the pointer follows the grid region (`` ` `` toggles it).
  var gridCursorFollows = false
  /// Label → index into `hints` for the displayed grid step, so a key finds
  /// its cell without scanning.
  var gridCellIndex: [Character: Int] = [:]

  /// The first point of a two-phase gesture (`--drag`, `--select`).
  struct Anchor {
    var point: CGPoint
    /// The hint it came from; nil when a grid cell chose it.
    var hint: AssignedHint?
    /// The grid step the point was chosen from, restored when Backspace
    /// undoes the anchor; nil for target hints.
    var grid: MouseGrid.Navigation? = nil
  }

  /// `--search` (seek & click) or live `/` pivot inside `f`: the typed filter,
  /// the selection index into the filtered set, the unfiltered set so backspace
  /// can widen again, any active `Cmd+<label>` hybrid pick prefix, and whether
  /// this search pivoted from normal target hints.
  struct Search {
    var query = ""
    var selectionIndex = 0
    var allHints: [AssignedHint] = []
    var labelPrefix = ""
    var pivotedFromLabels = false
  }

  /// `mouse pointer`: autorepeat acceleration bookkeeping. The button its
  /// drag toggle holds is `ActionDispatcher`'s, shared with `mouse button`.
  struct Pointer {
    var moveStreak = 0
    var lastMoveAt: Date?
  }

  /// A question gating a command or a flashlight row: `y` runs it, any other
  /// key closes the question.
  struct Confirmation: Equatable {
    /// What `y` runs.
    enum Action: Equatable {
      /// A command, with the NORMAL count it was asked with.
      case command(URLCommand, repeatCount: Int)
      /// A row that asks first (`Candidate.confirm`), as it was selected.
      case row(RowSelection)
    }

    /// A selected flashlight row and what its selection carried.
    struct RowSelection: Equatable {
      var candidate: Candidate
      var recordMovement = true
      var insertionTargetPID: pid_t?
      var variant: CommandLineSubmitVariant?

      /// Two selections of the same row: what the source wrote, not the
      /// ranking caches derived from it.
      static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.candidate.title == rhs.candidate.title && lhs.candidate.url == rhs.candidate.url
          && lhs.candidate.metadata == rhs.candidate.metadata
          && lhs.candidate.effect == rhs.candidate.effect
          && lhs.candidate.confirm == rhs.candidate.confirm
          && lhs.recordMovement == rhs.recordMovement
          && lhs.insertionTargetPID == rhs.insertionTargetPID && lhs.variant == rhs.variant
      }
    }

    var prompt: String
    var action: Action

    init(prompt: String, action: Action) {
      self.prompt = prompt
      self.action = action
    }

    init(prompt: String, command: URLCommand, repeatCount: Int = 1) {
      self.init(prompt: prompt, action: .command(command, repeatCount: repeatCount))
    }

    /// What the question gates, for a log line: never a row's text.
    var diagnosticDescription: String {
      switch action {
      case .command(let command, _): return command.diagnosticDescription
      case .row(let selection): return "row source=\(selection.candidate.sourceID)"
      }
    }
  }

  /// What keys do in this session. The phases exclude one another — a session
  /// types a text query, types labels, filters by text, steers the pointer,
  /// or waits for a yes — so they are one value, never a set of flags.
  enum Phase {
    /// Typing hint labels; `anchor` once a two-phase gesture chose its first
    /// point.
    case labels(anchor: Anchor?)
    /// `mouse text`: the letter (or Space for word starts) before its hint label.
    case bigram
    case search(Search)
    case pointer(Pointer)
    /// `alert confirm`: the question is up and the next key answers it.
    case confirming(Confirmation)
    /// `window switch`: the window list is up; a label, Return or the end of
    /// its hold chooses a window.
    case switching(WindowSwitcherState<WindowLayoutManager.WindowKey>)
  }

  var phase = Phase.labels(anchor: nil)
  /// The characters typed for `.bigram`, kept while their matches are labeled
  /// so Backspace can return to the query. Nil for every other session.
  var bigramQuery: String?
  /// True once Space switched an empty `mouse text` query to word-start labels.
  var bigramWordStarts = false

  /// How the overlay routes keys; a projection of `phase`, with label typing
  /// on the grid surface going to the grid.
  var keyRoute: HintKeyRoute {
    switch phase {
    case .labels:
      guard surface == .grid else { return .labels }
      return .grid(gridShape, cursorFollows: gridCursorFollows)
    case .bigram: return .bigram
    case .search: return .search
    case .pointer: return .pointer
    case .confirming: return .confirmation
    case .switching: return .switcher
    }
  }

  var anchor: Anchor? {
    if case .labels(let anchor) = phase { return anchor }
    return nil
  }

  var search: Search? {
    if case .search(let search) = phase { return search }
    return nil
  }

  var pointer: Pointer? {
    if case .pointer(let pointer) = phase { return pointer }
    return nil
  }

  var confirmation: Confirmation? {
    if case .confirming(let confirmation) = phase { return confirmation }
    return nil
  }

  var windowSwitcher: WindowSwitcherState<WindowLayoutManager.WindowKey>? {
    if case .switching(let switcher) = phase { return switcher }
    return nil
  }

  /// EasyMotion (`mouse bigram`): the query, or the hint labels that follow it.
  /// `bigramQuery` stays set while those labels are typed, so Backspace can
  /// return to the letter. Nil for every other session.
  var isBigramCapture: Bool {
    if case .bigram = phase { return true }
    return bigramQuery != nil
  }

  /// Search, adjustment, pointer, bigram, confirmation and switcher phases
  /// own the keyboard even with no hint on screen; typing labels needs hints.
  var isActive: Bool {
    if case .labels = phase { return !hints.isEmpty }
    return true
  }

  /// Phase 1 of a grid drag or selection: keep the point with the step it
  /// was chosen from, and restart the grid on the whole display so the second
  /// point can land anywhere.
  mutating func anchorGrid(at point: CGPoint) {
    guard let navigation = grid else { return }
    phase = .labels(anchor: Anchor(point: point, hint: nil, grid: navigation))
    grid = navigation.restarted
  }

  /// Backspace in the grid: undo the last grid keystroke, or, with nothing
  /// left to undo in a gesture's second phase, drop the anchor and return to
  /// the step it was chosen from. False when there is nothing to undo.
  mutating func gridBack() -> Bool {
    guard var navigation = grid else { return false }
    if navigation.back() {
      grid = navigation
      return true
    }
    guard case .labels(let anchor?) = phase, let source = anchor.grid else { return false }
    phase = .labels(anchor: nil)
    grid = source
    return true
  }

  /// Backspace on an empty label prefix during a `mouse text` session: drop the
  /// last query character (or leave Space word-start labels) and return to
  /// typing the query. False when this session has nothing to retreat from.
  mutating func retreatBigram() -> Bool {
    guard case .labels(anchor: nil) = phase else { return false }
    if bigramWordStarts {
      bigramWordStarts = false
      bigramQuery = ""
      hints = []
      prefix = ""
      phase = .bigram
      return true
    }
    guard let query = bigramQuery, !query.isEmpty else { return false }
    bigramQuery = String(query.dropLast())
    hints = []
    prefix = ""
    phase = .bigram
    return true
  }
}

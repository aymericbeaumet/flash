import AppKit
import FlashCore

/// `dictate start|stop|toggle|cancel`: native local speech-to-text dictation.
enum DictationCommand: String, CaseIterable, Hashable, Sendable {
  case start
  case stop
  case toggle
  case cancel
}

/// `app hide|hide_others|show_all|raise`: the focused app hidden, every other
/// app hidden, every hidden app shown, or every window of the focused app
/// brought to the front (the Window menu's Bring All to Front).
enum AppVisibilityAction: String, CaseIterable, Hashable {
  case hide
  case hideOthers = "hide_others"
  case showAll = "show_all"
  case raise
}

enum WindowStateAction: Hashable {
  enum FullscreenState: String, Hashable {
    case on, off, toggle
  }

  case minimize
  case restore
  case fullscreen(FullscreenState)
}

struct AlertCommand: Hashable {
  let message: String
  let duration: TimeInterval?
  let style: StatusAlert.Style

  /// The alert the command shows: one line, for the style's default dwell
  /// unless the call passed `--duration`.
  var alert: StatusAlert {
    .message(message, duration: duration.map { .seconds($0) } ?? .standard, style: style)
  }

  var argTokens: [String] {
    var tokens = ["--message=\(message)"]
    if let duration {
      tokens.append("--duration=\(duration)")
    }
    if style != .standard {
      tokens.append("--style=\(style.rawValue)")
    }
    return tokens
  }
}

/// `alert confirm --prompt=<text> --command=<topic action [--arg=value ...]>`:
/// the question and the Flash command it gates. The wrapped command is any
/// command a mapping could name after `flash`, a plugin command included; a
/// confirmation cannot wrap another confirmation.
struct ConfirmCommand: Hashable {
  let prompt: String
  let command: URLCommand

  /// The `--command` value: the wrapped command and its arguments,
  /// space-joined.
  var commandText: String {
    command.argv.dropFirst().joined(separator: " ")
  }
}

/// `mouse grid`: the click the grid commits, plus how the grid starts.
struct MouseGridRequest: Hashable {
  var mouse: MouseCommand
  /// `--zoom-to-depth=N`: start N steps deep on the cell under the pointer.
  var zoomToDepth: Int?
  /// `--window`: scope the root grid to the focused window's frame instead of the full display.
  var windowScoped: Bool

  init(_ mouse: MouseCommand, zoomToDepth: Int? = nil, windowScoped: Bool = false) {
    self.mouse = mouse
    self.zoomToDepth = zoomToDepth
    self.windowScoped = windowScoped
  }

  /// Arg tokens in diagnostic form: the mouse tokens, then the grid's own.
  var argTokens: [String] {
    var tokens = mouse.argTokens
    if let zoomToDepth { tokens.append("--zoom-to-depth=\(zoomToDepth)") }
    if windowScoped { tokens.append("--window") }
    return tokens
  }
}

/// Output format for `url copy --format=url|markdown|title`.
enum URLCopyFormat: String, CaseIterable, Hashable, Sendable {
  case url
  case markdown
  case title
}

/// Target for `url up` (parent path segment) and `url root` (scheme + host).
enum URLNavigateDirection: String, CaseIterable, Hashable, Sendable {
  case up
  case root
}

/// Pure URL formatting and path-ascent helpers for `url copy`, `url up`, and `url root`.
enum URLNavigation {
  static func formatCopy(url: String, title: String?, format: URLCopyFormat) -> String {
    let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    switch format {
    case .url:
      return url
    case .title:
      return trimmedTitle.isEmpty ? url : trimmedTitle
    case .markdown:
      let label =
        trimmedTitle.isEmpty
        ? url
        : trimmedTitle.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(
          of: "]", with: "\\]")
      return "[\(label)](\(url))"
    }
  }

  /// Strip one path segment (and any query/fragment), matching Vimium's `gu`.
  /// Returns `nil` when `raw` is not an absolute URL or is already at its root.
  static func parentURL(of raw: String) -> String? {
    guard var components = URLParsing.components(raw),
      let scheme = components.scheme, !scheme.isEmpty,
      components.host?.isEmpty == false || scheme.lowercased() == "file"
    else { return nil }
    let hadQueryOrFragment = components.percentEncodedQuery != nil || components.fragment != nil
    components.percentEncodedQuery = nil
    components.fragment = nil
    var path = components.percentEncodedPath
    while path.count > 1, path.hasSuffix("/") { path.removeLast() }
    if path.isEmpty || path == "/" {
      guard hadQueryOrFragment else { return nil }
      components.percentEncodedPath = "/"
      return components.string
    }
    if let lastSlash = path.lastIndex(of: "/") {
      let parent = String(path[..<lastSlash])
      components.percentEncodedPath = parent.isEmpty ? "/" : parent
    } else {
      components.percentEncodedPath = "/"
    }
    return components.string
  }

  /// Navigate to `scheme://host[:port]/`, matching Vimium's `gU`.
  static func rootURL(of raw: String) -> String? {
    guard var components = URLParsing.components(raw),
      let scheme = components.scheme, !scheme.isEmpty,
      let host = components.host, !host.isEmpty
    else { return nil }
    components.percentEncodedPath = "/"
    components.percentEncodedQuery = nil
    components.fragment = nil
    return components.string
  }
}

/// Host clipboard-recording controls (`clipboard pause|resume|skip_next`).
enum ClipboardCaptureControl: String, CaseIterable, Hashable, Sendable {
  case pause
  case resume
  case skipNext = "skip_next"
}

/// Filter and sort options for `window switch`.
struct WindowSwitchRequest: Hashable, Sendable {
  enum AppScope: String, CaseIterable, Hashable, Sendable {
    case all
    case current
  }

  enum ScreenScope: String, CaseIterable, Hashable, Sendable {
    case all
    case current
  }

  enum SortOrder: String, CaseIterable, Hashable, Sendable {
    case mru
    case title
    case app
  }

  var app: AppScope
  var screen: ScreenScope
  var sort: SortOrder

  init(app: AppScope = .all, screen: ScreenScope = .all, sort: SortOrder = .mru) {
    self.app = app
    self.screen = screen
    self.sort = sort
  }

  var argTokens: [String] {
    var tokens: [String] = []
    if app != .all { tokens.append("--app=\(app.rawValue)") }
    if screen != .all { tokens.append("--screen=\(screen.rawValue)") }
    if sort != .mru { tokens.append("--sort=\(sort.rawValue)") }
    return tokens
  }
}

/// `selection <action>`: what to do with the selected text in VISUAL (or HOLD
/// for `copy`/`paste`). Mutations go through the app's own editing keys and
/// transient pasteboard loans so native undo stays intact.
enum SelectionAction: String, CaseIterable, Hashable {
  case copy, paste
  /// VISUAL's `o` / `O`: the moving end goes to the other end.
  case swapEnds = "swap_ends"
  /// VISUAL's `d` / `x`: delete selection into register, returning to NORMAL.
  case delete
  /// VISUAL's `c` / `s`: delete selection into register, entering INSERT.
  case change
  /// VISUAL's `~`: toggle character case in the selection.
  case toggleCase = "toggle_case"
  /// VISUAL's `u`: lowercase the selection.
  case lowercase
  /// VISUAL's `U`: uppercase the selection.
  case uppercase
  /// VISUAL's `>`: indent selected lines by two spaces.
  case indent
  /// VISUAL's `<`: outdent selected lines by up to two spaces or a tab.
  case outdent
  /// VISUAL's `J`: join selected lines.
  case join

  /// Copy, paste, delete and change accept a `"<reg>` prefix.
  var takesRegister: Bool {
    self == .copy || self == .paste || self == .delete || self == .change
  }

  /// Whether this action transitions into INSERT mode (`selection change`).
  var changesMode: Bool { self == .change }

  /// Whether `.` repeats this action (changes and pastes do; copy/swap do not).
  var isRepeatable: Bool { self != .copy && self != .swapEnds }
}

/// `window focus`: the nearest window in a direction, or the next one in
/// the z-order.
enum WindowFocusCycle: String, Hashable, CaseIterable {
  /// The window just below the focused one in the z-order (wrapping).
  case next
  /// The window just above it in the z-order (wrapping).
  case previous
  /// The frontmost window below the focused one that it overlaps.
  case behind
}

/// `window next` / `window previous`: the focused app's windows, in the order
/// the first press of a run found them.
enum WindowAppCycle: String, Hashable, CaseIterable {
  case next
  case previous
}

enum WindowFocusRequest: Hashable {
  case direction(WindowFocusDirection)
  case cycle(WindowFocusCycle)
  case app(WindowAppCycle)

  /// A `window focus --direction=` value.
  init?(direction rawValue: String) {
    if let direction = WindowFocusDirection(rawValue: rawValue) {
      self = .direction(direction)
    } else if let cycle = WindowFocusCycle(rawValue: rawValue) {
      self = .cycle(cycle)
    } else {
      return nil
    }
  }
}

/// `--gesture`: a trackpad gesture performed at the picked point instead of
/// a click. The pointer lands on the point first, as with `--move`.
enum TargetGesture: String, CaseIterable, Hashable {
  /// Look Up (three-finger tap): the app's look-up action on the word under
  /// the pointer.
  case lookUp = "look_up"
  /// Smart zoom (two-finger double tap) at the point.
  case smartZoom = "smart_zoom"
}

enum MouseCommand: Hashable {
  case click(JumpAction, modifiers: ClickModifiers)
  case move
  /// `mouse target --copy-url` (Vimium's `yf`): label only the targets that
  /// carry a URL, and copy the chosen one's instead of clicking it.
  case copyURL
  /// `mouse target --copy-text` (Wooshy's ⌘C): label only the targets with
  /// text, and copy the chosen one's (its label as Flash read it).
  case copyText
  /// The pointer lands on the point, then the trackpad gesture runs there.
  case gesture(TargetGesture)
  /// Two-phase drag: the first commit picks the grab point, the second picks
  /// the drop point, then the dispatcher synthesizes one continuous
  /// down→dragged…→up gesture. Modifiers are held for the whole gesture
  /// (option-drag copy, cmd-drag move, …).
  case drag(modifiers: ClickModifiers)
  /// Two-phase text selection: the first commit clicks to set the caret, the
  /// second shift-clicks to extend the selection to that point — the standard
  /// macOS gesture, so it works across line wraps and never turns into an
  /// accidental drag of an existing selection.
  case select(modifiers: ClickModifiers)
  /// Multi-click session (a click chain): each commit performs `action`,
  /// then the targets are discovered again (or the grid restarts) for the
  /// next pick; Escape ends the session (`ClickChain`). Never a secondary
  /// click: its menu would take the keyboard.
  case multi(JumpAction, modifiers: ClickModifiers)
  /// Seek & click (`mouse target` only): type visible label text to filter
  /// the targets, Tab cycles, Return commits the selection with `action`.
  case search(JumpAction, modifiers: ClickModifiers)

  var action: JumpAction {
    switch self {
    case .click(let action, _): return action
    case .multi(let action, _): return action
    case .search(let action, _): return action
    case .move, .gesture, .drag, .select, .copyURL, .copyText: return .leftClick
    }
  }

  var modifiers: ClickModifiers {
    switch self {
    case .click(_, let modifiers): return modifiers
    case .drag(let modifiers): return modifiers
    case .select(let modifiers): return modifiers
    case .multi(_, let modifiers): return modifiers
    case .search(_, let modifiers): return modifiers
    case .move, .gesture, .copyURL, .copyText: return []
    }
  }

  /// This command as a plain click of its action and modifiers: what a
  /// surface that has no session shapes of its own (the grid, a switched
  /// surface) performs.
  var asClick: MouseCommand {
    switch self {
    case .move, .gesture, .copyURL, .copyText: return self
    case .drag(let modifiers): return .drag(modifiers: modifiers)
    case .select(let modifiers): return .select(modifiers: modifiers)
    case .multi: return self
    case .click, .search:
      return .click(action, modifiers: modifiers)
    }
  }

  /// A count typed before a mouse finisher is a finger count, the way a
  /// trackpad reads it: two fingers turn a click into a secondary click and a
  /// double click into smart zoom; three fingers turn a click into Look Up.
  /// Every other count, and every other command, is unchanged.
  func withFingers(_ fingers: Int) -> MouseCommand {
    switch (fingers, self) {
    case (2, .click(.leftClick, let modifiers)): return .click(.rightClick, modifiers: modifiers)
    case (2, .click(.doubleClick, let modifiers)) where modifiers.isEmpty:
      return .gesture(.smartZoom)
    case (3, .click(.leftClick, let modifiers)) where modifiers.isEmpty: return .gesture(.lookUp)
    default: return self
    }
  }

  var isDrag: Bool {
    if case .drag = self { return true }
    return false
  }

  var isSelect: Bool {
    if case .select = self { return true }
    return false
  }

  var isMulti: Bool {
    if case .multi = self { return true }
    return false
  }

  var isSearch: Bool {
    if case .search = self { return true }
    return false
  }
}

/// A proportional frame for `flash window move`. Percentages are relative to
/// the target screen's Flash-usable frame. `x` grows from the left and `y`
/// grows from the top so the CLI stays independent of AppKit's Y-up space.
struct ProportionalWindowFrame: Hashable, Sendable {
  let xPercent: Double
  let yPercent: Double
  let widthPercent: Double
  let heightPercent: Double
}

/// Semantic window geometry retained across explicit screen moves and display
/// topology changes. Named positions are shortcuts; proportional frames carry
/// the user's exact size and placement intent.
enum WindowLayout: Hashable, Sendable {
  case position(WindowPosition)
  case proportional(ProportionalWindowFrame)
}

/// Geometry for `flash window move`. Named positions map the focused window to
/// a fixed slot of the target screen's Flash-usable frame: `visibleFrame` plus
/// Flash's own top status-bar reservation folded in so a slot's height is the
/// height the user actually sees. A proportional layout supplies all of
/// `x`, `y`, `width`, and `height` as percentages of that same usable frame.
///
/// Layout and monitor selection are orthogonal controls:
///
/// - `layout` (optional): named slot or complete proportional frame of the target screen's
///   Flash-usable frame. When omitted, the window keeps its shape and
///   is only translated (proportionally remapped) onto the target
///   screen.
/// - `screen` (optional): relative monitor offset. `0` (or omitted)
///   stays on the window's current screen. `+N` / `-N` cycle forward
///   / backward through `NSScreen.screens` with modulo wrap.
///
/// The parser rejects the empty form (`flash window move`) so a mapping
/// that forgot both keys fails at config load instead of firing a silent
/// no-op on every press.
/// Partial percentage overrides for `flash window move`. Any omitted axis keeps
/// the window's current proportion on its source screen.
struct PartialProportionalWindowFrame: Hashable, Sendable {
  let xPercent: Double?
  let yPercent: Double?
  let widthPercent: Double?
  let heightPercent: Double?
}

struct MoveWindowParams: Hashable, Sendable {
  let layout: WindowLayout?
  let partial: PartialProportionalWindowFrame?
  let screen: Int

  init(layout: WindowLayout?, screen: Int, partial: PartialProportionalWindowFrame? = nil) {
    self.layout = layout
    self.partial = partial
    self.screen = screen
  }
}

/// `WindowPosition` is also referenced by `WindowMover`. Keep its
/// declaration beside `MoveWindowParams`.
enum WindowPosition: String, CaseIterable, Hashable, Sendable {
  case topLeft = "topleft"
  case topRight = "topright"
  case bottomLeft = "bottomleft"
  case bottomRight = "bottomright"
  case leftHalf = "lefthalf"
  case rightHalf = "righthalf"
  case topHalf = "tophalf"
  case bottomHalf = "bottomhalf"
  case leftThird = "leftthird"
  case centerThird = "centerthird"
  case rightThird = "rightthird"
  case leftTwoThirds = "lefttwothirds"
  case rightTwoThirds = "righttwothirds"
  case maximized = "maximized"
  case centered = "centered"
  /// Centres the window on the target display while keeping its current size.
  case center = "center"
}

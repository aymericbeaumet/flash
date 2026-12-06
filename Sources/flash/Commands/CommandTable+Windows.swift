import AppKit
import FlashCore

/// Windows and their layout: `window`.
extension URLEventHandler {
  static let windowsCommands: [String: CommandDefinition] = [
    "window new": .init(
      "Open a new window; --private, a private browsing one", [.flag("private")],
      parse: { a in .windowNew(private: a.bool("private")) }),
    "window close_all": .init(
      "Close every window of the focused app, after asking",
      parse: { a in a.args.isEmpty ? .windowCloseAll : nil }),
    "window zoom": .init(
      "Zoom the focused window to fit its content, or back",
      parse: { a in a.args.isEmpty ? .windowZoom : nil }),
    "window close": .init(
      "Close the focused window", parse: { _ in .windowClose }),
    "window move": .init(
      "Tile, resize or move the focused window",
      [
        .text("position", "slot"), .text("x", "percent"), .text("y", "percent"),
        .text("width", "percent"), .text("height", "percent"), .text("screen", "n"),
      ], parse: windowMoveCommand),
    "window focus": .init(
      "Focus the nearest window in a direction, or cycle the stack",
      [.text("direction", "left|right|up|down|next|previous|behind", required: true)],
      parse: { a in
        guard let value = a.value("direction"),
          let request = WindowFocusRequest(direction: value)
        else { return nil }
        return .focusWindow(request)
      }),
    "window next": .init(
      "Focus the focused app's next window",
      parse: { a in a.args.isEmpty ? .focusWindow(.app(.next)) : nil }),
    "window previous": .init(
      "Focus the focused app's previous window",
      parse: { a in a.args.isEmpty ? .focusWindow(.app(.previous)) : nil }),
    "window switch": .init(
      "Pick any window, most recently used first; filter with --app/--screen or sort with --sort",
      [
        .text("app", "all|current"),
        .text("screen", "all|current"),
        .text("sort", "mru|title|app"),
      ],
      parse: { a in
        let app: WindowSwitchRequest.AppScope
        if let raw = a.value("app") {
          guard let parsed = WindowSwitchRequest.AppScope(rawValue: raw.lowercased()) else {
            return nil
          }
          app = parsed
        } else {
          app = .all
        }
        let screen: WindowSwitchRequest.ScreenScope
        if let raw = a.value("screen") {
          guard let parsed = WindowSwitchRequest.ScreenScope(rawValue: raw.lowercased()) else {
            return nil
          }
          screen = parsed
        } else {
          screen = .all
        }
        let sort: WindowSwitchRequest.SortOrder
        if let raw = a.value("sort") {
          guard let parsed = WindowSwitchRequest.SortOrder(rawValue: raw.lowercased()) else {
            return nil
          }
          sort = parsed
        } else {
          sort = .mru
        }
        return .windowSwitch(WindowSwitchRequest(app: app, screen: screen, sort: sort))
      }),
    "window last": .init(
      "Focus the window you were in before this one",
      parse: { a in a.args.isEmpty ? .windowLast : nil }),
    "window undo": .init(
      "Restore the focused window's previous frame from before the last window move",
      parse: { a in a.args.isEmpty ? .windowUndo : nil }),
    "window minimize": .init(
      "Minimize the focused window", parse: { a in a.args.isEmpty ? .windowState(.minimize) : nil }),
    "window restore": .init(
      "Restore the most recently minimized window",
      parse: { a in a.args.isEmpty ? .windowState(.restore) : nil }),
    "window fullscreen": .init(
      "Toggle, enter or leave native full screen", [.text("state", "on|off|toggle")],
      parse: { a in
        guard let state = WindowStateAction.FullscreenState(rawValue: a.value("state") ?? "toggle")
        else { return nil }
        return .windowState(.fullscreen(state))
      }),
  ]

  static func windowMoveCommand(_ a: CommandArgs) -> URLCommand? {
    let rawPosition = a.value("position")
    let rawScreen = a.value("screen")
    let rawX = a.value("x")
    let rawY = a.value("y")
    let rawWidth = a.value("width")
    let rawHeight = a.value("height")
    let rawFrame = [rawX, rawY, rawWidth, rawHeight]
    let hasProportionalFrame = rawFrame.contains(where: { $0 != nil })
    // Empty form `flash window move` is a no-op mapping — flag it at
    // config load so the user can't mis-write a hotkey.
    if rawPosition == nil && rawScreen == nil && !hasProportionalFrame { return nil }
    // Named slots and explicit percentage frames are two complete layout forms;
    // mixing them would make the source of each dimension ambiguous.
    if rawPosition != nil && hasProportionalFrame { return nil }
    // A *typo'd* position (e.g. `position=foo`) is rejected too; we
    // don't want to silently degrade to "just move screen".
    var layout: WindowLayout? = nil
    var partial: PartialProportionalWindowFrame? = nil
    if let raw = rawPosition {
      guard let p = WindowPosition(rawValue: raw.lowercased()) else {
        return nil
      }
      layout = .position(p)
    } else if hasProportionalFrame {
      let x = rawX.map { parseWindowPercentage($0) }
      let y = rawY.map { parseWindowPercentage($0) }
      let width = rawWidth.map { parseWindowPercentage($0) }
      let height = rawHeight.map { parseWindowPercentage($0) }
      // Reject any supplied axis that failed to parse as a valid 0..100% value.
      if (rawX != nil && x! == nil) || (rawY != nil && y! == nil)
        || (rawWidth != nil && width! == nil) || (rawHeight != nil && height! == nil)
      {
        return nil
      }
      let px = x ?? nil
      let py = y ?? nil
      let pw = width ?? nil
      let ph = height ?? nil
      if let pw, pw <= 0 { return nil }
      if let ph, ph <= 0 { return nil }
      if let px, let pw, px + pw > 100 { return nil }
      if let py, let ph, py + ph > 100 { return nil }
      if let px, let py, let pw, let ph {
        layout = .proportional(
          ProportionalWindowFrame(
            xPercent: px,
            yPercent: py,
            widthPercent: pw,
            heightPercent: ph))
      } else {
        partial = PartialProportionalWindowFrame(
          xPercent: px, yPercent: py, widthPercent: pw, heightPercent: ph)
      }
    }
    // Swift's Int(_:) already accepts a leading "+" or "-", so
    // `screen=+1` and `screen=-1` round-trip without a custom sign
    // parser. A non-numeric `screen=` value is rejected.
    let screen: Int
    if let raw = rawScreen {
      guard let n = Int(raw) else { return nil }
      screen = n
    } else {
      screen = 0
    }
    return .moveWindow(MoveWindowParams(layout: layout, screen: screen, partial: partial))
  }

  static func parseWindowPercentage(_ raw: String?) -> Double? {
    guard let raw, raw.hasSuffix("%"), raw.count > 1 else { return nil }
    let number = String(raw.dropLast())
    guard let percentage = Double(number), percentage.isFinite,
      percentage >= 0, percentage <= 100
    else { return nil }
    return percentage
  }
}

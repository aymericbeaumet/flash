import AppKit
import FlashCore

/// The pointer, hints and scrolling: `mouse`, `hints`, `selection`, `scroll`, `move`,
/// `mark` and `movement`.
extension URLEventHandler {
  static let pointerCommands: [String: CommandDefinition] = [
    "mouse target": .init(
      "Label targets and click the one you pick (--scope=app|screen|system)",
      mouseParameters + [.text("scope", "app|screen|system"), .flag("ocr")],
      parse: { a in
        if a.bool("ocr") {
          guard a.value("scope") == nil || a.value("scope") == "app",
            let command = mouseCommand(a)
          else { return nil }
          return .mouseTargetOCR(command)
        }
        switch a.value("scope") {
        case nil, "app":
          return mouseCommand(a).map(URLCommand.mouseTarget)
        case "screen":
          // Screen scope is click-only: session flags (drag/select/multi/…)
          // assume a single-app session.
          guard let command = mouseCommand(a), case .click = command else { return nil }
          return .mouseTargetScreen(command)
        case "system":
          // System scope (Dock, Menu Bar, Notification Center) is click-only.
          guard let command = mouseCommand(a), case .click = command else { return nil }
          return .mouseTargetSystem(command)
        default:
          return nil
        }
      }),
    "mouse screens": .init(
      "Label each display by its number and move the pointer to the one you pick",
      [
        .integer("index"), .text("direction", "next|previous"), .text("to", "center|last"),
        .flag("focus"),
      ],
      parse: { a in screenSelectCommand(a) }),
    "mouse step": .init(
      "Move the pointer one text line or character, or jump a word or line",
      [
        .text("direction", "up|down|left|right"),
        .text("to", "next_word|previous_word|word_end|line_start|line_end"),
      ],
      parse: { a in
        // Exactly one of a one-step direction or a jump.
        switch (a.value("direction"), a.value("to")) {
        case (let direction?, nil):
          return TextStep.Direction(rawValue: direction).map { .mouseStep($0) }
        case (nil, let to?):
          return TextStep.Jump(rawValue: to).map { .mouseJump($0) }
        case (_?, _?), (nil, nil):
          return nil
        }
      }),
    "selection copy": selectionCommand(.copy, "Copy the selected text, ending HOLD or VISUAL"),
    "selection paste": selectionCommand(
      .paste, "Paste over the selected text, ending HOLD or VISUAL"),
    "selection swap_ends": selectionCommand(
      .swapEnds, "Move VISUAL's moving end to the other end of the selection (o, O)"),
    "selection delete": selectionCommand(
      .delete, "Delete VISUAL's selection into a register (`d`, `x`)"),
    "selection change": selectionCommand(
      .change, "Delete VISUAL's selection into a register and enter INSERT (`c`, `s`)"),
    "selection toggle_case": selectionCommand(
      .toggleCase, "Toggle character case across VISUAL's selection (`~`)"),
    "selection lowercase": selectionCommand(
      .lowercase, "Lowercase VISUAL's selection (`u`)"),
    "selection uppercase": selectionCommand(
      .uppercase, "Uppercase VISUAL's selection (`U`)"),
    "selection indent": selectionCommand(
      .indent, "Indent VISUAL's selected lines (`>`)"),
    "selection outdent": selectionCommand(
      .outdent, "Outdent VISUAL's selected lines (`<`)"),
    "selection join": selectionCommand(
      .join, "Join VISUAL's selected lines (`J`)"),
    "selection replace": .init(
      "Replace every character in VISUAL's selection with --char, or the next key typed (`r`)",
      [.text("char", "c")],
      parse: { a in
        guard a.args.keys.allSatisfy({ $0 == "char" }) else { return nil }
        guard let raw = a.value("char") else { return .selectionReplace(nil) }
        guard raw.count == 1, let ch = raw.first else { return nil }
        return .selectionReplace(ch)
      }),
    "selection object": .init(
      "Select a Vim text object inside VISUAL (`iw`, `aw`, `i\"`, `a(`, `ip`, `is`, ...)",
      [
        .text(
          "kind",
          TextObject.Kind.allCases.map(\.rawValue).joined(separator: "|"),
          required: true),
        .flag("around"),
      ],
      parse: { a in
        guard let kind = a.value("kind").flatMap(TextObject.Kind.init(rawValue:)) else {
          return nil
        }
        return .selectionObject(TextObject(kind: kind, around: a.bool("around")))
      }),
    "mouse move": .init(
      "Move the pointer to absolute primary-display top-left coordinates",
      [.text("x", "points", required: true), .text("y", "points", required: true)],
      parse: { a in
        guard let rawX = a.value("x"), let rawY = a.value("y"),
          let x = Int(rawX), let y = Int(rawY),
          (-32_768...32_768).contains(x), (-32_768...32_768).contains(y)
        else { return nil }
        return .mouseMove(x: x, y: y)
      }),
    "mouse nudge": .init(
      "Move the pointer, and a held drag, a few points",
      [.text("direction", "up|down|left|right", required: true), .text("distance", "points")],
      parse: { a in
        guard let direction = a.value("direction").flatMap(TextStep.Direction.init(rawValue:))
        else { return nil }
        guard let raw = a.value("distance") else { return .mouseNudge(direction, distance: 16) }
        guard let distance = Int(raw), (1...2000).contains(distance) else { return nil }
        return .mouseNudge(direction, distance: distance)
      }),
    "mouse text": .init(
      "Type a visible character, or Space for word starts, then its hint, and act on that text",
      [
        .flag("secondary"), .flag("double"), .flag("middle"), .flag("triple"),
        .flag("move"), .flag("drag"), .flag("select"),
        .text("gesture", "look_up|smart_zoom"),
        .text("modifiers", "cmd+ctrl+alt+shift"),
      ],
      parse: { a in
        guard let command = mouseCommand(a, allowSession: false) else { return nil }
        switch command {
        case .click, .move, .gesture, .drag, .select: return .mouseText(command)
        default: return nil
        }
      }),
    // The grid IS the precision surface, so `--search` is a config error there.
    "mouse grid": .init(
      "Pick any screen position on a keyboard-shaped or bisect grid (--window scopes to focused window)",
      mouseParameters.filter { !targetSessionFlags.contains($0.name) }
        + [.integer("zoom_to_depth"), .flag("window")],
      parse: { a in
        mouseCommand(a, allowSession: false).map {
          .mouseGrid(
            MouseGridRequest(
              $0, zoomToDepth: a.int("zoom_to_depth"), windowScoped: a.bool("window")))
        }
      }),
    "mouse repeat": .init(
      "Click again where Flash last clicked", parse: { a in a.args.isEmpty ? .mouseRepeat : nil }),
    "mouse pointer": .init(
      "Move the pointer from the keyboard", parse: { a in a.args.isEmpty ? .mousePointer : nil }),
    "mouse button": .init(
      "Press, release or toggle a mouse button at the pointer",
      [
        .text("state", "down|up|toggle|release|cancel", required: true), .flag("secondary"),
        .flag("middle"), .text("mode", "hold"),
      ],
      parse: { a in
        guard let state = a.value("state").flatMap(MouseButtonState.init(rawValue:)) else {
          return nil
        }
        let hold: ButtonHold
        if let mode = a.value("mode") {
          guard let parsed = ButtonHold(rawValue: mode) else { return nil }
          hold = parsed
        } else {
          hold = .hold
        }
        switch (a.bool("secondary"), a.bool("middle")) {
        case (false, false): return .mouseButton(.init(state: state, button: .primary, hold: hold))
        case (true, false):
          return .mouseButton(.init(state: state, button: .secondary, hold: hold))
        case (false, true): return .mouseButton(.init(state: state, button: .middle, hold: hold))
        case (true, true): return nil
        }
      }),
    "move down": move(.down, "Move down: the caret in text, the selection in a list, else scroll"),
    "move up": move(.up, "Move up: the caret in text, the selection in a list, else scroll"),
    "move left": move(
      .left, "Move left: the caret within its line, the selection in a list, else scroll"),
    "move right": move(
      .right, "Move right: the caret within its line, the selection in a list, else scroll"),
    "move half_page_down": move(
      .halfPageDown, "Move down by [mode] move_page_lines arrows, or scroll half a page"),
    "move half_page_up": move(
      .halfPageUp, "Move up by [mode] move_page_lines arrows, or scroll half a page"),
    "move page_down": move(.pageDown, "Move down by twice move_page_lines arrows, or a page"),
    "move page_up": move(.pageUp, "Move up by twice move_page_lines arrows, or a page"),
    "move top": move(
      .top, "Move to the start of the text, the first item where the app says, or the top"),
    "move bottom": move(
      .bottom, "Move to the end of the text, the last item where the app says, or the bottom"),
    "scroll target": .init(
      "Pick the scroll area the scroll commands drive",
      parse: { a in a.args.isEmpty ? .scrollTarget : nil }),
    "scroll left": .init(
      "Scroll left", parse: { _ in .scroll(.left) }),
    "scroll right": .init(
      "Scroll right", parse: { _ in .scroll(.right) }),
    "scroll up": .init(
      "Scroll up [mode] scroll_step_lines lines", parse: { _ in .scroll(.up) }),
    "scroll down": .init(
      "Scroll down [mode] scroll_step_lines lines", parse: { _ in .scroll(.down) }),
    "scroll line_up": .init(
      "Scroll up one line, the count that many (ctrl+y)", parse: { _ in .scroll(.lineUp) }),
    "scroll line_down": .init(
      "Scroll down one line, the count that many (ctrl+e)", parse: { _ in .scroll(.lineDown) }),
    "scroll half_page_up": .init(
      "Scroll up half a page", parse: { _ in .scroll(.halfPageUp) }),
    "scroll half_page_down": .init(
      "Scroll down half a page", parse: { _ in .scroll(.halfPageDown) }),
    "scroll page_up": .init(
      "Scroll up a page", parse: { _ in .scroll(.pageUp) }),
    "scroll page_down": .init(
      "Scroll down a page", parse: { _ in .scroll(.pageDown) }),
    "scroll top": .init(
      "Scroll to the top", parse: { _ in .scroll(.top) }),
    "scroll bottom": .init(
      "Scroll to the bottom", parse: { _ in .scroll(.bottom) }),
    "movement back": .init(
      "Jump back through Flash's movement history", parse: { _ in .movementBack }),
    "movement forward": .init(
      "Jump forward through Flash's movement history", parse: { _ in .movementForward }),
    "mouse gesture": .init(
      "Perform a trackpad gesture at the pointer",
      [
        .text("fingers", "2|3|4|5", required: true),
        .text(
          "motion",
          "tap|double_tap|pinch|spread|rotate_left|rotate_right|swipe_left|swipe_right|swipe_up|swipe_down",
          required: true),
      ],
      parse: { a in
        guard let fingers = a.value("fingers").flatMap(Int.init),
          let motion = a.value("motion").flatMap(TrackpadGesture.Motion.init(rawValue:)),
          TrackpadGesture.action(fingers: fingers, motion: motion) != nil
        else { return nil }
        return .trackpadGesture(fingers: fingers, motion: motion)
      }),
    "hints dismiss": .init(
      "Dismiss hint labels", parse: { _ in .dismissHints }),
  ]

  static let mouseParameters: [CommandParameter] = [
    .flag("secondary"), .flag("double"), .flag("middle"), .flag("triple"),
    .flag("move"), .flag("drag"), .flag("select"), .flag("multi"),
    .flag("search"), .flag("copy_url"), .flag("copy_text"),
    .text("gesture", "look_up|smart_zoom"), .text("modifiers", "cmd+ctrl+alt+shift"),
  ]

  /// The session shapes only `mouse target` on the focused window offers.
  static let targetSessionFlags = [
    "search", "copy_url", "copy_text",
  ]

  /// `move <direction>`, which takes no arguments.
  static func move(_ move: MoveCommand, _ summary: String) -> CommandDefinition {
    .init(summary, parse: { a in a.args.isEmpty ? .move(move) : nil })
  }

  static func selectionCommand(_ action: SelectionAction, _ summary: String)
    -> CommandDefinition
  {
    guard action.takesRegister else {
      return .init(summary, parse: { a in a.args.isEmpty ? .selection(action) : nil })
    }
    return .init(
      summary, [.text("register", "name")],
      parse: { a in
        guard validRegisterArg(a) else { return nil }
        return .selection(action, register: registerArg(a))
      })
  }

  static func mouseCommand(_ a: CommandArgs, allowSession: Bool = true) -> MouseCommand? {
    let modifiers: ClickModifiers
    if let raw = a.value("modifiers") {
      let names = raw.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
      let parsed = KeyModifier.parseList(names)
      guard !names.isEmpty, names.allSatisfy({ !$0.isEmpty }), parsed.unknown.isEmpty else {
        return nil
      }
      modifiers = ClickModifiers(names: names)
    } else {
      modifiers = []
    }
    let drag = a.bool("drag")
    let select = a.bool("select")
    let multi = a.bool("multi")
    let search = a.bool("search")
    if search && !allowSession { return nil }
    if [drag, select, multi, search].filter({ $0 }).count > 1 { return nil }
    let variants: [JumpAction] = [
      a.bool("secondary") ? .rightClick : nil,
      a.bool("double") ? .doubleClick : nil,
      a.bool("middle") ? .middleClick : nil,
      a.bool("triple") ? .tripleClick : nil,
    ].compactMap { $0 }
    let shaped = drag || select || multi || search
    if a.bool("copy_url") || a.bool("copy_text") {
      guard allowSession, a.value("gesture") == nil, !a.bool("move"), modifiers.isEmpty,
        variants.isEmpty, !shaped, !(a.bool("copy_url") && a.bool("copy_text"))
      else { return nil }
      return a.bool("copy_url") ? .copyURL : .copyText
    }
    if let raw = a.value("gesture") {
      guard let gesture = TargetGesture(rawValue: raw), !a.bool("move"), modifiers.isEmpty,
        variants.isEmpty, !shaped
      else { return nil }
      return .gesture(gesture)
    }
    if a.bool("move") {
      return (modifiers.isEmpty && variants.isEmpty && !shaped) ? .move : nil
    }
    if drag { return variants.isEmpty ? .drag(modifiers: modifiers) : nil }
    if select { return variants.isEmpty ? .select(modifiers: modifiers) : nil }
    if variants.count > 1 { return nil }
    // A secondary click (a Control-click is one) opens a menu that takes the
    // keyboard and ends a chain (`ClickChain.Step.nativeMenu`), so a session
    // that repeats its click never carries one.
    if multi, variants.first == .rightClick || modifiers.contains(.control) {
      return nil
    }
    if multi { return .multi(variants.first ?? .leftClick, modifiers: modifiers) }
    if search { return .search(variants.first ?? .leftClick, modifiers: modifiers) }
    return .click(variants.first ?? .leftClick, modifiers: modifiers)
  }

  /// `mouse screens`: at most one of `--index` and `--direction`; neither
  /// labels every display.
  static func screenSelectCommand(_ a: CommandArgs) -> URLCommand? {
    var request = ScreenSelectRequest()
    switch (a.int("index"), a.value("direction")) {
    case (nil, nil): break
    case (let index?, nil): request.pick = .index(index)
    case (nil, "next"): request.pick = .next
    case (nil, "previous"): request.pick = .previous
    default: return nil
    }
    if let to = a.value("to") {
      guard let landing = ScreenSelectRequest.Landing(rawValue: to) else { return nil }
      request.landing = landing
    }
    request.focus = a.bool("focus")
    return .mouseScreens(request)
  }
}

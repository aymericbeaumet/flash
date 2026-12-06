import AppKit
import FlashCore

/// Text and keys: `input`, `key`, `register`, `clipboard` and `macro`.
extension URLEventHandler {
  static let inputCommands: [String: CommandDefinition] = [
    "input focus": .init(
      "Focus an editable field in the focused window, keeping the mode",
      parse: { a in a.args.isEmpty ? .focusInput : nil }),
    "input line_start": inputMotion(
      .lineStart, "Move the cursor to the start of its line in the focused text"),
    "input line_end": inputMotion(
      .lineEnd, "Move the cursor to the end of its line in the focused text"),
    "input char_left": inputMotion(
      .charLeft, "Move the cursor one character left in the focused text"),
    "input char_right": inputMotion(
      .charRight, "Move the cursor one character right in the focused text"),
    "input line_up": inputMotion(.lineUp, "Move the cursor up a line in the focused text"),
    "input line_down": inputMotion(.lineDown, "Move the cursor down a line in the focused text"),
    "input document_start": inputMotion(
      .documentStart, "Move the cursor to the start of the focused text"),
    "input document_end": inputMotion(
      .documentEnd, "Move the cursor to the end of the focused text"),
    "input newline": inputMotion(
      .newline, "Insert a line break in multi-line editable text (refuses single-line inputs)"),
    "input delete_backward": inputMotion(
      .deleteBackward, "Delete backward or delete the active selection in editable text"),
    "input delete_forward": inputMotion(
      .deleteForward, "Delete forward in editable text"),
    "input delete_char": .init(
      "Delete count characters under the cursor into a register (x)",
      [.text("register", "name")],
      parse: { a in
        guard validRegisterArg(a) else { return nil }
        return .textEdit(.deleteChar, register: registerArg(a))
      }),
    "input delete_char_before": .init(
      "Delete count characters before the cursor into a register (X)",
      [.text("register", "name")],
      parse: { a in
        guard validRegisterArg(a) else { return nil }
        return .textEdit(.deleteCharBefore, register: registerArg(a))
      }),
    "input change_char": .init(
      "Delete count characters under the cursor into a register and enter INSERT (s)",
      [.text("register", "name")],
      parse: { a in
        guard validRegisterArg(a) else { return nil }
        return .textEdit(.changeChar, register: registerArg(a))
      }),
    "input replace_char": .init(
      "Replace count characters on the line with --char, or the next key typed (r)",
      [.text("char", "c")],
      parse: { a in
        guard a.args.keys.allSatisfy({ $0 == "char" }) else { return nil }
        guard let raw = a.value("char") else { return .textEdit(.replaceChar(nil)) }
        guard raw.count == 1, let ch = raw.first else { return nil }
        return .textEdit(.replaceChar(ch))
      }),
    "input toggle_case": .init(
      "Toggle the case of count characters under the cursor (~)",
      parse: { a in a.args.isEmpty ? .textEdit(.toggleCase) : nil }),
    "input join_lines": .init(
      "Join lines starting at the cursor (J); --raw skips trimming and spaces (gJ)",
      [.flag("raw")],
      parse: { a in .textEdit(.joinLines(raw: a.bool("raw"))) }),
    "input increment_number": .init(
      "Increment the decimal integer under or after the cursor on the line (ctrl+a)",
      parse: { a in a.args.isEmpty ? .textEdit(.incrementNumber) : nil }),
    "input decrement_number": .init(
      "Decrement the decimal integer under or after the cursor on the line (ctrl+x)",
      parse: { a in a.args.isEmpty ? .textEdit(.decrementNumber) : nil }),
    "input operator": .init(
      "Run or start a Vim text operator in an engaged field (`d`, `c`, `y`, `>`, `<`, `gu`, `gU`, `g~`)",
      [
        .text("op", TextOperator.allCases.map(\.rawValue).joined(separator: "|"), required: true),
        .text(
          "target",
          "line|line_end|motion:<name>|object:[around:]<kind>|repeat_char|repeat_char_back"),
        .text("char", "c"),
        .text("register", "name"),
      ],
      parse: { a in
        guard let op = a.value("op").flatMap(TextOperator.init(rawValue:)),
          validRegisterArg(a)
        else { return nil }
        let reg = registerArg(a)
        if reg != nil, !op.takesRegister { return nil }
        guard let rawTarget = a.value("target") else {
          guard a.value("char") == nil else { return nil }
          return .textOperator(TextOperatorRequest(op: op, register: reg))
        }
        guard let parsed = TextOperatorRequest.parseTarget(rawTarget, char: a.value("char")) else {
          return nil
        }
        return .textOperator(
          TextOperatorRequest(
            op: op, target: parsed.target, repeatCharSearch: parsed.repeatCharSearch, register: reg)
        )
      }),
    "register yank": .init(
      "Copy the focused app's selection into a register", [.text("register", "name")],
      parse: { a in
        guard validRegisterArg(a) else { return nil }
        return .yankSelection(register: registerArg(a))
      }),
    "register paste": .init(
      "Paste a register with the app's own paste; --after first steps past the character "
        + "under the cursor, as vim's p",
      [.text("register", "name"), .flag("after")],
      parse: { a in
        guard validRegisterArg(a) else { return nil }
        return .paste(register: registerArg(a), after: a.bool("after"))
      }),
    "clipboard copy": .init(
      "Copy with the focused app's copy command", parse: { _ in .clipboardCopy }),
    "clipboard cut": .init(
      "Cut with the focused app's cut command (unbound in terminals)",
      parse: { _ in .clipboardCut }),
    "clipboard paste": .init(
      "Paste with the focused app's paste command", parse: { _ in .clipboardPaste }),
    "clipboard show": .init(
      "Open the clipboard history", [.text("offset", "0..10000")],
      parse: { args in
        let raw = args.value("offset") ?? "0"
        guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
          let offset = Int(raw), (0...10_000).contains(offset)
        else { return nil }
        return .clipboardHistory(action: "show", id: nil, offset: offset)
      }),
    "clipboard delete": .init(
      "Delete one clipboard history entry", [.text("id", "entry-id", required: true)],
      parse: { args in
        guard let id = args.value("id"), ClipboardCapture.isEntryID(id) else { return nil }
        return .clipboardHistory(action: "delete", id: id, offset: nil)
      }),
    "clipboard pin": .init(
      "Pin one clipboard history entry: it lists first and is never trimmed",
      [.text("id", "entry-id", required: true)],
      parse: { args in
        guard let id = args.value("id"), ClipboardCapture.isEntryID(id) else { return nil }
        return .clipboardHistory(action: "pin", id: id, offset: nil)
      }),
    "clipboard unpin": .init(
      "Unpin one clipboard history entry", [.text("id", "entry-id", required: true)],
      parse: { args in
        guard let id = args.value("id"), ClipboardCapture.isEntryID(id) else { return nil }
        return .clipboardHistory(action: "unpin", id: id, offset: nil)
      }),
    "clipboard restore": .init(
      "Put a clipboard history entry back on the clipboard; --paste pastes it, "
        + "--plain keeps only its text",
      [.text("id", "entry-id", required: true), .flag("paste"), .flag("plain")],
      parse: { args in
        guard let id = args.value("id"), ClipboardCapture.isEntryID(id) else { return nil }
        return .clipboardRestore(id: id, paste: args.bool("paste"), plain: args.bool("plain"))
      }),
    "clipboard pause": .init(
      "Pause clipboard history recording without backfilling copies made while paused",
      parse: { a in a.args.isEmpty ? .clipboardCapture(.pause) : nil }),
    "clipboard resume": .init(
      "Resume clipboard history recording",
      parse: { a in a.args.isEmpty ? .clipboardCapture(.resume) : nil }),
    "clipboard skip_next": .init(
      "Skip recording the very next clipboard copy, then keep recording",
      parse: { a in a.args.isEmpty ? .clipboardCapture(.skipNext) : nil }),
    "clipboard clear": .init(
      "Clear clipboard history entries and staged images; --keep-pinned preserves pins",
      [.flag("keep_pinned")],
      parse: { a in .clipboardClear(keepPinned: a.bool("keep_pinned")) }),
    "macro record": .init(
      "Record the commands that follow into a register (q{reg})",
      [.text("register", "name", required: true)],
      parse: { a in
        a.value("register").flatMap(MacroCommand.recordingRegister).map {
          .macro(.record(register: $0))
        }
      }),
    "macro stop": .init(
      "Stop recording the macro", parse: { _ in .macro(.stop) }),
    "macro play": .init(
      "Replay a macro register, or the last one played (@{reg}, @@)",
      [.text("register", "name")],
      parse: { a in
        guard let raw = a.value("register") else { return .macro(.play(register: nil)) }
        return MacroCommand.playRegister(raw).map { .macro(.play(register: $0)) }
      }),
    "macro repeat": .init(
      "Run the last NORMAL command again (.), --count times instead of its own count ({count}.)",
      [.integer("count")],
      parse: { a in
        guard let raw = a.value("count") else { return .macro(.repeatLast(count: nil)) }
        guard let count = Int(raw), (1...RepeatCount.max).contains(count) else { return nil }
        return .macro(.repeatLast(count: count))
      }),
    "key system": .init(
      "Press an Apple function-row key (media_play, brightness_down, …)",
      [.text("key", "brightness_down", required: true)],
      parse: { a in
        guard let name = a.value("key"), let key = SystemKeyboard.RowKey.named(name) else {
          return nil
        }
        return .systemKey(key)
      }),
    "key function": .init(
      "Press a plain F1–F20 key", [.text("key", "f1", required: true)],
      parse: { a in
        guard let name = a.value("key")?.lowercased(),
          name.hasPrefix("f"), let index = Int(name.dropFirst()), (1...20).contains(index)
        else { return nil }
        return .functionKey(index)
      }),
    "key arrow": .init(
      "Press one arrow key; --shift holds Shift",
      [.text("direction", "left|down|up|right", required: true), .flag("shift")],
      parse: { a in
        guard let value = a.value("direction"),
          let direction = WindowFocusDirection(rawValue: value)
        else { return nil }
        return .arrow(direction: direction, shift: a.bool("shift"))
      }),
    "key send": .init(
      "Send one keystroke to the focused app", [.text("keys", "hotkey", required: true)],
      parse: sendKeyCommand),
    "key sequence": .init(
      "Send a short key sequence to the focused app",
      [.text("keys", "hotkey,hotkey,...", required: true)], parse: sendKeysCommand),
    "key type": .init(
      "Insert literal text into the focused app via a transient pasteboard loan",
      [.text("text", "string", required: true)],
      parse: { a in
        guard let text = a.value("text"), !text.isEmpty, text.utf8.count <= 65_536 else {
          return nil
        }
        return .typeText(text)
      }),
    "dictate start": .init(
      "Start local speech-to-text dictation",
      parse: { a in a.args.isEmpty ? .dictate(.start) : nil }),
    "dictate stop": .init(
      "Stop dictation and paste the transcript",
      parse: { a in a.args.isEmpty ? .dictate(.stop) : nil }),
    "dictate toggle": .init(
      "Toggle local speech-to-text dictation on or off",
      parse: { a in a.args.isEmpty ? .dictate(.toggle) : nil }),
    "dictate cancel": .init(
      "Cancel active dictation without pasting",
      parse: { a in a.args.isEmpty ? .dictate(.cancel) : nil }),
  ]

  /// `input <motion>`, which takes no arguments.
  static func inputMotion(_ motion: InputMotion, _ summary: String) -> CommandDefinition {
    .init(summary, parse: { a in a.args.isEmpty ? .inputMotion(motion) : nil })
  }

  /// `flash key send --keys=<hotkey>` synthesizes one modified keystroke to
  /// the focused app. `keys` uses the exact same syntax as a config hotkey
  /// (`cmd+option+r`, `shift+tab`, `0x24`), so a plugin can override a
  /// built-in keystroke (e.g. Safari's hard refresh is `cmd+option+r`, not
  /// the default `cmd+shift+r`) just by registering an app-scoped mapping
  /// that points here. Rejected at parse time when `keys` is missing or
  /// unparseable.
  static func sendKeyCommand(_ a: CommandArgs) -> URLCommand? {
    guard let keys = a.value("keys"), let parsed = HotkeySyntax.parse(hotkey: keys) else {
      return nil
    }
    return .sendKey(
      keys: keys,
      keyCode: CGKeyCode(parsed.virtualKey),
      flagsRawValue: parsed.eventFlags.rawValue)
  }

  /// `flash key sequence --keys=<hotkey,hotkey,...>` synthesizes a short key sequence
  /// to the focused app. It is primarily for app-local multi-stroke shortcuts
  /// such as Gmail's `g` then `i` navigation commands.
  static func sendKeysCommand(_ a: CommandArgs) -> URLCommand? {
    guard let keys = a.value("keys") else { return nil }
    var keyCodes: [CGKeyCode] = []
    var flagsRawValues: [UInt64] = []
    let parts = keys.split(separator: ",", omittingEmptySubsequences: false)
    guard !parts.isEmpty else { return nil }
    for raw in parts {
      let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !token.isEmpty, let parsed = HotkeySyntax.parse(hotkey: token) else {
        return nil
      }
      keyCodes.append(CGKeyCode(parsed.virtualKey))
      flagsRawValues.append(parsed.eventFlags.rawValue)
    }
    return .sendKeys(keys: keys, keyCodes: keyCodes, flagsRawValues: flagsRawValues)
  }
}

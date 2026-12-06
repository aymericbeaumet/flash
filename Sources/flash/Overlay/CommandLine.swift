import AppKit
import FlashCore
import QuartzCore

/// Command-line (`:cmd`) entry. Hosts the NSTextField for native
/// keyboard editing + the `:`-prefixed prompt label that the overlay
/// draws above it. The text field is shown only while the overlay is
/// actively in `.commandLine` input mode.
extension OverlayPanel {
  static let goldenRatioFraction: CGFloat = 0.618_033_988_749_894_8
  static let commandPromptWidthFraction: CGFloat = 1 - goldenRatioFraction
  static let commandPromptTopOffsetFraction: CGFloat = 1 - goldenRatioFraction

  func displayCommandLine(
    _ text: String,
    suggestions: [CandidateDisplayItem]? = nil,
    emptyText: String = "no matching app",
    cursorIndex: Int? = nil,
    underlineRange: NSRange? = nil,
    underlineInvalid: Bool = false,
    prompt: String? = nil
  ) {
    let refreshesPresentedSurface = Self.commandLineCanRefreshInPlace(
      inputMode: inputMode,
      commandPromptVisible: commandPromptVisible,
      surfaceStyle: modeSurface.style,
      panelVisible: isVisible)
    FlashLog.trace(
      "[overlay] display_command_line len=\(text.count) cursor=\(cursorIndex ?? text.count) "
        + "suggestions=\(suggestions?.count ?? 0) "
        + "underline=\(underlineRange.map(NSStringFromRange) ?? "nil")"
        + (underlineInvalid ? " invalid=true" : ""))
    setCommandTextFieldText(
      text, cursorIndex: cursorIndex ?? text.count, underlineRange: underlineRange,
      underlineInvalid: underlineInvalid)
    commandPromptVisible = true
    commandPromptPrefix = prompt.map { $0 + " " } ?? ""
    if let suggestions {
      setCandidateFinderResults(items: suggestions, emptyText: emptyText)
    } else {
      clearCandidateFinderResults()
    }
    if refreshesPresentedSurface {
      refreshCommandLineContentInPlace()
    } else {
      renderModeSurface()
    }
  }

  static func commandLineCanRefreshInPlace(
    inputMode: OverlayInputMode,
    commandPromptVisible: Bool,
    surfaceStyle: OverlayModeBadgeStyle,
    panelVisible: Bool
  ) -> Bool {
    inputMode == .commandLine && commandPromptVisible && surfaceStyle == .command && panelVisible
  }

  func configureCommandPrompt(panelFrame: CGRect) {
    guard commandPromptVisible else { return }
    let fontSize = Self.commandPromptFontSize(
      statusBarFontSize: Self.statusBarFontSize(
        overlayFontSize: CGFloat(overlayConfig.fontSize)))
    let labelFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
    let prompt: String
    if inputMode == .commandLine {
      prompt = commandPromptPrefix + commandLineText
    } else {
      let cursor = min(max(commandLineCursorIndex, 0), commandLineText.count)
      let cursorStringIndex = commandLineText.index(commandLineText.startIndex, offsetBy: cursor)
      let commandWithCursor =
        String(commandLineText[..<cursorStringIndex]) + "|"
        + String(commandLineText[cursorStringIndex...])
      prompt = "\(commandPromptPrefix)\(commandWithCursor)"
    }
    let snapshot = OverlayPanel.currentScreenSnapshot()
    let visible = snapshot.mainVisibleFrame
    let screenFrame = snapshot.mainFrame ?? visible
    let statusFrame = Self.statusBarFrame(
      screenFrame: screenFrame, height: snapshot.statusBarHeight(forScreenFrame: screenFrame),
      panelFrame: panelFrame)
    let scale = snapshot.mainScale
    let frame = Self.commandPromptFrame(
      visibleFrame: visible,
      screenFrame: screenFrame,
      statusBarFrame: statusFrame,
      panelFrame: panelFrame,
      prompt: prompt,
      fontSize: fontSize)
    let snappedFrame = Self.snap(frame, scale: scale)
    if commandPromptLayer.frame != snappedFrame {
      commandPromptLayer.frame = snappedFrame
    }
    if commandPromptLayer.contentsScale != scale {
      commandPromptLayer.contentsScale = scale
    }
    let palette = commandInputPalette()
    commandPromptLayer.colors = [palette.bottomCG, palette.topCG]
    commandPromptLayer.borderColor = palette.borderCG
    let shadowBounds = commandPromptLayer.bounds
    let cornerRadius = commandPromptLayer.cornerRadius
    if commandPromptShadowKey?.bounds != shadowBounds
      || commandPromptShadowKey?.cornerRadius != cornerRadius
    {
      commandPromptShadowKey = (bounds: shadowBounds, cornerRadius: cornerRadius)
      commandPromptLayer.shadowPath = CGPath(
        roundedRect: shadowBounds,
        cornerWidth: cornerRadius,
        cornerHeight: cornerRadius,
        transform: nil)
    }

    let horizontalPadding: CGFloat = 4
    let labelY = max(0, (commandPromptLayer.frame.height - fontSize - 2) / 2)
    if inputMode == .commandLine {
      let prefixWidth: CGFloat =
        commandPromptPrefix.isEmpty
        ? 0
        : min(
          ceil((commandPromptPrefix as NSString).size(withAttributes: [.font: labelFont]).width),
          commandPromptLayer.frame.width / 2)
      configureCommandTextField(
        promptFrame: commandPromptLayer.frame,
        font: labelFont,
        fontSize: fontSize,
        leadingInset: prefixWidth)
      let labelFrame = CGRect(
        x: horizontalPadding,
        y: labelY,
        width: prefixWidth,
        height: fontSize + 2)
      if commandPromptLabel.frame != labelFrame { commandPromptLabel.frame = labelFrame }
      if commandPromptLabel.contentsScale != scale { commandPromptLabel.contentsScale = scale }
      if (commandPromptLabel.string as? String) != commandPromptPrefix {
        commandPromptLabel.font = labelFont
        commandPromptLabel.fontSize = fontSize
        commandPromptLabel.foregroundColor = Self.nordSnowStorm2CG
        commandPromptLabel.alignmentMode = .left
        commandPromptLabel.string = commandPromptPrefix
      }
    } else {
      hideCommandTextField()
      let availableTextWidth = max(10, commandPromptLayer.frame.width - horizontalPadding * 2)
      let textWidth = ceil((prompt as NSString).size(withAttributes: [.font: labelFont]).width)
      let labelWidth = max(availableTextWidth, textWidth + 2)
      commandPromptLabel.frame = CGRect(
        x: horizontalPadding,
        y: labelY,
        width: labelWidth,
        height: fontSize + 2)
      commandPromptLabel.font = labelFont
      commandPromptLabel.fontSize = fontSize
      commandPromptLabel.foregroundColor = Self.nordSnowStorm2CG
      commandPromptLabel.contentsScale = scale
      commandPromptLabel.alignmentMode = .left
      commandPromptLabel.string = prompt
    }
  }

  func configureCommandTextField() {
    commandTextField.delegate = self
    commandTextField.isHidden = true
    commandTextField.isBordered = false
    commandTextField.drawsBackground = false
    commandTextField.focusRingType = .none
    commandTextField.isEditable = true
    commandTextField.isSelectable = true
    commandTextField.maximumNumberOfLines = 1
    commandTextField.lineBreakMode = .byClipping
    commandTextField.cell?.usesSingleLineMode = true
    commandTextField.cell?.wraps = false
    commandTextField.cell?.isScrollable = true
    commandTextField.textColor = Self.nordSnowStorm2
    commandTextField.backgroundColor = .clear
  }

  func configureCommandTextField(
    promptFrame: CGRect,
    font: NSFont,
    fontSize: CGFloat,
    leadingInset: CGFloat = 0
  ) {
    if commandTextField.font != font {
      commandTextField.font = font
    }
    if commandTextField.textColor != Self.nordSnowStorm2 {
      commandTextField.textColor = Self.nordSnowStorm2
    }
    let targetFrame = CGRect(
      x: promptFrame.minX + 4 + leadingInset,
      y: promptFrame.minY + max(0, (promptFrame.height - fontSize - 4) / 2),
      width: max(10, promptFrame.width - 8 - leadingInset),
      height: fontSize + 5)
    if commandTextField.frame != targetFrame {
      commandTextField.frame = targetFrame
    }
    if commandTextField.isHidden {
      commandTextField.isHidden = false
    }
  }

  static func commandPromptFrame(
    visibleFrame: CGRect,
    screenFrame: CGRect,
    statusBarFrame: CGRect,
    panelFrame: CGRect,
    prompt _: String,
    fontSize: CGFloat
  ) -> CGRect {
    // Width is fixed at the screen's golden fraction — clamped to a
    // sensible minimum so a tiny external display still gets a usable
    // input, and to the screen's interior so the panel never bleeds past
    // the visible region. The prompt text length intentionally does NOT
    // factor in: a long candidate title used to grow the input under the
    // user's cursor mid-typing, which read as a perceptual stutter even
    // when the work was cheap. Long inputs scroll inside the editor
    // instead.
    let availableWidth = max(180, visibleFrame.width - statusBarEdgePadding * 2)
    let maxWidth = max(220, availableWidth)
    let width = min(maxWidth, max(220, screenFrame.width * commandPromptWidthFraction))
    let height = ceil(max(fontSize + 20, 38))
    let minY = visibleFrame.minY - panelFrame.minY + 24
    let topBoundary = min(statusBarFrame.minY, visibleFrame.maxY) - panelFrame.minY
    let usableHeight = max(0, topBoundary - (visibleFrame.minY - panelFrame.minY))
    let goldenTopY = topBoundary - usableHeight * commandPromptTopOffsetFraction
    let maxY = topBoundary - height - 24
    return CGRect(
      x: visibleFrame.midX - panelFrame.minX - width / 2,
      y: max(minY, min(goldenTopY - height, maxY)),
      width: width,
      height: height)
  }

  static func commandPromptFontSize(statusBarFontSize: CGFloat) -> CGFloat {
    max(14, statusBarFontSize)
  }

  func hideCommandTextField() {
    commandTextField.isHidden = true
    if firstResponder === commandTextField || commandTextField.currentEditor() != nil {
      makeFirstResponder(self)
    }
  }

  /// Resign the command field's editor so its reused field editor is dropped.
  /// A *submit* activates another app, which resigns our key window — and the OS
  /// uses that to tear down the field editor, so the next open rebuilds it. A
  /// *cancel* (Escape) has no such trigger, so the reused editor stayed
  /// associated and the next open's refocus was a no-op → no caret. Resigning
  /// here makes the cancel close symmetric with submit.
  func resignCommandTextFieldFocus() {
    guard firstResponder === commandTextField || commandTextField.currentEditor() != nil else {
      return
    }
    makeFirstResponder(self)
  }

  func setCommandTextFieldText(
    _ text: String, cursorIndex: Int, underlineRange: NSRange? = nil,
    underlineInvalid: Bool = false
  ) {
    suppressCommandTextFieldChange = true
    commandLineText = text
    // Always honor the requested caret. Callers that must preserve a caret the
    // user moved with an arrow key or a click (the async suggestion re-render)
    // first fold that live caret back into `commandLineCursorIndex` — see
    // `syncCommandLineCursorFromField` — so "the requested caret" already IS the
    // live one there. Trying to detect that here from an unchanged field string
    // instead wrongly kept the field editor's focus-default caret on open,
    // landing the cursor before the `:`.
    commandLineCursorIndex = cursorIndex
    let font = commandTextField.font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
    if let underline = underlineRange,
      underline.length > 0,
      underline.location >= 0,
      underline.location + underline.length <= (text as NSString).length
    {
      // Render `!<token>` underlined in the COMMAND accent (the same
      // purple as the COMMAND mode badge) so the lock-in reads as part
      // of the command surface rather than a generic green highlight.
      // A token no plugin will answer renders RED instead — the submit
      // is going to fail, and the color says so before the user commits.
      // NSTextField flows `attributedStringValue` into the live field
      // editor (NSTextView); the editor preserves attributes during
      // typing because we re-apply on every refresh.
      let accent = underlineInvalid ? Self.nordAuroraRed : Self.nordAuroraPurple
      let attributed = NSMutableAttributedString(string: text)
      attributed.addAttribute(
        .font, value: font,
        range: NSRange(location: 0, length: (text as NSString).length))
      attributed.addAttribute(
        .foregroundColor, value: Self.nordSnowStorm2,
        range: NSRange(location: 0, length: (text as NSString).length))
      attributed.addAttributes(
        [
          .underlineStyle: NSUnderlineStyle.single.rawValue,
          .underlineColor: accent,
          .foregroundColor: accent,
        ],
        range: underline)
      if commandTextField.attributedStringValue != attributed {
        commandTextField.allowsEditingTextAttributes = true
        commandTextField.attributedStringValue = attributed
      }
    } else {
      if commandTextField.attributedStringValue.length > 0,
        commandTextField.attributedStringValue.string == text,
        !attributedStringHasAttributes(commandTextField.attributedStringValue)
      {
        // Already plain; leave alone.
      } else if commandTextField.stringValue != text
        || attributedStringHasAttributes(commandTextField.attributedStringValue)
      {
        commandTextField.allowsEditingTextAttributes = false
        commandTextField.stringValue = text
      }
    }
    syncCommandTextFieldSelection()
    suppressCommandTextFieldChange = false
  }

  /// Fold the field editor's live caret back into `commandLineCursorIndex`.
  /// Plain arrow keys and mouse clicks move the field editor's caret without
  /// emitting `controlTextDidChange`, so the stored cursor goes stale. A passive
  /// re-render (an async suggestion merge that doesn't change the text) must call
  /// this first, otherwise `setCommandTextFieldText` would force the stale cursor
  /// and the caret would jump to the end of the line mid-edit.
  func syncCommandLineCursorFromField() {
    guard commandTextField.currentEditor() is NSTextView else { return }
    commandLineCursorIndex = commandTextFieldCursorIndex()
  }

  private func attributedStringHasAttributes(_ string: NSAttributedString) -> Bool {
    guard string.length > 0 else { return false }
    var has = false
    string.enumerateAttributes(
      in: NSRange(location: 0, length: string.length),
      options: []
    ) { attrs, _, stop in
      if attrs[.underlineStyle] != nil {
        has = true
        stop.pointee = true
      }
    }
    return has
  }

  func syncCommandTextFieldSelection() {
    guard let editor = commandTextField.currentEditor() as? NSTextView else { return }
    editor.insertionPointColor = Self.nordSnowStorm2
    let value = commandTextField.stringValue
    let cursor = max(0, commandLineCursorIndex)
    let target = NSRange(
      location: utf16Offset(forCharacterOffset: cursor, in: value),
      length: 0)
    // Re-assigning `selectedRange` restarts the caret's blink phase. This runs on
    // every re-render — including each async candidate merge while the flashlight /
    // emoji suggestions stream in — so setting it unconditionally kept resetting
    // the caret to solid (no blink), unlike a plain `:` command with no merges.
    // Only set it when the cursor actually moved, so the blink stays consistent
    // across every command-bar surface.
    if editor.selectedRange != target {
      editor.selectedRange = target
    }
  }

  func commandTextFieldCursorIndex() -> Int {
    guard let editor = commandTextField.currentEditor() as? NSTextView else {
      return commandTextField.stringValue.count
    }
    return characterOffset(
      forUTF16Offset: editor.selectedRange.location, in: commandTextField.stringValue)
  }

  func utf16Offset(forCharacterOffset offset: Int, in text: String) -> Int {
    let clamped = min(max(offset, 0), text.count)
    let index = text.index(text.startIndex, offsetBy: clamped)
    return index.samePosition(in: text.utf16)?.utf16Offset(in: text) ?? text.utf16.count
  }

  func characterOffset(forUTF16Offset offset: Int, in text: String) -> Int {
    let clamped = min(max(offset, 0), text.utf16.count)
    guard
      let utf16Index = text.utf16.index(
        text.utf16.startIndex,
        offsetBy: clamped,
        limitedBy: text.utf16.endIndex)
    else { return text.count }
    if let index = String.Index(utf16Index, within: text) {
      return text.distance(from: text.startIndex, to: index)
    }
    // The UTF-16 offset fell *inside* a grapheme cluster — a surrogate pair or a
    // multi-scalar emoji / combining sequence where NSTextView's segmentation
    // disagreed with Swift's. Snap DOWN to the enclosing cluster's start rather
    // than collapsing to the end of the buffer: the old `text.count` fallback
    // read as the caret teleporting to the line end whenever it crossed such a
    // character.
    var boundaryOffset = 0
    var charCount = 0
    var index = text.startIndex
    while index < text.endIndex {
      let indexUTF16 = index.samePosition(in: text.utf16)?.utf16Offset(in: text) ?? text.utf16.count
      if indexUTF16 > clamped { break }
      boundaryOffset = charCount
      charCount += 1
      index = text.index(after: index)
    }
    return boundaryOffset
  }
}

extension OverlayPanel: NSTextFieldDelegate {
  func controlTextDidBeginEditing(_ obj: Notification) {
    (commandTextField.currentEditor() as? NSTextView)?.insertionPointColor = Self.nordSnowStorm2
  }

  func controlTextDidChange(_ obj: Notification) {
    guard !suppressCommandTextFieldChange else { return }
    // `ctrl+r {x}`: the character just typed names the register, and its
    // text goes in at the caret instead.
    if let wait = commandLineRegisterWait {
      commandLineRegisterWait = nil
      if let name = CommandLineEditing.registerName(
        typedInto: wait, giving: commandTextField.stringValue)
      {
        let text = coordinator?.overlayRegisterText(name) ?? ""
        return applyCommandLineEdit(CommandLineEditing.insert(text, into: wait))
      }
    }
    var raw = commandTextField.stringValue
    // The `:` is the leading character of the buffer now; erasing it
    // (an empty field, or text that no longer starts with `:`) is the
    // gesture that drops back to NORMAL.
    guard raw.hasPrefix(":") else {
      commandLineText = ""
      commandLineCursorIndex = 0
      FlashLog.trace("[input] command_line cancel reason=prompt_erased")
      coordinator?.overlayDidCancelCommandLine()
      return
    }
    var cursor = commandTextFieldCursorIndex()
    // `[flashlight.aliases]` expansion: when the user just typed a
    // whitespace after `!<key>` and `<key>` is registered, rewrite
    // the buffer in place before the downstream parsing layer sees
    // it. The text field's contents + cursor are synced back so the
    // user sees the canonical bang appear under their cursor.
    if let expanded = coordinator?.overlayExpandFlashlightAlias(raw, cursorIndex: cursor) {
      raw = expanded.text
      cursor = expanded.cursorIndex
      suppressCommandTextFieldChange = true
      commandTextField.stringValue = raw
      suppressCommandTextFieldChange = false
    }
    commandLineText = raw
    commandLineCursorIndex = cursor
    syncCommandTextFieldSelection()
    FlashLog.trace(
      "[input] command_line edit length=\(commandLineText.count) cursor=\(commandLineCursorIndex)")
    coordinator?.overlayDidUpdateCommandLine(
      commandLineText,
      cursorIndex: commandLineCursorIndex,
      resetSelection: true)
  }

  func control(
    _ control: NSControl,
    textView: NSTextView,
    doCommandBy commandSelector: Selector
  ) -> Bool {
    guard control === commandTextField else { return false }
    // A key AppKit has no binding for reaches here as `noop:`: Vim's
    // `ctrl+w`, `ctrl+u` and `ctrl+r`, when no key equivalent took them.
    if commandSelector == Self.noopSelector, let event = NSApp.currentEvent,
      event.type == .keyDown, handleCommandLineControlKey(event)
    {
      return true
    }
    // Any other key ends a `ctrl+r` waiting for its register.
    commandLineRegisterWait = nil
    switch commandSelector {
    case #selector(NSResponder.deleteToBeginningOfLine(_:)),
      #selector(NSResponder.deleteToBeginningOfParagraph(_:)):
      // Command-Delete (what a key remapper may turn Control-U into): back
      // to the prompt, as `ctrl+u`, never through the `:` itself.
      applyCommandLineEdit(
        CommandLineEditing.deleteToStart(
          CommandLineEditing.Line(
            text: commandTextField.stringValue, cursor: commandTextFieldCursorIndex())))
      return true
    case #selector(NSResponder.insertNewline(_:)):
      let command = syncCommandLineStateFromFieldForCommand()
      FlashLog.trace("[input] command_line submit command=\(command)")
      // Shift-Return reaches this selector too; the key event says which.
      if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
        coordinator?.overlayDidSubmitCommandLine(command, variant: .shift)
      } else {
        coordinator?.overlayDidSubmitCommandLine(command)
      }
      return true
    case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
      // Option-Return: a single-line command has no use for a literal newline.
      let command = syncCommandLineStateFromFieldForCommand()
      FlashLog.trace("[input] command_line submit variant=option command=\(command)")
      coordinator?.overlayDidSubmitCommandLine(command, variant: .option)
      return true
    case #selector(NSResponder.deleteBackward(_:)):
      // Backspacing the lone `:` (or an already-empty field) erases the
      // prompt and drops back to NORMAL. With a body present, let the
      // field delete normally; controlTextDidChange catches the case
      // where that delete removes the leading colon.
      let value = commandTextField.stringValue
      guard value.isEmpty || value == ":" else { return false }
      commandLineText = ""
      commandLineCursorIndex = 0
      FlashLog.trace("[input] command_line cancel reason=prompt_erased")
      coordinator?.overlayDidCancelCommandLine()
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      if coordinator?.overlayDidCancelDictationIfRecording() == true {
        return true
      }
      commandLineText = ""
      commandLineCursorIndex = 0
      FlashLog.trace("[input] command_line cancel reason=cancel_operation")
      coordinator?.overlayDidCancelCommandLine()
      return true
    case #selector(NSResponder.insertTab(_:)):
      _ = syncCommandLineStateFromFieldForCommand()
      _ = coordinator?.overlayDidInsertCommandLineSelection()
      return true
    case #selector(NSResponder.insertBacktab(_:)):
      _ = coordinator?.overlayDidMoveCommandLineSelection(-1)
      return true
    case #selector(NSResponder.moveUp(_:)):
      _ = coordinator?.overlayDidMoveCommandLineSelection(-1)
      return true
    case #selector(NSResponder.moveDown(_:)):
      _ = coordinator?.overlayDidMoveCommandLineSelection(1)
      return true
    case #selector(NSResponder.moveToEndOfLine(_:)),
      #selector(NSResponder.moveToRightEndOfLine(_:)):
      // NSTextView's default key bindings map Ctrl-E (and layouts that use
      // the right-end variant) to one of these selectors. Because the
      // command field owns a custom delegate, handle the selector explicitly
      // instead of relying on the field editor's fallback path. Keep Flash's
      // cursor model in sync as well: moving the insertion point does not
      // emit controlTextDidChange, and the next candidate render would
      // otherwise snap it back to the old index.
      textView.setSelectedRange(
        NSRange(location: textView.string.utf16.count, length: 0))
      _ = syncCommandLineStateFromFieldForCommand()
      return true
    default:
      return false
    }
  }

  private static let noopSelector = Selector(("noop:"))

  /// Vim's command-line keys the field editor has no binding for, Control
  /// alone on the letter: `ctrl+w` deletes the word before the caret,
  /// `ctrl+u` everything back to the prompt, and `ctrl+r` waits for a
  /// register name, whose text the next key inserts (`controlTextDidChange`).
  func handleCommandLineControlKey(_ event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.modifierKeys)
      .subtracting(.capsLock)
    guard modifiers == .control,
      let key = event.charactersIgnoringModifiers?.lowercased().first, "wur".contains(key),
      commandTextField.currentEditor() != nil
    else { return false }
    let line = CommandLineEditing.Line(
      text: commandTextField.stringValue, cursor: commandTextFieldCursorIndex())
    switch key {
    case "w": applyCommandLineEdit(CommandLineEditing.deleteWordBackward(line))
    case "u": applyCommandLineEdit(CommandLineEditing.deleteToStart(line))
    default:
      commandLineRegisterWait = line
      FlashLog.trace("[input] command_line register_wait")
    }
    return true
  }

  /// Inserts `text` at the command-line cursor (normalizing line breaks to
  /// spaces) and fires `overlayDidUpdateCommandLine` without dismissing the
  /// command line / Flashlight.
  @discardableResult
  func insertTextAtCommandCursor(_ text: String) -> Bool {
    guard commandPromptVisible else { return false }
    let raw = commandTextField.stringValue
    let baseText = raw.isEmpty ? commandLineText : raw
    let normalizedBase = baseText.hasPrefix(":") ? baseText : ":" + baseText
    let cursor: Int
    if let editor = commandTextField.currentEditor() as? NSTextView {
      let range = editor.selectedRange
      let isDefaultSelectAll =
        range.location == 0 && range.length == commandTextField.stringValue.utf16.count
      let isUnsyncedOrigin =
        range.location == 0 && range.length == 0 && commandLineCursorIndex > 0
      if isDefaultSelectAll || isUnsyncedOrigin {
        cursor = commandLineCursorIndex
      } else {
        cursor = commandTextFieldCursorIndex() + (baseText.hasPrefix(":") ? 0 : 1)
      }
    } else {
      cursor = commandLineCursorIndex
    }
    let line = CommandLineEditing.Line(text: normalizedBase, cursor: cursor)
    applyCommandLineEdit(CommandLineEditing.insert(text, into: line))
    return true
  }

  /// Puts an edited line in the field and hands it on as typing would.
  private func applyCommandLineEdit(_ line: CommandLineEditing.Line) {
    suppressCommandTextFieldChange = true
    commandTextField.stringValue = line.text
    suppressCommandTextFieldChange = false
    commandLineText = line.text
    commandLineCursorIndex = line.cursor
    syncCommandTextFieldSelection()
    FlashLog.trace(
      "[input] command_line edit length=\(commandLineText.count) cursor=\(commandLineCursorIndex)")
    coordinator?.overlayDidUpdateCommandLine(
      commandLineText, cursorIndex: commandLineCursorIndex, resetSelection: true)
  }

  @discardableResult
  private func syncCommandLineStateFromFieldForCommand() -> String {
    let raw = commandTextField.stringValue
    let command = raw.hasPrefix(":") ? raw : ":" + raw
    let cursor = commandTextFieldCursorIndex() + (raw.hasPrefix(":") ? 0 : 1)
    commandLineText = command
    commandLineCursorIndex = min(max(0, cursor), command.count)
    return command
  }
}

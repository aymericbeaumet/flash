import AppKit
import ApplicationServices
import FlashCore

// Undo-safe Vim text editing in engaged fields (`mode.text`) and `VISUAL`
// (`mode.visual`). Every mutation selects via `AXSelectedTextRange` (or the
// app's own Shift-selection keys when an app exposes no text) and acts strictly
// through the app's own keys (`clipboard cut`/`copy`/`paste`, `input newline`,
// `input delete_backward`, `input delete_forward`) plus transient pasteboard
// loans (`borrowPasteboard`). Nothing ever writes `AXValue` or `AXSelectedText`
// directly, so native undo stays intact across AppKit, WebKit, Chromium and
// Electron, and terminals are excluded (`@terminals: false`).

extension AppDelegate {
  // MARK: - Placed INSERT entry (`a`, `A`, `I`, `gI`, `o`, `O`)

  func performInsertPlaced(
    _ placement: InsertPlacement,
    completion: @escaping (NormalModeCommandOutcome) -> Void
  ) {
    guard let context = normalModeDispatchContext(),
      !TerminalEmulators.contains(context.bundleIdentifier)
    else { return completion(.unavailable) }
    let pid = context.processID
    let scope = textScope
    runVisualStep { [weak self] done in
      Self.normalModeAXActionQueue.async {
        let detail: FocusedText.Detail =
          placement == .firstNonBlank ? .contents : (placement == .afterCursor ? .caret : .kind)
        let read = NormalModeDispatcher.focusedTextElement(pid: pid, detail: detail)
        let active = scope.isActive(for: read.text, pid: pid, element: read.element?.elementID)
        var movedViaAX = false
        if active, placement == .firstNonBlank, let element = read.element,
          let contents = read.text.contents, let string = contents.text
        {
          let buffer = TextBuffer(string)
          let line = buffer.line(containing: contents.selection.lowerBound)
          let col = buffer.firstNonBlank(of: line)
          movedViaAX = element.select(col..<col, pid: pid)
        }
        DispatchQueue.main.async {
          guard let self, active, self.normalModeDispatchContext()?.processID == pid else {
            completion(.unavailable)
            return done()
          }
          if placement.requiresMultiLine, read.text.kind != .multiLine {
            FlashLog.debug(
              "[text] open_refused_single_line", fields: ["placement": placement.rawValue])
            completion(.unavailable)
            return done()
          }
          let finish = {
            self.enterInsertMode(.explicitCommand)
            completion(.performed)
            done()
          }
          switch placement {
          case .afterCursor:
            guard read.text.caretAtLineEnd == false else { return finish() }
            self.sendInputMotions([(.charRight, times: 1)], context: context, then: finish)
          case .firstNonBlank:
            if movedViaAX { return finish() }
            self.sendInputMotions([(.lineStart, times: 1)], context: context, then: finish)
          case .lineStart:
            self.sendInputMotions([(.lineStart, times: 1)], context: context, then: finish)
          case .lineEnd:
            self.sendInputMotions([(.lineEnd, times: 1)], context: context, then: finish)
          case .openBelow:
            self.sendInputMotions(
              [(.lineEnd, times: 1), (.newline, times: 1)], context: context, then: finish)
          case .openAbove:
            self.sendInputMotions(
              [(.lineStart, times: 1), (.newline, times: 1), (.lineUp, times: 1)],
              context: context, then: finish)
          }
        }
      }
    }
  }

  // MARK: - Direct text edits (`x`, `X`, `s`, `r`, `~`, `J`)

  func performTextEdit(
    _ action: TextEditAction, register: String?, repeatCount: Int,
    completion: @escaping (NormalModeCommandOutcome) -> Void
  ) {
    guard let context = normalModeDispatchContext(),
      !TerminalEmulators.contains(context.bundleIdentifier)
    else { return completion(.unavailable) }
    if case .replaceChar(nil) = action {
      return completion(.unavailable)
    }
    let count = normalizedRepeatCount(repeatCount)
    let pid = context.processID
    let scope = textScope
    runVisualStep { [weak self] done in
      Self.normalModeAXActionQueue.async {
        let read = NormalModeDispatcher.focusedTextElement(pid: pid, detail: .contents)
        guard scope.isActive(for: read.text, pid: pid, element: read.element?.elementID) else {
          return DispatchQueue.main.async {
            completion(.unavailable)
            done()
          }
        }
        enum Plan {
          case none
          case deleteMeasured(String, enterInsert: Bool)
          case pasteReplacement(String, stepLeftAfterPaste: Bool)
          case unmeasuredDelete(InputMotion, times: Int, enterInsert: Bool)
        }
        let plan: Plan
        if let element = read.element, let contents = read.text.contents,
          let string = contents.text
        {
          let buffer = TextBuffer(string)
          let caret = contents.selection.lowerBound
          switch action {
          case .deleteChar, .changeChar:
            let enterInsert = action == .changeChar
            if let range = TextEditEngine.charSpan(
              forward: true, count: count, from: caret, in: buffer),
              element.select(range, pid: pid)
            {
              plan = .deleteMeasured(
                TextEditEngine.substring(range, in: buffer), enterInsert: enterInsert)
            } else if enterInsert {
              // `s` on an empty line enters INSERT directly without deleting a line break.
              plan = .deleteMeasured("", enterInsert: true)
            } else {
              plan = .none
            }
          case .deleteCharBefore:
            if let range = TextEditEngine.charSpan(
              forward: false, count: count, from: caret, in: buffer),
              element.select(range, pid: pid)
            {
              plan = .deleteMeasured(
                TextEditEngine.substring(range, in: buffer), enterInsert: false)
            } else {
              plan = .none
            }
          case .replaceChar(let ch?):
            if let range = TextEditEngine.replaceSpan(count: count, from: caret, in: buffer),
              element.select(range, pid: pid)
            {
              let original = TextEditEngine.substring(range, in: buffer)
              let replaced = TextEditEngine.replaceCharacters(in: original, with: ch)
              // Step back one character after paste so the caret lands on the last replaced char,
              // ordered strictly behind the app's native Cmd-V in its event queue.
              plan = .pasteReplacement(replaced, stepLeftAfterPaste: !replaced.isEmpty)
            } else {
              plan = .none
            }
          case .replaceChar(nil):
            plan = .none
          case .toggleCase:
            if let range = TextEditEngine.charSpan(
              forward: true, count: count, from: caret, in: buffer),
              element.select(range, pid: pid)
            {
              let original = TextEditEngine.substring(range, in: buffer)
              plan = .pasteReplacement(
                TextEditEngine.toggleCase(original), stepLeftAfterPaste: false)
            } else {
              plan = .none
            }
          case .joinLines(let raw):
            if let joined = TextEditEngine.joinLines(
              from: caret, count: count, insertSpace: !raw, in: buffer),
              element.select(joined.range, pid: pid)
            {
              plan = .pasteReplacement(joined.replacement, stepLeftAfterPaste: false)
            } else {
              plan = .none
            }
          case .incrementNumber, .decrementNumber:
            let delta = action == .incrementNumber ? count : -count
            if let adjusted = TextEditEngine.adjustNumber(delta: delta, from: caret, in: buffer),
              element.select(adjusted.range, pid: pid)
            {
              plan = .pasteReplacement(adjusted.replacement, stepLeftAfterPaste: true)
            } else {
              plan = .none
            }
          }
        } else {
          switch action {
          case .deleteChar:
            plan = .unmeasuredDelete(.deleteForward, times: count, enterInsert: false)
          case .deleteCharBefore:
            plan = .unmeasuredDelete(.deleteBackward, times: count, enterInsert: false)
          case .changeChar:
            plan = .unmeasuredDelete(.deleteForward, times: count, enterInsert: true)
          case .replaceChar, .toggleCase, .joinLines, .incrementNumber, .decrementNumber:
            plan = .none
          }
        }
        DispatchQueue.main.async {
          guard let self, self.normalModeDispatchContext()?.processID == pid else {
            completion(.noTarget)
            return done()
          }
          switch plan {
          case .none:
            completion(.unavailable)
            done()
          case .deleteMeasured(let deleted, let enterInsert):
            if deleted.isEmpty {
              if enterInsert { self.enterInsertMode(.explicitCommand) }
              completion(.performed)
              return done()
            }
            self.registers.writeDelete(deleted, register: register, linewise: false)
            self.sendInputMotions([(.deleteBackward, times: 1)], context: context) {
              if enterInsert { self.enterInsertMode(.explicitCommand) }
              completion(.performed)
              done()
            }
          case .pasteReplacement(let replacement, let stepLeftAfterPaste):
            self.pasteTransientReplacement(replacement, context: context) {
              if stepLeftAfterPaste {
                self.sendInputMotions([(.charLeft, times: 1)], context: context) {
                  completion(.performed)
                  done()
                }
              } else {
                completion(.performed)
                done()
              }
            }
          case .unmeasuredDelete(let motion, let times, let enterInsert):
            self.sendInputMotions([(motion, times: times)], context: context) {
              if enterInsert { self.enterInsertMode(.explicitCommand) }
              completion(.chordSent)
              done()
            }
          }
        }
      }
    }
  }

  // MARK: - Operator-pending text edits (`d`, `c`, `y`, `>`, `<`, `gu`, `gU`, `g~`)

  func performTextOperator(
    _ request: TextOperatorRequest, repeatCount: Int,
    completion: @escaping (NormalModeCommandOutcome) -> Void
  ) {
    guard let context = normalModeDispatchContext(),
      !TerminalEmulators.contains(context.bundleIdentifier)
    else { return completion(.unavailable) }
    let resolvedTarget: TextOperatorTarget
    let isRepeat: Bool
    if let reversed = request.repeatCharSearch {
      guard let last = lastCharacterSearch else { return completion(.unavailable) }
      resolvedTarget = .motion(.find(reversed ? last.reversed : last))
      isRepeat = true
    } else if let target = request.target {
      resolvedTarget = target
      isRepeat = false
    } else {
      return completion(.unavailable)
    }
    let pendingSearch: TextCharacterSearch?
    if case .motion(.find(let search)) = resolvedTarget, !isRepeat {
      pendingSearch = search
    } else {
      pendingSearch = nil
    }
    let count = normalizedRepeatCount(repeatCount)
    let pid = context.processID
    let scope = textScope
    let readsVisible: Bool
    if case .motion(let m) = resolvedTarget {
      readsVisible = m == .screenTop || m == .screenMiddle || m == .screenBottom
    } else {
      readsVisible = false
    }
    runVisualStep { [weak self] done in
      Self.normalModeAXActionQueue.async {
        let read = NormalModeDispatcher.focusedTextElement(pid: pid, detail: .contents)
        guard scope.isActive(for: read.text, pid: pid, element: read.element?.elementID) else {
          return DispatchQueue.main.async {
            completion(.unavailable)
            done()
          }
        }
        enum Plan {
          case none
          case yank(String)
          case deleteEmptyThenInsert
          case deleteMeasured(TextEditSpan, enterInsert: Bool)
          case transform(String)
          case unmeasured([(InputMotion, times: Int)], op: TextOperator)
        }
        let unmeasured: () -> Plan = {
          guard
            let keys = Self.unmeasuredKeys(for: request.op, target: resolvedTarget, count: count)
          else { return .none }
          return .unmeasured(keys, op: request.op)
        }
        let plan: Plan
        if let element = read.element, let contents = read.text.contents,
          let string = contents.text
        {
          let buffer = TextBuffer(string)
          let visible = readsVisible ? element.visibleRange() : nil
          let caret = contents.selection.lowerBound
          if let span = TextEditEngine.span(
            for: request.op, target: resolvedTarget, count: count, from: caret, in: buffer,
            visible: visible, isRepeat: isRepeat)
          {
            switch request.op {
            case .yank:
              plan = span.yankText.isEmpty ? .none : .yank(span.yankText)
            case .delete, .change:
              let enterInsert = request.op == .change
              if span.range.isEmpty {
                if enterInsert {
                  _ = element.select(span.range, pid: pid)
                  plan = .deleteEmptyThenInsert
                } else {
                  plan = .none
                }
              } else if element.select(span.range, pid: pid) {
                plan = .deleteMeasured(span, enterInsert: enterInsert)
              } else {
                plan = unmeasured()
              }
            case .indent, .outdent, .lowercase, .uppercase, .toggleCase:
              guard !span.range.isEmpty else {
                plan = .none
                break
              }
              let original = TextEditEngine.substring(span.range, in: buffer)
              let replaced = TextEditEngine.transform(original, by: request.op, indentCount: 1)
              if replaced == original {
                plan = .none
              } else if element.select(span.range, pid: pid) {
                plan = .transform(replaced)
              } else {
                plan = .none
              }
            }
          } else {
            plan = .none
          }
        } else {
          plan = unmeasured()
        }
        DispatchQueue.main.async {
          guard let self, self.normalModeDispatchContext()?.processID == pid else {
            completion(.noTarget)
            return done()
          }
          if let pendingSearch { self.lastCharacterSearch = pendingSearch }
          switch plan {
          case .none:
            completion(.unavailable)
            done()
          case .yank(let text):
            self.registers.write(text, register: request.register)
            completion(.performed)
            done()
          case .deleteEmptyThenInsert:
            self.enterInsertMode(.explicitCommand)
            completion(.performed)
            done()
          case .deleteMeasured(let span, let enterInsert):
            self.registers.writeDelete(
              span.yankText, register: request.register, linewise: span.linewise)
            self.sendInputMotions([(.deleteBackward, times: 1)], context: context) {
              if enterInsert { self.enterInsertMode(.explicitCommand) }
              completion(.performed)
              done()
            }
          case .transform(let replacement):
            self.pasteTransientReplacement(replacement, context: context) {
              completion(.performed)
              done()
            }
          case .unmeasured(let keys, let op):
            self.sendInputMotions(keys, context: context) {
              switch op {
              case .yank:
                self.performSourceCommand(
                  URLCommand.clipboardCopy.requiredSourceCommand, context: context,
                  completion: { _ in
                    self.sendInputMotions([(.charLeft, times: 1)], context: context) {
                      completion(.chordSent)
                      done()
                    }
                  })
              case .delete, .change:
                let enterInsert = op == .change
                if request.register == "_" {
                  self.sendInputMotions([(.deleteBackward, times: 1)], context: context) {
                    if enterInsert { self.enterInsertMode(.explicitCommand) }
                    completion(.chordSent)
                    done()
                  }
                } else {
                  self.performSourceCommand(
                    URLCommand.clipboardCut.requiredSourceCommand, context: context,
                    completion: { _ in
                      if enterInsert { self.enterInsertMode(.explicitCommand) }
                      completion(.chordSent)
                      done()
                    })
                }
              default:
                completion(.unavailable)
                done()
              }
            }
          }
        }
      }
    }
  }

  /// Safe fallback selection keys when an app exposes no text (`AXValue`) or
  /// refuses `AXSelectedTextRange`. Never guesses for text objects or transforms.
  private static func unmeasuredKeys(
    for op: TextOperator, target: TextOperatorTarget, count: Int
  ) -> [(InputMotion, times: Int)]? {
    guard op == .delete || op == .change || op == .yank else { return nil }
    switch target {
    case .line:
      var keys: [(InputMotion, times: Int)] = [(.lineStart, 1), (.selectLineEnd, 1)]
      if count > 1 { keys.append((.selectDown, count - 1)) }
      return keys
    case .lineEnd:
      return [(.selectLineEnd, 1)]
    case .motion(let motion):
      let motionCount: Int? =
        (motion == .firstLine || motion == .lastLine) && count == 1 ? nil : count
      guard let step = VisualPlan.fallback(for: motion, count: motionCount) else { return nil }
      return [step]
    case .object:
      return nil
    }
  }

  /// Replaces the currently selected text with `replacement` using a transient
  /// pasteboard loan (`org.nspasteboard.TransientType`) + the app's native
  /// Paste command, keeping both the user's clipboard and app Undo intact.
  func pasteTransientReplacement(
    _ replacement: String, context: AppContext, then: @escaping () -> Void
  ) {
    guard let giveBack = borrowPasteboard(for: replacement) else { return then() }
    performSourceCommand(
      URLCommand.clipboardPaste.requiredSourceCommand, context: context,
      completion: { _ in
        giveBack()
        then()
      })
  }

  /// Dispatches a sequence of `input` motions through the focused app's bindings.
  func sendInputMotions(
    _ keys: [(InputMotion, times: Int)], context: AppContext, then: @escaping () -> Void
  ) {
    guard let first = keys.first else { return then() }
    performSourceCommand(
      URLCommand.inputMotion(first.0).requiredSourceCommand, repeatCount: first.times,
      context: context, strokeIntervalMs: Self.moveStrokeIntervalMs,
      completion: { [weak self] _ in
        self?.sendInputMotions(Array(keys.dropFirst()), context: context, then: then)
      })
  }
}

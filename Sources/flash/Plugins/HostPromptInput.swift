import AppKit
import ApplicationServices
import FlashCore
import FlashProviders
import Foundation

/// Generic host executor for `host.input op='borrow_paste_and_submit'`
/// (`input_paste` capability).
///
/// Handles the OS-owned steps that a plugin must never touch directly:
/// - optional menu-bar new-composer press (with `Cmd+N` fallback)
/// - focusing an editable AX composer field in the target app
/// - borrowing `NSPasteboard` (saving and restoring prior contents atomically)
/// - pasting text, optionally pressing Return, and optionally entering INSERT.
///
/// Refuses Flash's own PID and protected credential/auth apps via
/// `PluginSensitiveTarget`, and refuses calls outside an active user request.
final class HostPromptInput: @unchecked Sendable {
  private let axQueue = DispatchQueue(label: "flash.host.input.ax", qos: .userInitiated)
  private let menuPresser = AXMenuPathPresser()
  private let settleDeadline = PollDeadline("core:host_input_settle", priority: .high, on: .main)
  private weak var owner: AppDelegate?

  init(owner: AppDelegate) {
    self.owner = owner
  }

  func cancel() {
    settleDeadline.cancel()
  }

  /// Normalizes a menu title for case-insensitive matching against plugin-supplied
  /// titles (stripping trailing ellipsis dots).
  static func normalizeMenuTitle(_ raw: String) -> String {
    var normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    while normalized.hasSuffix("…") || normalized.hasSuffix(".") {
      normalized.removeLast()
    }
    return normalized.trimmingCharacters(in: .whitespaces)
  }

  func performBorrowPasteAndSubmit(
    pid: pid_t,
    bundleID: String,
    text: String,
    newChatMenuTitles: [String]?,
    submit: Bool,
    enterInsert: Bool,
    scope: PluginHostRequestScope,
    completion: @escaping (Bool) -> Void
  ) {
    guard scope.isCurrent(), !PluginSensitiveTarget.isBlocked(pid: pid) else {
      completion(false)
      return
    }
    DispatchQueue.main.async { [weak self] in
      guard let self, scope.isCurrent() else {
        completion(false)
        return
      }
      if let app = NSRunningApplication(processIdentifier: pid) {
        RunningApplicationActivation.activate(app, options: [.activateAllWindows])
      }
      let titles = Set(
        (newChatMenuTitles ?? []).map(Self.normalizeMenuTitle).filter { !$0.isEmpty })
      let afterNewChat = { [weak self] in
        guard let self, scope.isCurrent() else {
          completion(false)
          return
        }
        guard !text.isEmpty else {
          if enterInsert { self.owner?.enterInsertMode(.typingCommand) }
          completion(true)
          return
        }
        self.focusAndPaste(
          pid: pid, bundleID: bundleID, text: text, submit: submit, enterInsert: enterInsert,
          scope: scope, completion: completion)
      }

      if !titles.isEmpty {
        self.axQueue.async { [weak self] in
          let pressed = Self.pressMatchingMenuItem(pid: pid, titles: titles)
          DispatchQueue.main.async {
            if !pressed, let chord = HotkeySyntax.parse(hotkey: "cmd+n") {
              self?.owner?.mappings.noteSyntheticKey(
                virtualKey: chord.virtualKey, flags: chord.eventFlags)
              _ = NormalModeDispatcher.sendKey(
                virtualKey: chord.keyCode, flags: chord.eventFlags, to: pid)
            }
            self?.settleDeadline.arm(afterMs: 120) {
              afterNewChat()
            }
          }
        }
      } else {
        afterNewChat()
      }
    }
  }

  private func focusAndPaste(
    pid: pid_t,
    bundleID: String,
    text: String,
    submit: Bool,
    enterInsert: Bool,
    scope: PluginHostRequestScope,
    completion: @escaping (Bool) -> Void
  ) {
    axQueue.async { [weak self] in
      let app = AXApp.make(pid: pid, messagingTimeout: 0.4)
      let alreadyFocused: Bool = {
        guard let focused = AXAttribute.element(app, kAXFocusedUIElementAttribute as String) else {
          return false
        }
        return NormalModeDispatcher.isEditableElement(focused, maxDepth: 4)
      }()
      let focusResult: NormalModeDispatcher.FocusTextInputResult =
        alreadyFocused ? .focused : NormalModeDispatcher.focusTextInputResult(pid: pid, index: 1)
      DispatchQueue.main.async { [weak self] in
        guard let self, scope.isCurrent() else {
          completion(false)
          return
        }
        let doPaste = { [weak self] in
          guard let self, scope.isCurrent(), let owner = self.owner else {
            completion(false)
            return
          }
          let restore = owner.borrowPasteboard(for: text)
          self.dispatchPaste(pid: pid, bundleID: bundleID) { [weak self] pasted in
            guard let self else {
              restore?()
              completion(false)
              return
            }
            self.settleDeadline.arm(afterMs: 120) { [weak self] in
              restore?()
              guard let self, scope.isCurrent() else {
                completion(false)
                return
              }
              if pasted && submit, let ret = HotkeySyntax.parse(hotkey: "return") {
                self.owner?.mappings.noteSyntheticKey(
                  virtualKey: ret.virtualKey, flags: ret.eventFlags)
                _ = NormalModeDispatcher.sendKey(
                  virtualKey: ret.keyCode, flags: ret.eventFlags, to: pid)
              }
              if enterInsert {
                self.owner?.enterInsertMode(.typingCommand)
              }
              completion(pasted)
            }
          }
        }
        switch focusResult {
        case .focused, .notFound:
          doPaste()
        case .needsClick(let point):
          _ = ActionDispatcher.synthesizeClick(
            at: ScreenPoint<NSSpace>(point), action: .leftClick, modifiers: [], restoring: .stay
          ) {
            doPaste()
          }
        }
      }
    }
  }

  private func dispatchPaste(
    pid: pid_t, bundleID: String, completion: @escaping (Bool) -> Void
  ) {
    axQueue.async { [weak self] in
      let pressed = self?.menuPresser.press(["Edit", "Paste"], pid: pid) ?? false
      DispatchQueue.main.async { [weak self] in
        if pressed {
          completion(true)
          return
        }
        guard let chord = HotkeySyntax.parse(hotkey: "cmd+v") else {
          completion(false)
          return
        }
        self?.owner?.mappings.noteSyntheticKey(
          virtualKey: chord.virtualKey, flags: chord.eventFlags)
        let sent = NormalModeDispatcher.sendKey(
          virtualKey: chord.keyCode, flags: chord.eventFlags, to: pid)
        completion(sent)
      }
    }
  }

  private static func pressMatchingMenuItem(
    pid: pid_t, titles: Set<String>, maxNodes: Int = 400
  ) -> Bool {
    let app = AXApp.make(pid: pid, messagingTimeout: 0.5)
    let barItems = AXMenuBar.items(of: app)
    guard !barItems.isEmpty else { return false }

    var queue: [AXUIElement] = Array(barItems.dropFirst())
    var cursor = 0
    while cursor < queue.count, cursor < maxNodes {
      let element = queue[cursor]
      cursor += 1
      var roleRaw: CFTypeRef?
      guard
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRaw)
          == .success, let role = roleRaw as? String
      else { continue }
      if role == kAXMenuItemRole as String {
        var titleRaw: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRaw)
          == .success, let title = titleRaw as? String,
          titles.contains(normalizeMenuTitle(title))
        {
          var enabledRaw: CFTypeRef?
          let enabled =
            AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabledRaw)
              == .success ? ((enabledRaw as? Bool) ?? true) : true
          if enabled {
            return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
          }
        }
      }
      let children = AXAttribute.children(element)
      if !children.isEmpty { queue.append(contentsOf: children) }
    }
    return false
  }
}

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FlashCore
import FlashProviders

/// AX-level helpers normal-mode uses to drive the focused app
/// directly: synthesizing keystrokes, copying text to the clipboard,
/// resolving the current document URL, detecting/defocusing editable
/// elements.
///
/// Split out of NormalMode.swift; same public surface, no behaviour
/// change.
extension NormalModeDispatcher {
  struct EditableFocusRepairCandidate: Equatable {
    var role: String?
    var subrole: String?
    var frame: CGRect?
    var enabled: Bool
    var hidden: Bool
    var isEditable: Bool
  }

  /// Stamped on every Flash-synthesized keyboard event (via `.eventSourceUserData`)
  /// so the normal-mode key tap never swallows our own output — `/`→⌘F, undo,
  /// tab chords, ⌘V paste, etc. Mirrors `ActionDispatcher.syntheticMouseEventTag`.
  static let syntheticKeyEventTag: Int64 = 0x46_4C_53_4B  // "FLSK"

  @discardableResult
  static func sendKey(
    virtualKey: CGKeyCode,
    flags: CGEventFlags = [],
    to pid: pid_t
  ) -> Bool {
    let source = SyntheticEventSources.session
    guard
      let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false)
    else { return false }
    let modifiers =
      flags.isEmpty || !UIKitApps.hostsUIKit(pid: pid) ? [] : UIKitApps.modifierKeys(in: flags)
    var held: CGEventFlags = []
    for modifier in modifiers {
      held.insert(modifier.flag)
      postModifierKey(modifier.key, down: true, flags: held, source: source, to: pid)
    }
    down.flags = flags
    up.flags = flags
    down.setIntegerValueField(.eventSourceUserData, value: syntheticKeyEventTag)
    up.setIntegerValueField(.eventSourceUserData, value: syntheticKeyEventTag)
    down.postToPid(pid)
    up.postToPid(pid)
    for modifier in modifiers.reversed() {
      held.remove(modifier.flag)
      postModifierKey(modifier.key, down: false, flags: held, source: source, to: pid)
    }
    return true
  }

  /// A modifier key's own press or release (see `UIKitApps`); `flags` is the
  /// modifier state after it.
  private static func postModifierKey(
    _ key: CGKeyCode, down: Bool, flags: CGEventFlags, source: CGEventSource?, to pid: pid_t
  ) {
    guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
    else { return }
    event.flags = flags
    event.setIntegerValueField(.eventSourceUserData, value: syntheticKeyEventTag)
    event.postToPid(pid)
  }

  /// Post one modifier chord to the session event stream so macOS can handle
  /// system shortcuts that do not belong to a target application.
  @discardableResult
  static func sendGlobalKey(
    virtualKey: CGKeyCode,
    flags: CGEventFlags
  ) -> Bool {
    guard let events = focusedKeyEvents(virtualKey: virtualKey, flags: flags) else { return false }
    events.down.post(tap: .cghidEventTap)
    events.up.post(tap: .cghidEventTap)
    return true
  }

  /// Test seam. Production posts at the annotated session tap: downstream of
  /// `KeyboardCaptureTap`, so the stroke is not swallowed as another hyper
  /// key, and the window server attaches it to the key window. `postToPid`
  /// has no window, so Alacritty drops it while the hyper key is still
  /// physically down. Volume is an auxiliary system event and does not take
  /// this path.
  static var focusedKeyPoster: (CGEvent) -> Void = { event in
    event.post(tap: .cgAnnotatedSessionEventTap)
  }

  /// One key down/up for the focused app. A private source keeps the held
  /// hyper key out of the event; the session keyboard type still fills the
  /// function-key unicode arrows and F-keys need.
  static func focusedKeyEvents(
    virtualKey: CGKeyCode,
    flags: CGEventFlags
  ) -> (down: CGEvent, up: CGEvent)? {
    let source = SyntheticEventSources.focusedKeyboardSource()
    guard
      let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false)
    else { return nil }
    down.flags = flags
    up.flags = flags
    down.setIntegerValueField(.eventSourceUserData, value: syntheticKeyEventTag)
    up.setIntegerValueField(.eventSourceUserData, value: syntheticKeyEventTag)
    return (down, up)
  }

  /// Posts one key into the focused app's key window. See `focusedKeyPoster`.
  @discardableResult
  static func sendFocusedKey(
    virtualKey: CGKeyCode,
    flags: CGEventFlags = []
  ) -> Bool {
    guard let events = focusedKeyEvents(virtualKey: virtualKey, flags: flags) else { return false }
    focusedKeyPoster(events.down)
    focusedKeyPoster(events.up)
    return true
  }

  @discardableResult
  static func typeText(_ text: String, to pid: pid_t) -> Bool {
    let source = SyntheticEventSources.session
    var ok = true
    for unit in text.utf16 {
      guard
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
      else {
        ok = false
        continue
      }
      var character = UniChar(unit)
      down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &character)
      down.setIntegerValueField(.eventSourceUserData, value: syntheticKeyEventTag)
      up.setIntegerValueField(.eventSourceUserData, value: syntheticKeyEventTag)
      down.postToPid(pid)
      up.postToPid(pid)
    }
    return ok
  }

  /// Insert `text` as a single synthetic Unicode key event — the whole string
  /// typed at once, without touching the clipboard. Unlike `typeText` (one event
  /// per UTF-16 unit, which garbles surrogate pairs / multi-scalar clusters),
  /// this carries the full UTF-16 in one event, so emoji insert correctly.
  @discardableResult
  static func insertUnicode(_ text: String, to pid: pid_t) -> Bool {
    let source = SyntheticEventSources.session
    guard
      let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
    else { return false }
    var utf16 = Array(text.utf16)
    down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
    up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
    down.setIntegerValueField(.eventSourceUserData, value: syntheticKeyEventTag)
    up.setIntegerValueField(.eventSourceUserData, value: syntheticKeyEventTag)
    down.postToPid(pid)
    up.postToPid(pid)
    return true
  }

  static func copy(_ value: String) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(value, forType: .string)
  }

  struct TextSelectionSnapshot {
    let element: AXUIElement?
    let identity: TextSelectionIdentity
  }

  enum SelectionCollapseResult { case collapsed, unsupported, changed }

  /// Capture both the bytes and the AX identity: later steps must not follow a
  /// newly focused field or collapse a selection the user changed meanwhile.
  static func captureTextSelection(pid: pid_t) -> TextSelectionSnapshot {
    let app = AXApp.make(pid: pid)
    let focused = elementAttribute(app, kAXFocusedUIElementAttribute as String)
    let text = focused.flatMap { stringAttribute($0, kAXSelectedTextAttribute as String) }
    return TextSelectionSnapshot(
      element: focused,
      identity: TextSelectionIdentity(
        text: text.flatMap { $0.isEmpty ? nil : $0 },
        range: focused.flatMap(selectedTextRange)))
  }

  static func textSelectionState(
    _ captured: TextSelectionSnapshot, pid: pid_t
  ) -> TextSelectionIdentity.State {
    let current = captureTextSelection(pid: pid)
    switch (captured.element, current.element) {
    case (nil, nil): break
    case (let original?, let focused?) where CFEqual(original, focused): break
    default: return .changed
    }
    return captured.identity.state(comparedTo: current.identity)
  }

  /// Mutate only the element and range captured by the yank, never a fresh
  /// lookup's replacement. A copy action may have already collapsed it.
  static func collapseSelectedText(
    _ captured: TextSelectionSnapshot, pid: pid_t, shouldContinue: () -> Bool = { true }
  ) -> SelectionCollapseResult {
    switch textSelectionState(captured, pid: pid) {
    case .changed: return .changed
    case .collapsed: return .collapsed
    case .unchanged: break
    }
    guard let focused = captured.element, let range = captured.identity.range else {
      return .unsupported
    }
    if range.length == 0 { return .collapsed }
    var collapsed = CFRange(location: range.location + range.length, length: 0)
    guard let value = AXValueCreate(.cfRange, &collapsed) else { return .unsupported }
    guard shouldContinue() else { return .changed }
    return AXUIElementSetAttributeValue(
      focused, kAXSelectedTextRangeAttribute as CFString, value) == .success
      ? .collapsed : .unsupported
  }

  private static func selectedTextRange(_ element: AXUIElement) -> NSRange? {
    var raw: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        element, kAXSelectedTextRangeAttribute as CFString, &raw) == .success,
      let raw, CFGetTypeID(raw) == AXValueGetTypeID()
    else { return nil }
    let value = raw as! AXValue
    var range = CFRange(location: 0, length: 0)
    guard AXValueGetType(value) == .cfRange, AXValueGetValue(value, .cfRange, &range),
      range.location >= 0, range.length >= 0, range.location <= Int.max - range.length
    else { return nil }
    return NSRange(location: range.location, length: range.length)
  }

  static func documentURL(pid: pid_t) -> String? {
    let app = AXApp.make(pid: pid)
    var focusedRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedRaw)
      == .success,
      let element = focusedRaw,
      CFGetTypeID(element) == AXUIElementGetTypeID(),
      let url = documentURLNear(element as! AXUIElement)
    {
      return url
    }

    var windowRaw: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowRaw)
        == .success,
      let window = windowRaw,
      CFGetTypeID(window) == AXUIElementGetTypeID()
    else { return nil }
    let focusedWindow = window as! AXUIElement
    if let url = urlAttribute(focusedWindow, kAXDocumentAttribute as String)
      ?? urlAttribute(focusedWindow, kAXURLAttribute as String)
    {
      return url
    }
    return firstDocumentURL(in: focusedWindow, maxNodes: 2_000)
  }

  /// Close the focused window of `pid` by pressing its standard close button
  /// (the red traffic-light control). This shuts the OS window itself —
  /// distinct from `tab close`/⌘W, which close a tab in tabbed apps. Returns
  /// false when the window exposes no AX close button (borderless/custom
  /// windows) so the caller can fall back to a keystroke.
  static func closeFocusedWindow(pid: pid_t) -> Bool {
    let app = AXApp.make(pid: pid)
    guard
      let window = elementAttribute(app, kAXFocusedWindowAttribute as String)
        ?? elementAttribute(app, kAXMainWindowAttribute as String)
    else {
      return false
    }
    guard let closeButton = elementAttribute(window, kAXCloseButtonAttribute as String) else {
      return false
    }
    return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
  }

  /// How many standard windows `pid` has (`AXStandardWindow`: documents,
  /// conversations, browser windows; not dialogs, sheets or floating
  /// panels), on every Space and minimized ones included; nil when its
  /// windows cannot be read. `app close` quits an app at its last one.
  static func standardWindowCount(pid: pid_t) -> Int? {
    var raw: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(AXApp.make(pid: pid), kAXWindowsAttribute as CFString, &raw)
        == .success, let windows = raw as? [AXUIElement]
    else { return nil }
    return windows.filter {
      stringAttribute($0, kAXSubroleAttribute as String) == kAXStandardWindowSubrole as String
    }.count
  }

  static func strongEditableFocusCandidates(
    _ candidates: [EditableFocusRepairCandidate],
    windowFrame: CGRect?
  ) -> [EditableFocusRepairCandidate] {
    var strong: [EditableFocusRepairCandidate] = []
    for candidate in candidates
    where editableFocusCandidateIsStrong(candidate, windowFrame: windowFrame) {
      if !strong.contains(where: { editableFocusCandidatesRepresentSameElement($0, candidate) }) {
        strong.append(candidate)
      }
    }
    return strong
  }

  private static func editableFocusCandidateIsStrong(
    _ candidate: EditableFocusRepairCandidate,
    windowFrame: CGRect?
  ) -> Bool {
    guard candidate.isEditable, candidate.enabled, !candidate.hidden else { return false }
    guard let role = candidate.role, editableFocusRepairRoles.contains(role) else { return false }
    guard candidate.subrole != "AXSearchField" else { return false }
    guard let frame = candidate.frame, frame.width >= 20, frame.height >= 12 else {
      return false
    }
    guard let windowFrame else { return true }
    let intersection = frame.intersection(windowFrame)
    guard !intersection.isNull, !intersection.isEmpty else { return false }
    return area(intersection) / area(frame) >= 0.5
  }

  private static func editableFocusCandidatesRepresentSameElement(
    _ lhs: EditableFocusRepairCandidate,
    _ rhs: EditableFocusRepairCandidate
  ) -> Bool {
    guard lhs.role == rhs.role, let left = lhs.frame, let right = rhs.frame else {
      return false
    }
    let intersection = left.intersection(right)
    guard !intersection.isNull, !intersection.isEmpty else { return false }
    return area(intersection) / min(area(left), area(right)) >= 0.9
  }

  private static func area(_ rect: CGRect) -> CGFloat {
    max(0, rect.width) * max(0, rect.height)
  }

  private static func documentURLNear(_ element: AXUIElement) -> String? {
    var current = element
    for _ in 0..<10 {
      if role(of: current).map({ documentRoles.contains($0) }) == true {
        if let url = urlAttribute(current, kAXURLAttribute as String)
          ?? urlAttribute(current, kAXDocumentAttribute as String)
        {
          return url
        }
      }
      guard let parent = elementAttribute(current, kAXParentAttribute as String) else {
        return nil
      }
      current = parent
    }
    return nil
  }

  private static func firstDocumentURL(in root: AXUIElement, maxNodes: Int) -> String? {
    var queue = [root]
    var index = 0
    while index < queue.count, index < maxNodes {
      let element = queue[index]
      index += 1
      if role(of: element).map({ documentRoles.contains($0) }) == true {
        if let url = urlAttribute(element, kAXURLAttribute as String)
          ?? urlAttribute(element, kAXDocumentAttribute as String)
        {
          return url
        }
      }
      var raw: CFTypeRef?
      if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw)
        == .success,
        let children = raw as? [AXUIElement]
      {
        queue.append(contentsOf: children)
      }
    }
    return nil
  }

  private static let editableFocusRepairRoles: Set<String> = [
    "AXTextField", "AXTextArea",
  ]

  /// Result of `input focus` (`gi`): focus moved via `AXFocused`, focus
  /// requires a primary-click fallback at an NSScreen point (Chromium/Electron
  /// often ignore `kAXFocusedAttribute` writes), or no editable input was found.
  enum FocusTextInputResult: Equatable, Sendable {
    case focused
    case needsClick(CGPoint)
    case notFound
  }

  /// Pure candidate record for `input focus` (`gi`) filtering and ranking.
  struct FocusableTextInputCandidate: Equatable, Sendable {
    var role: String?
    var subrole: String?
    var editable: Bool?
    var valueSettable: Bool?
    var selectedTextRangeSettable: Bool?
    var roleDescription: String?
    var frame: CGRect
    var enabled: Bool
    var hidden: Bool
    var inNavChrome: Bool
  }

  /// Selects the `requestedIndex`-th (1-based) valid editable input from
  /// `candidates`, skipping disabled/hidden/zero-size/offscreen elements and
  /// prioritizing visible window content ahead of toolbar/nav chrome, then
  /// reading order (top-to-bottom, left-to-right in AX coordinates).
  static func selectFocusTextInputIndex(
    from candidates: [FocusableTextInputCandidate],
    windowFrame: CGRect?,
    requestedIndex: Int
  ) -> Int? {
    var ranked: [(originalIndex: Int, candidate: FocusableTextInputCandidate)] = []
    for (idx, candidate) in candidates.enumerated() {
      guard candidate.enabled, !candidate.hidden else { continue }
      guard candidate.frame.width >= 10, candidate.frame.height >= 8 else { continue }
      if let windowFrame, !windowFrame.isNull, !windowFrame.isEmpty {
        let visible = candidate.frame.intersection(windowFrame)
        guard !visible.isNull, visible.width >= 4, visible.height >= 4 else { continue }
      }
      guard
        EditableTextClassifier.isTextInput(
          role: candidate.role,
          subrole: candidate.subrole,
          editable: candidate.editable,
          valueSettable: candidate.valueSettable,
          selectedTextRangeSettable: candidate.selectedTextRangeSettable,
          roleDescription: candidate.roleDescription)
      else { continue }
      ranked.append((idx, candidate))
    }
    guard !ranked.isEmpty else { return nil }
    ranked.sort { lhs, rhs in
      if lhs.candidate.inNavChrome != rhs.candidate.inNavChrome {
        return !lhs.candidate.inNavChrome
      }
      if abs(lhs.candidate.frame.minY - rhs.candidate.frame.minY) > 8 {
        return lhs.candidate.frame.minY < rhs.candidate.frame.minY
      }
      return lhs.candidate.frame.minX < rhs.candidate.frame.minX
    }
    let clamped = min(max(requestedIndex, 1), ranked.count) - 1
    return ranked[clamped].originalIndex
  }

  /// `input focus`: focus the `index`-th (1-based) editable text input of the
  /// focused window using `EditableTextClassifier`, prioritizing window content
  /// over nav chrome, and falling back to a primary-click point when an app
  /// (e.g. Chromium/Electron) ignores `kAXFocusedAttribute = true`.
  static func focusTextInputResult(
    pid: pid_t, index: Int, maxNodes: Int = 2500
  ) -> FocusTextInputResult {
    let app = AXApp.make(pid: pid, messagingTimeout: focusedTextMessagingTimeout)
    guard
      let window = elementAttribute(app, kAXFocusedWindowAttribute as String)
        ?? elementAttribute(app, kAXMainWindowAttribute as String)
    else { return .notFound }
    let windowFrame = frame(of: window)
    let beforeFocused = elementAttribute(app, kAXFocusedUIElementAttribute as String)
    let attrs: CFArray =
      [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        "AXEditable",
        kAXRoleDescriptionAttribute,
        kAXEnabledAttribute,
        kAXHiddenAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXChildrenAttribute,
      ] as CFArray

    struct WalkNode {
      let element: AXUIElement
      let inNavChrome: Bool
      let insideEditable: Bool
    }

    var queue = [WalkNode(element: window, inNavChrome: false, insideEditable: false)]
    var cursor = 0
    var elements: [AXUIElement] = []
    var candidates: [FocusableTextInputCandidate] = []

    while cursor < queue.count, cursor < maxNodes {
      let node = queue[cursor]
      cursor += 1
      AXUIElementSetMessagingTimeout(node.element, focusedTextMessagingTimeout)
      var raw: CFArray?
      guard
        AXUIElementCopyMultipleAttributeValues(
          node.element, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
        let values = raw as? [Any], values.count == 9
      else { continue }

      let role = values[0] as? String
      let subrole = values[1] as? String
      let editable = values[2] as? Bool
      let roleDescription = values[3] as? String
      let enabled = (values[4] as? Bool) ?? true
      let hidden = (values[5] as? Bool) ?? false
      guard !hidden else { continue }

      let nodeInNavChrome =
        node.inNavChrome || (role.map { navChromeRoles.contains($0) } ?? false)

      var isAdmittedInput = false
      if enabled, !node.insideEditable {
        let mayBeInput =
          EditableTextClassifier.isTextInput(
            role: role, subrole: subrole, editable: editable, roleDescription: roleDescription)
          || EditableTextClassifier.needsSettabilityCheck(
            role: role, subrole: subrole, editable: editable, roleDescription: roleDescription)
        if mayBeInput,
          let rect = frameFromPositionAndSize(values[6] as CFTypeRef, values[7] as CFTypeRef)
            ?? frame(of: node.element),
          rect.width >= 10, rect.height >= 8
        {
          var valueSettable: Bool?
          var selectedTextRangeSettable: Bool?
          if EditableTextClassifier.needsSettabilityCheck(
            role: role, subrole: subrole, editable: editable, roleDescription: roleDescription)
          {
            valueSettable = isAttributeSettable(node.element, kAXValueAttribute as String)
            if valueSettable != true {
              selectedTextRangeSettable = isAttributeSettable(
                node.element, kAXSelectedTextRangeAttribute as String)
            }
          }
          if EditableTextClassifier.isTextInput(
            role: role,
            subrole: subrole,
            editable: editable,
            valueSettable: valueSettable,
            selectedTextRangeSettable: selectedTextRangeSettable,
            roleDescription: roleDescription)
          {
            isAdmittedInput = true
            elements.append(node.element)
            candidates.append(
              FocusableTextInputCandidate(
                role: role,
                subrole: subrole,
                editable: editable,
                valueSettable: valueSettable,
                selectedTextRangeSettable: selectedTextRangeSettable,
                roleDescription: roleDescription,
                frame: rect,
                enabled: enabled,
                hidden: hidden,
                inNavChrome: nodeInNavChrome))
          }
        }
      }

      if let children = values[8] as? [AXUIElement], !children.isEmpty {
        let childInsideEditable = node.insideEditable || isAdmittedInput
        for child in children {
          queue.append(
            WalkNode(
              element: child, inNavChrome: nodeInNavChrome, insideEditable: childInsideEditable))
        }
      }
    }

    guard
      let chosenIndex = selectFocusTextInputIndex(
        from: candidates, windowFrame: windowFrame, requestedIndex: index)
    else { return .notFound }

    let targetElement = elements[chosenIndex]
    let targetFrame = candidates[chosenIndex].frame
    let setResult = AXUIElementSetAttributeValue(
      targetElement, kAXFocusedAttribute as CFString, kCFBooleanTrue)

    if setResult == .success,
      let afterFocused = elementAttribute(app, kAXFocusedUIElementAttribute as String)
    {
      let movedToTarget = CFEqual(afterFocused, targetElement)
      let movedToNewEditable =
        (beforeFocused.map { !CFEqual(afterFocused, $0) } ?? true)
        && isEditableElement(afterFocused, maxDepth: 4)
      if movedToTarget || movedToNewEditable {
        return .focused
      }
    }

    // Fallback for Chromium/Electron/WebKit editors that ignore `AXFocused`:
    // click the visible interior center of the target input.
    let visibleAX: CGRect
    if let windowFrame, !windowFrame.isNull, !windowFrame.isEmpty {
      let clipped = targetFrame.intersection(windowFrame)
      visibleAX = !clipped.isNull && !clipped.isEmpty ? clipped : targetFrame
    } else {
      visibleAX = targetFrame
    }
    let nsRect = ScreenRect<AXSpace>(visibleAX)
      .toNS(primaryHeight: ScreenSpace.primaryHeight)
      .cgRect
    return .needsClick(CGPoint(x: nsRect.midX, y: nsRect.midY))
  }

  /// Legacy boolean convenience for callers that only need success/failure.
  static func focusTextInput(pid: pid_t, index: Int, maxNodes: Int = 2500) -> Bool {
    focusTextInputResult(pid: pid, index: index, maxNodes: maxNodes) != .notFound
  }

  private static func frameFromPositionAndSize(_ posRaw: CFTypeRef, _ sizeRaw: CFTypeRef) -> CGRect?
  {
    guard CFGetTypeID(posRaw) == AXValueGetTypeID(),
      CFGetTypeID(sizeRaw) == AXValueGetTypeID()
    else { return nil }
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(posRaw as! AXValue, .cgPoint, &origin),
      AXValueGetValue(sizeRaw as! AXValue, .cgSize, &size),
      origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite
    else { return nil }
    return CGRect(origin: origin, size: size)
  }

  private static func frame(of element: AXUIElement) -> CGRect? {
    var raw: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, "AXFrame" as CFString, &raw) == .success,
      let value = raw,
      CFGetTypeID(value) == AXValueGetTypeID()
    else { return nil }
    var rect = CGRect.zero
    guard AXValueGetValue((value as! AXValue), .cgRect, &rect) else { return nil }
    return rect
  }

  private static let navChromeRoles: Set<String> = [
    "AXToolbar", "AXMenuBar", "AXTabGroup",
  ]

  /// Retained scroll areas, ARIA landmark regions, `AXSplitGroup` panes, and
  /// scrollable `AXGroup`s (`>= 150×150 pt`) in BFS order, deduplicated by
  /// overlapping frame (`IoU >= 0.85`).
  static func scrollAreaTargets(
    pid: pid_t, screenH: CGFloat, bundleIdentifier: String,
    visibleRegions: [CGRect]? = nil, maxNodes: Int = 2000
  ) -> [JumpTarget] {
    let app = AXApp.make(pid: pid)
    guard
      let window = elementAttribute(app, kAXFocusedWindowAttribute as String)
        ?? elementAttribute(app, kAXMainWindowAttribute as String)
    else { return [] }
    let attrs: CFArray =
      [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXHiddenAttribute,
        kAXVerticalScrollBarAttribute,
        kAXHorizontalScrollBarAttribute,
        kAXChildrenAttribute,
      ] as CFArray

    struct WalkNode {
      let element: AXUIElement
      let parentRole: String?
    }

    var queue = [WalkNode(element: window, parentRole: nil)]
    var cursor = 0
    var targets: [JumpTarget] = []
    while cursor < queue.count, cursor < maxNodes {
      let node = queue[cursor]
      cursor += 1
      var raw: CFArray?
      guard
        AXUIElementCopyMultipleAttributeValues(
          node.element, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
        let values = raw as? [Any], values.count == 6
      else { continue }
      if (values[2] as? Bool) == true { continue }

      let nodeRole = values[0] as? String
      let nodeSubrole = values[1] as? String
      let children = values[5] as? [AXUIElement] ?? []
      let hasDirectScrollBar =
        CFGetTypeID(values[3] as CFTypeRef) == AXUIElementGetTypeID()
        || CFGetTypeID(values[4] as CFTypeRef) == AXUIElementGetTypeID()
      let isScrollArea = nodeRole == (kAXScrollAreaRole as String)
      let isLandmark = nodeSubrole.map { ariaLandmarkSubroles.contains($0) } ?? false
      let isSplitPane =
        node.parentRole == (kAXSplitGroupRole as String) && nodeRole != "AXSplitter"
      let isScrollableGroup =
        nodeRole == (kAXGroupRole as String)
        && (hasDirectScrollBar
          || children.contains { role(of: $0) == (kAXScrollBarRole as String) })

      if isScrollArea || isLandmark || isSplitPane || isScrollableGroup,
        let captured = AccessibilityProvider.captureTarget(
          element: node.element, id: "scroll_area_\(targets.count)", pid: pid, screenH: screenH,
          providerID: "scroll_target", bundleIdentifier: bundleIdentifier,
          allowsInteractiveDescendants: true)
      {
        let target: JumpTarget?
        if let visibleRegions {
          target = TargetFinalizer.clipToVisibleRegions(captured, in: visibleRegions)
        } else {
          target = captured
        }
        if let target,
          isScrollablePaneCandidate(
            ScrollPaneCandidate(
              role: nodeRole,
              subrole: nodeSubrole,
              parentRole: node.parentRole,
              hasScrollBar: isScrollableGroup,
              frame: target.effectiveVisibleFrame,
              hidden: false))
        {
          targets.append(target)
        }
      }
      for child in children {
        queue.append(WalkNode(element: child, parentRole: nodeRole))
      }
    }
    let kept = deduplicateFrames(targets.map(\.effectiveVisibleFrame))
    return kept.map { targets[$0] }
  }
}

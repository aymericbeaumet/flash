import AppKit
import ApplicationServices
import FlashCore

/// Immutable Accessibility element handle compared by `CFEqual` across
/// pre-click and post-click focus probes on serial AX queues.
struct AXElementToken: @unchecked Sendable, Equatable {
  let element: AXUIElement

  var elementID: Int { Int(bitPattern: CFHash(element)) }

  static func == (lhs: Self, rhs: Self) -> Bool {
    CFEqual(lhs.element, rhs.element)
  }
}

/// Outcome of hit-testing a point in an external app window for automatic
/// INSERT entry.
struct AXHitTestResult: Equatable, Sendable {
  var role: String?
  var isEditable: Bool

  /// Links stay in NORMAL even if navigating opens a page with an autofocused
  /// search field.
  var isLink: Bool {
    role == "AXLink" || role == JumpTarget.terminalLinkRole || role == JumpTarget.ocrLinkRole
  }
}

extension NormalModeDispatcher {
  nonisolated(unsafe) private static let editableWalkAttributeNames: CFArray =
    [
      kAXRoleAttribute,
      kAXSubroleAttribute,
      "AXEditable",
      kAXRoleDescriptionAttribute,
      kAXParentAttribute,
    ] as CFArray

  /// The focused Accessibility element of `pid`, bounded by `messagingTimeout`.
  /// Blocking AX IPC: run off the main thread.
  static func focusedElementToken(
    pid: pid_t,
    messagingTimeout: Float = focusedTextMessagingTimeout
  ) -> AXElementToken? {
    let app = AXApp.make(pid: pid, messagingTimeout: messagingTimeout)
    guard let element = elementAttribute(app, kAXFocusedUIElementAttribute as String) else {
      return nil
    }
    AXUIElementSetMessagingTimeout(element, messagingTimeout)
    return AXElementToken(element: element)
  }

  /// Whether `element` or an ancestor within `maxDepth` hops up
  /// `kAXParentAttribute` is an editable text input (`EditableTextClassifier`).
  /// Rich-text editors (Notes, Slack, Claude, Linear, Notion, Gmail) commonly
  /// hit-test a child `AXStaticText` or `AXGroup` text run inside an editable
  /// container; walking up to 4 ancestors catches them while stopping at
  /// `AXWindow` / `AXApplication` / `AXScrollArea` / `AXWebArea` boundaries.
  /// Blocking AX IPC: run off the main thread.
  static func isEditableElement(
    _ element: AXUIElement,
    maxDepth: Int = 4,
    messagingTimeout: Float = focusedTextMessagingTimeout
  ) -> Bool {
    inspectEditableElement(element, maxDepth: maxDepth, messagingTimeout: messagingTimeout)
      .isEditable
  }

  /// Hit-test `nsPoint` (NSScreen coordinates) in `pid` and classify whether
  /// the element (or an ancestor within `maxDepth`) is an editable text input.
  /// Blocking AX IPC: run off the main thread.
  static func hitTestEditable(
    at nsPoint: CGPoint,
    pid: pid_t,
    maxDepth: Int = 4,
    messagingTimeout: Float = focusedTextMessagingTimeout
  ) -> AXHitTestResult {
    let axPoint = ScreenPoint<NSSpace>(nsPoint)
      .toAX(primaryHeight: ScreenSpace.primaryHeight)
      .cgPoint
    let app = AXApp.make(pid: pid, messagingTimeout: messagingTimeout)
    var hit: AXUIElement?
    guard
      AXUIElementCopyElementAtPosition(app, Float(axPoint.x), Float(axPoint.y), &hit) == .success,
      let hit
    else {
      return AXHitTestResult(role: nil, isEditable: false)
    }
    return inspectEditableElement(hit, maxDepth: maxDepth, messagingTimeout: messagingTimeout)
  }

  /// Convenience predicate for coordinate hit-testing (`F`, `s`, `mouse pointer`,
  /// `mouse repeat`, physical clicks).
  static func isEditableAtPoint(
    _ nsPoint: CGPoint,
    pid: pid_t,
    maxDepth: Int = 4,
    messagingTimeout: Float = focusedTextMessagingTimeout
  ) -> Bool {
    hitTestEditable(at: nsPoint, pid: pid, maxDepth: maxDepth, messagingTimeout: messagingTimeout)
      .isEditable
  }

  static func isAttributeSettable(_ element: AXUIElement, _ attribute: String) -> Bool? {
    var settable: DarwinBoolean = false
    guard AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success
    else { return nil }
    return settable.boolValue
  }

  private static func inspectEditableElement(
    _ element: AXUIElement,
    maxDepth: Int,
    messagingTimeout: Float
  ) -> AXHitTestResult {
    var hitRole: String?
    var current: AXUIElement? = element
    let limit = max(0, maxDepth)
    for depth in 0...limit {
      guard let node = current else { break }
      AXUIElementSetMessagingTimeout(node, messagingTimeout)
      var raw: CFArray?
      guard
        AXUIElementCopyMultipleAttributeValues(
          node, editableWalkAttributeNames, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
          == .success,
        let values = raw as? [Any], values.count == 5
      else { break }

      let role = values[0] as? String
      if depth == 0 { hitRole = role }
      let subrole = values[1] as? String
      let editable = values[2] as? Bool
      let roleDescription = values[3] as? String

      var valueSettable: Bool?
      var selectedTextRangeSettable: Bool?
      if EditableTextClassifier.needsSettabilityCheck(
        role: role, subrole: subrole, editable: editable, roleDescription: roleDescription)
      {
        valueSettable = isAttributeSettable(node, kAXValueAttribute as String)
        if valueSettable != true {
          selectedTextRangeSettable = isAttributeSettable(
            node, kAXSelectedTextRangeAttribute as String)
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
        return AXHitTestResult(role: hitRole, isEditable: true)
      }

      if EditableTextClassifier.shouldStopAncestorWalk(afterRole: role) {
        break
      }

      if let parentValue = values[4] as CFTypeRef?,
        CFGetTypeID(parentValue) == AXUIElementGetTypeID()
      {
        current = (parentValue as! AXUIElement)
      } else {
        current = nil
      }
    }
    return AXHitTestResult(role: hitRole, isEditable: false)
  }
}

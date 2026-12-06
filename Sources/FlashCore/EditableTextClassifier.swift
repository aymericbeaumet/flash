import Foundation

/// Single unified classifier for whether an Accessibility element represents an
/// editable text-input surface. Shared across hint target discovery
/// (`FlashProviders`), target metadata (`JumpTarget`), focused-text cursor
/// motions (`FocusedText`), `input focus` (`gi`), and smart automatic INSERT
/// mode entry.
public enum EditableTextClassifier: Sendable {
  /// Standard Accessibility roles for text-input controls.
  public static let textInputRoles: Set<String> = [
    "AXTextField",
    "AXSearchField",
    "AXTextArea",
    "AXComboBox",
    "AXSecureTextField",
  ]

  /// Accessibility subroles that identify a text input regardless of the
  /// element's primary role (for example WhatsApp's `AXStaticText` search field,
  /// Finder's collapsed toolbar `AXButton` search trigger, and secure fields).
  public static let textInputSubroles: Set<String> = [
    "AXSearchField",
    "AXSecureTextField",
  ]

  /// Container/text roles that may host an editable surface when paired with
  /// `AXEditable = true` or settable value/selection plus an input-like role
  /// description (rich-text editors, web/Electron composers).
  public static let editableContainerRoles: Set<String> = [
    "AXGroup",
    "AXWebArea",
    "AXStaticText",
  ]

  /// Lowercased substrings in `AXRoleDescription` that indicate an editable
  /// surface on an `AXGroup`, `AXWebArea`, or `AXStaticText` when value or
  /// selected-text-range is settable.
  public static let editableRoleDescriptionHints: [String] = [
    "text",
    "edit",
    "search",
    "input",
    "combo",
    "prompt",
    "message",
    "editor",
  ]

  /// Ancestor roles past which an upward editability walk never climbs.
  /// Checked *after* classifying the node itself so an editable `AXWebArea`
  /// still matches before stopping.
  public static let ancestorStopRoles: Set<String> = [
    "AXWindow",
    "AXApplication",
    "AXScrollArea",
    "AXWebArea",
  ]

  /// Attributes read from a single Accessibility node during editability
  /// classification or ancestor walking.
  public struct NodeAttributes: Equatable, Sendable {
    public var role: String?
    public var subrole: String?
    public var editable: Bool?
    public var valueSettable: Bool?
    public var selectedTextRangeSettable: Bool?
    public var roleDescription: String?

    public init(
      role: String? = nil,
      subrole: String? = nil,
      editable: Bool? = nil,
      valueSettable: Bool? = nil,
      selectedTextRangeSettable: Bool? = nil,
      roleDescription: String? = nil
    ) {
      self.role = role
      self.subrole = subrole
      self.editable = editable
      self.valueSettable = valueSettable
      self.selectedTextRangeSettable = selectedTextRangeSettable
      self.roleDescription = roleDescription
    }
  }

  /// True when the element is a password / secure text field by role or
  /// subrole. Secure fields never expose value settability reliably and are
  /// always editable text inputs.
  public static func isSecure(role: String?, subrole: String?) -> Bool {
    role == "AXSecureTextField" || subrole == "AXSecureTextField"
  }

  /// Static role/subrole classification for hint targets where settability is
  /// not queried per element during tree walks.
  public static func isTextInput(role: String?, subrole: String?) -> Bool {
    isTextInput(
      role: role,
      subrole: subrole,
      editable: nil,
      valueSettable: nil,
      selectedTextRangeSettable: nil,
      roleDescription: nil)
  }

  /// Full classification using all available Accessibility attributes.
  ///
  /// 1. `subrole` in `{"AXSearchField", "AXSecureTextField"}` -> `true`.
  /// 2. `editable == true` (`AXEditable`, covering web/Electron `contenteditable`
  ///    editors such as Slack, Claude, Linear, Notion, Gmail, ProseMirror,
  ///    Lexical, TipTap, Monaco, CodeMirror) -> `true`.
  /// 3. `role` in `{"AXTextField", "AXSearchField", "AXTextArea", "AXComboBox",
  ///    "AXSecureTextField"}` -> `true` unless read-only (`valueSettable == false`
  ///    with neither `editable == true` nor `selectedTextRangeSettable == true`,
  ///    and not secure).
  /// 4. `role` in `{"AXGroup", "AXWebArea", "AXStaticText"}` with an input-like
  ///    `roleDescription` and either `valueSettable == true` or
  ///    `selectedTextRangeSettable == true` (rejecting plain selectable documents
  ///    and plain macOS `AXStaticText` labels whose description is bare `"text"`
  ///    without a settable value).
  public static func isTextInput(
    role: String?,
    subrole: String?,
    editable: Bool? = nil,
    valueSettable: Bool? = nil,
    selectedTextRangeSettable: Bool? = nil,
    roleDescription: String? = nil
  ) -> Bool {
    if let subrole, textInputSubroles.contains(subrole) {
      return true
    }
    if editable == true {
      return true
    }
    if let role, textInputRoles.contains(role) {
      if role == "AXSecureTextField" { return true }
      if valueSettable == false, selectedTextRangeSettable != true {
        return false
      }
      if editable == false, valueSettable != true, selectedTextRangeSettable != true {
        return false
      }
      return true
    }
    if let role, editableContainerRoles.contains(role),
      valueSettable == true || selectedTextRangeSettable == true,
      hasEditableRoleDescription(roleDescription, role: role, valueSettable: valueSettable)
    {
      return true
    }
    return false
  }

  public static func isTextInput(_ attributes: NodeAttributes) -> Bool {
    isTextInput(
      role: attributes.role,
      subrole: attributes.subrole,
      editable: attributes.editable,
      valueSettable: attributes.valueSettable,
      selectedTextRangeSettable: attributes.selectedTextRangeSettable,
      roleDescription: attributes.roleDescription)
  }

  /// Whether `roleDescription` identifies an editable text surface rather than
  /// a plain document or static label.
  public static func hasEditableRoleDescription(
    _ roleDescription: String?,
    role: String? = nil,
    valueSettable: Bool? = nil
  ) -> Bool {
    guard
      let trimmed = roleDescription?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased(),
      !trimmed.isEmpty
    else { return false }
    // AppKit and WebKit report bare "text" for plain read-only AXStaticText
    // runs (including selectable labels and paragraphs). Require either a
    // settable value or a more specific input description there.
    if role == "AXStaticText", trimmed == "text", valueSettable != true {
      return false
    }
    return editableRoleDescriptionHints.contains { trimmed.contains($0) }
  }

  /// Whether a node's role and attributes require querying `AXValue` /
  /// `AXSelectedTextRange` settability before deciding editability.
  public static func needsSettabilityCheck(
    role: String?,
    subrole: String?,
    editable: Bool?,
    roleDescription: String?
  ) -> Bool {
    if let subrole, textInputSubroles.contains(subrole) { return false }
    if editable == true { return false }
    guard let role else { return false }
    if role == "AXSecureTextField" { return false }
    if textInputRoles.contains(role) { return true }
    if editableContainerRoles.contains(role),
      hasEditableRoleDescription(roleDescription, role: role, valueSettable: true)
    {
      return true
    }
    return false
  }

  /// Whether an ancestor walk should stop *after* evaluating a node with `role`.
  public static func shouldStopAncestorWalk(afterRole role: String?) -> Bool {
    role.map(ancestorStopRoles.contains) ?? false
  }

  /// Pure ancestor-walk evaluator: inspects a hit-tested element and up to
  /// `maxDepth` ancestors (`nodes[0]` is the element, `nodes[1]` its parent,
  /// etc.), stopping once an ancestor matches or an `ancestorStopRoles`
  /// boundary is crossed.
  public static func isEditableInAncestorChain(
    _ nodes: [NodeAttributes],
    maxDepth: Int = 4
  ) -> Bool {
    let limit = min(nodes.count, max(0, maxDepth) + 1)
    for index in 0..<limit {
      let node = nodes[index]
      if isTextInput(node) { return true }
      if shouldStopAncestorWalk(afterRole: node.role) { return false }
    }
    return false
  }
}

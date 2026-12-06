import Foundation

/// Where Tab and Shift-Tab take a session whose labels are up: the same
/// click on the mouse grid, or the same click cycling target scope
/// (`app → screen → system → app`). Backspace with nothing left to undo
/// returns to the surface the session came from.
enum HintSurfaceSwitch: Equatable {
  /// Tab: the grid, on the display of the same window.
  case grid
  /// Shift-Tab: cycle target scope `app → screen → system → app`.
  case scope
}

enum HintSurfaceSwitching {
  /// The activation `kind` leads to from `current`, or nil when that surface
  /// has no equivalent of the session's shape. The grid has no search session,
  /// so it becomes the click it carries; screen and system scopes are
  /// click-only, matching `mouse target --scope=screen|system`.
  static func request(
    from current: HintActivationRequest, kind: HintSurfaceSwitch
  ) -> HintActivationRequest? {
    switch (kind, current) {
    case (.grid, .target(.copyURL, _)), (.grid, .target(.copyText, _)),
      (.grid, .targetOCR(.copyURL, _)), (.grid, .targetOCR(.copyText, _)):
      // The grid has no targets, so no URL or text to copy.
      return nil
    case (.grid, .target(let command, let context)), (.grid, .targetOCR(let command, let context)),
      (.grid, .text(let command, let context)):
      return .grid(MouseGridRequest(command.asClick), context)
    case (.grid, .screen(let command)), (.grid, .system(let command)):
      return .grid(MouseGridRequest(command.asClick), nil)
    case (.scope, .target(let command, _)), (.scope, .targetOCR(let command, _)):
      guard case .click = command else { return nil }
      return .screen(command)
    case (.scope, .screen(let command)):
      guard case .click = command else { return nil }
      return .system(command)
    case (.scope, .system(let command)):
      guard case .click = command else { return nil }
      return .target(command, nil)
    case (.grid, _), (.scope, _):
      return nil
    }
  }
}

/// The coordinator side of a surface switch. Declared apart from
/// `OverlayCoordinator` so the panel's key route reaches it through a cast.
protocol OverlaySurfaceSwitching: AnyObject {
  /// Tab / Shift-Tab on the label route.
  func overlayDidSwitchSurface(_ kind: HintSurfaceSwitch)
  /// Backspace with nothing left to undo: back to the surface the session
  /// came from. False when it came from nowhere.
  @discardableResult
  func overlayDidReturnToOrigin() -> Bool
}

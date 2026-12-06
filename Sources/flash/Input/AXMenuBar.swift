import AppKit
import ApplicationServices
import FlashCore
import FlashProviders

/// An app's menu bar as Accessibility exposes it: the `AXMenuBar` element
/// and the bar items under it. Shared by the menu-item bindings, the
/// `mouse menubar` hints and the plugin broker's menu-bar snapshot.
enum AXMenuBar {
  /// The app's `AXMenuBar`, nil when it has none or does not answer.
  static func element(of app: AXUIElement) -> AXUIElement? {
    AXAttribute.element(app, kAXMenuBarAttribute as String)
  }

  /// The app's `AXExtrasMenuBar` (status-bar extras), nil when it has none.
  static func extrasElement(of app: AXUIElement) -> AXUIElement? {
    AXAttribute.element(app, kAXExtrasMenuBarAttribute as String)
  }

  /// Status-bar extra menu bars exposed by `app` plus macOS's Control Center
  /// and SystemUIServer (Wi-Fi, Battery, Sound, Clock, status-bar extras).
  static func systemExtrasElements(for app: AXUIElement) -> [AXUIElement] {
    var bars: [AXUIElement] = []
    if let own = extrasElement(of: app) { bars.append(own) }
    for bundleID in [
      "com.apple.controlcenter",
      "com.apple.systemuiserver",
    ] {
      guard
        let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
          .first(where: { !$0.isTerminated })?.processIdentifier
      else { continue }
      let extrasApp = AXApp.make(pid: pid)
      if let bar = extrasElement(of: extrasApp) {
        bars.append(bar)
      }
    }
    return bars
  }

  /// The app's menu-bar titles in bar order, the Apple menu first: the
  /// children of its `AXMenuBar`.
  static func items(of app: AXUIElement) -> [AXUIElement] {
    element(of: app).map(AXAttribute.children) ?? []
  }
}

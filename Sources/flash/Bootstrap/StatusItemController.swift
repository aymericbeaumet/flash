import AppKit
import FlashProviders

/// What the About window's update line shows after a check or an install.
struct AboutUpdateStatus: Equatable {
  var message: String
  /// The release the button installs next, when there is one.
  var installVersion: String?
}

/// The About window's update button, wired by `AppDelegate` to the same
/// check and install the `updates` commands run.
struct AboutUpdateActions {
  var check: (@escaping (AboutUpdateStatus) -> Void) -> Void
  var install: (@escaping (AboutUpdateStatus) -> Void) -> Void
}

/// Pure snapshot driving the native macOS menu-bar icon and dynamic context menu.
struct StatusItemState: Equatable {
  enum HealthIssue: Equatable {
    case accessibilityRequired
    case configDiagnostics(count: Int)
    case failedPlugins(count: Int)

    var menuTitle: String {
      switch self {
      case .accessibilityRequired:
        return "Grant Accessibility Permission…"
      case .configDiagnostics(let count):
        return count == 1
          ? "1 Config Problem — Open Configuration…"
          : "\(count) Config Problems — Open Configuration…"
      case .failedPlugins(let count):
        return count == 1
          ? "1 Plugin Failed — Open Inspector…"
          : "\(count) Plugins Failed — Open Inspector…"
      }
    }

    var headerNote: String {
      switch self {
      case .accessibilityRequired: return "Accessibility Needed"
      case .configDiagnostics(let count):
        return count == 1 ? "1 Config Error" : "\(count) Config Errors"
      case .failedPlugins(let count):
        return count == 1 ? "1 Plugin Failed" : "\(count) Plugins Failed"
      }
    }

    var symbolName: String {
      switch self {
      case .accessibilityRequired: return "hand.raised"
      case .configDiagnostics, .failedPlugins: return "exclamationmark.triangle"
      }
    }
  }

  var mode: Mode = .normal
  var modeLabel: String = "NORMAL"
  var advancedModeEnabled: Bool = true
  var dictationEnabled: Bool = false
  var dictationState: DictationState = .idle
  var statusBarVisible: Bool = false
  var accessibilityGranted: Bool = true
  var configDiagnosticCount: Int = 0
  var failedPluginCount: Int = 0
  var availableUpdateVersion: String? = nil

  var isDictating: Bool {
    dictationState != .idle
  }

  /// Highest-priority actionable health warning, if any.
  var primaryHealthIssue: HealthIssue? {
    if !accessibilityGranted { return .accessibilityRequired }
    if configDiagnosticCount > 0 { return .configDiagnostics(count: configDiagnosticCount) }
    if failedPluginCount > 0 { return .failedPlugins(count: failedPluginCount) }
    return nil
  }

  var symbolName: String {
    if primaryHealthIssue != nil { return "bolt.trianglebadge.exclamationmark" }
    if isDictating { return "waveform" }
    switch mode {
    case .insert, .disabled: return "bolt"
    case .normal, .command, .terminal, .hold, .hyper, .layer, .visual: return "bolt.fill"
    }
  }

  var fallbackSymbolName: String {
    if primaryHealthIssue != nil { return "bolt.slash" }
    return "bolt.fill"
  }

  var statusSummary: String {
    let primary: String = {
      switch dictationState {
      case .recording: return "Dictating"
      case .transcribing, .enhancing: return "Transcribing…"
      case .idle:
        if !advancedModeEnabled { return "Ready" }
        let trimmed = modeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "NORMAL" : trimmed
      }
    }()
    if let issue = primaryHealthIssue {
      return "Flash · \(primary) (\(issue.headerNote))"
    }
    return "Flash · \(primary)"
  }

  var toolTip: String {
    statusSummary
  }
}

/// Action hooks invoked by the menu-bar context menu; wired by `AppDelegate`.
struct StatusItemActions {
  var enterNormalMode: () -> Void = {}
  var enterInsertMode: () -> Void = {}
  var openFlashlight: () -> Void = {}
  var toggleDictation: () -> Void = {}
  var toggleStatusBar: () -> Void = {}
  var openConfiguration: () -> Void = { AppDelegate.openConfigurationFile() }
  var reloadConfiguration: () -> Void = {}
  var openHelp: () -> Void = {}
  var openPluginsInspector: () -> Void = {}
  var runDoctor: () -> Void = {}
  var openAccessibilitySettings: () -> Void = {}
  var checkForUpdates: () -> Void = {}
  var restartFlash: () -> Void = {}
  var quit: () -> Void = { MainActor.assumeIsolated { NSApp.terminate(nil) } }
}

/// The one sanctioned NSStatusItem: a state-aware monochrome menu-bar icon with
/// a dynamic, zero-polling context menu (`NSMenuDelegate.menuNeedsUpdate`).
/// `[app] menu_bar_icon = false` removes it; everything Flash does stays
/// reachable through the CLI and mappings without it. This is deliberately NOT
/// a preferences surface — configuration lives in the TOML file.
/// All entry points run on the main thread — AppKit's status bar APIs require it.
final class StatusItemController: NSObject, NSMenuDelegate {
  private var statusItem: NSStatusItem?
  private var lastRenderedSymbolName: String?
  private var lastRenderedToolTip: String?
  var aboutVisibilityDidChange: ((Bool) -> Void)?
  /// The About window became or stopped being the key window.
  var aboutKeyDidChange: (() -> Void)?
  var updateActions: AboutUpdateActions?
  /// Supplies the live snapshot for the icon and menu. Pass `true` when the
  /// menu is opening so slow checks (like TCC accessibility) run only on click.
  var stateProvider: ((_ refreshPermissions: Bool) -> StatusItemState)?
  var actions = StatusItemActions()
  private var updateButton: NSButton?
  private var updateLabel: NSTextField?
  private var aboutInstallVersion: String?

  func apply(enabled: Bool) {
    if enabled {
      if statusItem == nil {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item
        lastRenderedSymbolName = nil
        lastRenderedToolTip = nil
      }
      refreshIcon()
    } else if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
      lastRenderedSymbolName = nil
      lastRenderedToolTip = nil
    }
  }

  /// Event-driven icon & tooltip refresh (zero polling). Safe to call on mode,
  /// dictation, config, and plugin state changes; skips AppKit mutations when
  /// the symbol and tooltip are unchanged.
  func refreshIcon() {
    guard let button = statusItem?.button else { return }
    let state = resolvedState(refreshPermissions: false)
    applyVisuals(for: state, to: button)
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    let state = resolvedState(refreshPermissions: true)
    if let button = statusItem?.button {
      applyVisuals(for: state, to: button)
    }
    populate(menu: menu, for: state)
  }

  private func resolvedState(refreshPermissions: Bool) -> StatusItemState {
    var state = stateProvider?(refreshPermissions) ?? StatusItemState()
    if state.availableUpdateVersion == nil {
      state.availableUpdateVersion = aboutInstallVersion
    }
    return state
  }

  private func applyVisuals(for state: StatusItemState, to button: NSStatusBarButton) {
    if lastRenderedSymbolName != state.symbolName {
      lastRenderedSymbolName = state.symbolName
      button.image = Self.iconImage(for: state)
      button.imagePosition = .imageOnly
    }
    if lastRenderedToolTip != state.toolTip {
      lastRenderedToolTip = state.toolTip
      button.toolTip = state.toolTip
    }
  }

  static func iconImage(for state: StatusItemState) -> NSImage? {
    let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
    let base =
      NSImage(systemSymbolName: state.symbolName, accessibilityDescription: state.statusSummary)
      ?? NSImage(
        systemSymbolName: state.fallbackSymbolName, accessibilityDescription: state.statusSummary)
    let image = base?.withSymbolConfiguration(config) ?? base
    image?.isTemplate = true
    return image
  }

  /// Pure menu builder used by `menuNeedsUpdate(_:)` and unit tests.
  func buildMenuItems(for state: StatusItemState) -> [NSMenuItem] {
    var items: [NSMenuItem] = []

    // Section 1 — Live status header (+ conditional health attention action)
    let header = NSMenuItem(title: state.statusSummary, action: nil, keyEquivalent: "")
    header.isEnabled = false
    items.append(header)

    if let issue = state.primaryHealthIssue {
      let action: Selector = {
        switch issue {
        case .accessibilityRequired: return #selector(openAccessibilitySettings)
        case .configDiagnostics: return #selector(openConfiguration)
        case .failedPlugins: return #selector(openPluginsInspector)
        }
      }()
      items.append(makeActionItem(title: issue.menuTitle, symbol: issue.symbolName, action: action))
    }

    items.append(.separator())

    // Section 2 — Mode & Quick Actions
    if state.advancedModeEnabled {
      let normal = makeActionItem(
        title: "Normal Mode", symbol: nil, action: #selector(enterNormalMode))
      normal.state = state.mode == .normal ? .on : .off
      items.append(normal)

      let insert = makeActionItem(
        title: "Insert Mode", symbol: nil, action: #selector(enterInsertMode))
      insert.state = state.mode == .insert ? .on : .off
      items.append(insert)

      items.append(.separator())
    }

    items.append(
      makeActionItem(
        title: "Open Flashlight…", symbol: "magnifyingglass", action: #selector(openFlashlight)))

    if state.dictationEnabled || state.isDictating {
      items.append(
        makeActionItem(
          title: state.isDictating ? "Stop Dictation" : "Start Dictation",
          symbol: state.isDictating ? "stop.circle" : "mic",
          action: #selector(toggleDictation)))
    }

    let statusBarItem = makeActionItem(
      title: "Show Status Bar", symbol: nil, action: #selector(toggleStatusBar))
    statusBarItem.state = state.statusBarVisible ? .on : .off
    items.append(statusBarItem)

    items.append(.separator())

    // Section 3 — Configuration & Diagnostics
    items.append(
      makeActionItem(
        title: "Open Configuration…", symbol: "doc.text", action: #selector(openConfiguration)))
    items.append(
      makeActionItem(
        title: "Reload Configuration", symbol: "arrow.clockwise",
        action: #selector(reloadConfiguration)))
    items.append(
      makeActionItem(title: "Help & Inspector…", symbol: "book", action: #selector(openHelp)))
    items.append(
      makeActionItem(title: "Run Doctor", symbol: "stethoscope", action: #selector(runDoctor)))

    items.append(.separator())

    // Section 4 — App Lifecycle
    if updateActions != nil {
      let updateTitle =
        state.availableUpdateVersion.map { "Install Update \($0)…" } ?? "Check for Updates…"
      items.append(
        makeActionItem(
          title: updateTitle, symbol: "arrow.down.circle", action: #selector(checkForUpdates)))
    }
    items.append(makeActionItem(title: "About Flash", symbol: nil, action: #selector(showAbout)))
    items.append(
      makeActionItem(title: "Restart Flash", symbol: nil, action: #selector(restartFlash)))
    items.append(makeActionItem(title: "Quit Flash", symbol: nil, action: #selector(quit)))

    return items
  }

  private func populate(menu: NSMenu, for state: StatusItemState) {
    menu.removeAllItems()
    for item in buildMenuItems(for: state) {
      menu.addItem(item)
    }
  }

  private func makeActionItem(title: String, symbol: String?, action: Selector) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = self
    item.isEnabled = true
    if let symbol,
      let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    {
      image.isTemplate = true
      item.image = image
    }
    return item
  }

  /// Open the About panel and immediately run an update check (or install when
  /// an update is already staged).
  func showAboutAndCheckForUpdates() {
    showAbout()
    updateButtonClicked()
  }

  private var aboutPanel: NSWindow?
  private static let repoURL = URL(string: "https://github.com/aymericbeaumet/flash")!
  /// `[app] hide_from_capture` for the About window, made or not yet.
  var hidesFromCapture = false {
    didSet {
      guard hidesFromCapture != oldValue else { return }
      aboutPanel?.sharingType = CaptureSharing.sharingType(hidden: hidesFromCapture)
    }
  }

  var focusedAboutWindowFrame: CGRect? {
    guard NSApp.isActive, let aboutPanel, aboutPanel.isVisible, aboutPanel.isKeyWindow else {
      return nil
    }
    return aboutPanel.frame
  }

  var visibleAboutWindowFrame: CGRect? {
    guard let aboutPanel, aboutPanel.isVisible else { return nil }
    return aboutPanel.frame
  }

  @objc func showAbout() {
    // A small custom About panel instead of orderFrontStandardAboutPanel:
    // the standard panel's credit links don't reliably open in an
    // LSUIElement app, and a real button through NSWorkspace always does.
    // LSUIElement apps also don't front panels unless activated first.
    //
    // While the About window is open Flash joins the app switcher (policy
    // .regular) so the user can Cmd-Tab back to it; the moment it closes
    // Flash returns to its headless accessory policy. This transient flip
    // is the sanctioned exception to the no-Dock-presence rule.
    aboutVisibilityDidChange?(true)
    presentAboutPanel(aboutWindow())
  }

  /// The one About window, made on first use and kept; never shown here.
  func aboutWindow() -> NSWindow {
    if let panel = aboutPanel { return panel }
    let name =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Flash"
    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    // Display the abbreviated hash; the full one is still in Info.plist for
    // anyone who needs an exact ref.
    let fullCommit =
      Bundle.main.object(forInfoDictionaryKey: "FlashGitCommit") as? String ?? "unknown"
    let commit = fullCommit == "unknown" ? fullCommit : String(fullCommit.prefix(7))

    let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
    icon.setFrameSize(NSSize(width: 64, height: 64))

    let title = NSTextField(labelWithString: name)
    title.font = .boldSystemFont(ofSize: 15)

    let versionLabel = NSTextField(labelWithString: "Version \(version)")
    versionLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    versionLabel.textColor = .secondaryLabelColor

    let commitLabel = NSTextField(labelWithString: commit)
    commitLabel.font = .monospacedSystemFont(
      ofSize: NSFont.smallSystemFontSize, weight: .regular)
    commitLabel.textColor = .secondaryLabelColor
    commitLabel.isSelectable = true
    // No focus ring: selecting the hash (or clicking the link below) should
    // never draw a border around the control.
    commitLabel.focusRingType = .none

    let repoButton = NSButton(
      title: "github.com/aymericbeaumet/flash", target: self, action: #selector(openRepo))
    repoButton.bezelStyle = .inline
    repoButton.focusRingType = .none

    let updateButton = NSButton(
      title: "Check for Updates…", target: self, action: #selector(updateButtonClicked))
    updateButton.bezelStyle = .rounded
    updateButton.isHidden = updateActions == nil
    self.updateButton = updateButton

    let updateLabel = NSTextField(wrappingLabelWithString: "")
    updateLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    updateLabel.textColor = .secondaryLabelColor
    updateLabel.alignment = .center
    updateLabel.preferredMaxLayoutWidth = 280
    updateLabel.isHidden = true
    self.updateLabel = updateLabel

    let stack = NSStackView(views: [
      icon, title, versionLabel, commitLabel, updateButton, updateLabel, repoButton,
    ])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 8
    stack.edgeInsets = NSEdgeInsets(top: 32, left: 56, bottom: 32, right: 56)

    // A real NSWindow, not an NSPanel: panels draw a compact title bar with
    // a left-aligned title and hide on app deactivation — the About window
    // wants a standard, centered title and normal persistence.
    let panel = AboutWindow(
      contentRect: .zero,
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false)
    panel.title = "About"
    panel.sharingType = CaptureSharing.sharingType(hidden: hidesFromCapture)
    panel.contentView = stack
    var contentSize = stack.fittingSize
    contentSize.width = max(contentSize.width, 340)
    panel.setContentSize(contentSize)
    panel.isReleasedWhenClosed = false
    // NSPanel hides itself when the app deactivates by default — clicking
    // anywhere else made the About window vanish. It should stay up until
    // explicitly closed.
    panel.hidesOnDeactivate = false
    NotificationCenter.default.addObserver(
      self, selector: #selector(aboutPanelWillClose(_:)),
      name: NSWindow.willCloseNotification, object: panel)
    NotificationCenter.default.addObserver(
      self, selector: #selector(aboutPanelResignedKey(_:)),
      name: NSWindow.didResignKeyNotification, object: panel)
    NotificationCenter.default.addObserver(
      self, selector: #selector(aboutPanelBecameKey(_:)),
      name: NSWindow.didBecomeKeyNotification, object: panel)
    aboutPanel = panel
    return panel
  }

  private func presentAboutPanel(_ panel: NSWindow) {
    AppActivation.setPolicy(.regular)
    panel.center()
    panel.makeKeyAndOrderFront(nil)
    AppActivation.activate(ignoringOtherApps: true)
    panel.makeKeyAndOrderFront(nil)
    DispatchQueue.main.async { [weak panel] in
      guard let panel, panel.isVisible else { return }
      AppActivation.activate(ignoringOtherApps: true)
      panel.makeKeyAndOrderFront(nil)
    }
  }

  @objc private func aboutPanelResignedKey(_ note: Notification) {
    FlashLog.debug(
      "[about] resigned_key visible=\(aboutPanel?.isVisible ?? false) "
        + "occluded=\(!(aboutPanel?.occlusionState.contains(.visible) ?? true))")
    aboutKeyDidChange?()
  }

  @objc private func aboutPanelBecameKey(_ note: Notification) {
    aboutKeyDidChange?()
  }

  /// Whether the About window is shown and is the key window: then it owns
  /// the keyboard, as any window does. AppKit state only, no IPC.
  var aboutWindowIsKey: Bool {
    guard let panel = aboutPanel else { return false }
    return panel.isVisible && panel.isKeyWindow
  }

  @objc private func aboutPanelWillClose(_ note: Notification) {
    FlashLog.debug("[about] will_close")
    // Leave the app switcher again — Flash is headless outside the About
    // window's lifetime.
    AppActivation.setPolicy(.accessory)
    aboutVisibilityDidChange?(false)
  }

  /// One check, or the install it found, at a time; the line under the
  /// button says what happened.
  @objc private func updateButtonClicked() {
    guard let actions = updateActions, let button = updateButton, let label = updateLabel else {
      return
    }
    let installing = aboutInstallVersion != nil
    button.isEnabled = false
    label.isHidden = false
    label.stringValue = installing ? "Installing…" : "Checking…"
    fitAboutPanel()
    let done: (AboutUpdateStatus) -> Void = { [weak self] status in
      guard let self else { return }
      self.aboutInstallVersion = status.installVersion
      self.updateLabel?.stringValue = status.message
      self.updateLabel?.isHidden = status.message.isEmpty
      self.updateButton?.title =
        status.installVersion.map { "Install \($0)…" } ?? "Check for Updates…"
      self.updateButton?.isEnabled = true
      self.fitAboutPanel()
    }
    if installing { actions.install(done) } else { actions.check(done) }
  }

  private func fitAboutPanel() {
    guard let panel = aboutPanel, let content = panel.contentView else { return }
    var size = content.fittingSize
    size.width = max(size.width, 340)
    panel.setContentSize(size)
  }

  @objc private func openRepo() {
    NSWorkspace.shared.open(
      Self.repoURL, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
  }

  /// The file may have been deleted since launch: `config edit` re-seeds the
  /// starter so the editor opens something to save into.
  @objc private func openConfiguration() {
    actions.openConfiguration()
  }

  @objc private func enterNormalMode() {
    actions.enterNormalMode()
  }

  @objc private func enterInsertMode() {
    actions.enterInsertMode()
  }

  @objc private func openFlashlight() {
    actions.openFlashlight()
  }

  @objc private func toggleDictation() {
    actions.toggleDictation()
  }

  @objc private func toggleStatusBar() {
    actions.toggleStatusBar()
  }

  @objc private func reloadConfiguration() {
    actions.reloadConfiguration()
  }

  @objc private func openHelp() {
    actions.openHelp()
  }

  @objc private func openPluginsInspector() {
    actions.openPluginsInspector()
  }

  @objc private func runDoctor() {
    actions.runDoctor()
  }

  @objc private func openAccessibilitySettings() {
    actions.openAccessibilitySettings()
  }

  @objc private func checkForUpdates() {
    actions.checkForUpdates()
  }

  @objc private func restartFlash() {
    actions.restartFlash()
  }

  @objc private func quit() {
    actions.quit()
  }
}

/// The About window: close-window chords — W or Q under any mix of ⌘/⌃
/// (optionally with ⇧, e.g. ⌘⇧W / ⌘⇧Q) — close JUST this window. Flash
/// itself is a resident app and must never quit from a keystroke that was
/// aimed at a window.
private final class AboutWindow: NSWindow {
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.modifierKeys)
    let closeChord =
      !modifiers.isDisjoint(with: [.command, .control])
      && modifiers.subtracting([.command, .control, .shift]).isEmpty
    let key = event.charactersIgnoringModifiers?.lowercased()
    if closeChord, key == "w" || key == "q" {
      close()
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
}

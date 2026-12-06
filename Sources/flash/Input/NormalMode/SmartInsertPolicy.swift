import CoreGraphics
import FlashCore
import Foundation

/// Pure decision rules for automatic INSERT mode entry on typing-intent actions
/// (primary hint/grid/bigram/pointer/repeat commits, physical clicks, and
/// typing-intent commands). AppKit-free and exhaustively unit-testable.
enum SmartInsertPolicy: Sendable {
  /// Explicit provenance of a committed click so policy does not overload
  /// `target == nil`.
  enum ClickOrigin: Sendable {
    /// `f` (`mouse target`) on a discovered target.
    case hint(JumpTarget)
    /// `s` (`mouse bigram`) on a discovered text span.
    case bigram(JumpTarget)
    /// `F` (`mouse grid`) coordinate commit.
    case grid
    /// `mouse pointer` Return/Space coordinate commit.
    case pointer
    /// `mouse repeat` replayed coordinate commit.
    case repeatClick
  }

  /// Outcome of a committed hint/grid/bigram/pointer/repeat click in NORMAL.
  enum HintCommitAction: Equatable, Sendable {
    /// Enter INSERT immediately (0 ms) with this entry origin.
    case enterImmediately(InsertEntry)
    /// Keep NORMAL for now and run the cancellable post-click focus-change
    /// probe; `hitTestPoint` is true for coordinate commits (`mouse pointer`,
    /// `mouse repeat`) where the clicked element may be an editable input.
    case probeFocusChange(InsertEntry, hitTestPoint: Bool)
    /// Never enter INSERT (non-input `f`/`s` targets, links, terminal links,
    /// modified/secondary/middle clicks, multi chains, system surfaces, Flash
    /// UI, desktop wallpaper).
    case stayNormal
  }

  /// Whether a command triggers automatic INSERT entry once dispatched
  /// successfully from `.normal`.
  enum CommandBehavior: Equatable, Sendable {
    case none
    case immediate
    /// Enter immediately in browsers and declared terminal emulators;
    /// otherwise run a cancellable post-command focus-change probe.
    case browserTerminalOrProbe
  }

  /// Providers that represent macOS / Flash system chrome rather than app
  /// typing surfaces (must match the actual emitted `JumpTarget.providerID`
  /// values).
  static let nonAppSurfaceProviders: Set<String> = [
    "system_dock",
    "system_menubar",
    "system_notifications",
    "screens",
    "statusbar",
  ]

  /// System-chrome bundle identifiers (Dock, Control Center, Notification
  /// Center, SystemUIServer) whose windows stay in NORMAL on direct click.
  static let systemChromeBundleIdentifiers: Set<String> = [
    "com.apple.controlcenter",
    "com.apple.dock",
    "com.apple.notificationcenterui",
    "com.apple.systemuiserver",
  ]

  /// WindowServer layers for the native menu bar (`24`) and status items (`25`).
  static let menuBarWindowLayers: Set<Int> = [24, 25]

  /// WindowServer layers for Dock, Mission Control, Notification Center, and
  /// Control Center (`17...21`).
  static let systemChromeWindowLayers: ClosedRange<Int> = 17...21

  /// Only single unmodified primary clicks can trigger automatic INSERT entry.
  /// `--move`, `--secondary`, `--middle`, `--multi`, `--sticky`, and
  /// modifier-held clicks (Cmd/Shift/Alt/Ctrl) always preserve NORMAL.
  static func isUnmodifiedPrimaryClick(
    action: JumpAction,
    modifiers: ClickModifiers,
    isChain: Bool = false
  ) -> Bool {
    !isChain && action.isPrimaryClick && modifiers.isEmpty
  }

  /// Pure classification of whether the topmost WindowServer entry at a click
  /// point belongs to an external app window eligible for direct INSERT entry
  /// (`F` grid or physical primary left-click).
  ///
  /// Rejects:
  /// - Flash's own interactive windows (`hitsFlashWindow`) or Flash's bundle ID
  /// - Native menu bar band (`pointIsInMenuBar`), revealed native menu bar
  ///   (`statusBarYieldsToNativeMenuBar`), or layer 24/25 windows
  /// - Dock / Mission Control / Notification Center / Control Center
  ///   (`systemChromeBundleIdentifiers` or layers 17–21)
  /// - Bare desktop wallpaper (`topmostLayer == nil` or empty/nil bundle ID)
  static func isDirectInsertExternalAppSurface(
    topmostLayer: Int?,
    bundleIdentifier: String?,
    flashBundleIdentifier: String?,
    hitsFlashWindow: Bool,
    pointIsInMenuBar: Bool,
    statusBarYieldsToNativeMenuBar: Bool
  ) -> Bool {
    guard !hitsFlashWindow, !pointIsInMenuBar, !statusBarYieldsToNativeMenuBar else {
      return false
    }
    guard let topmostLayer else { return false }
    if menuBarWindowLayers.contains(topmostLayer) { return false }
    if systemChromeWindowLayers.contains(topmostLayer) { return false }
    guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return false }
    if systemChromeBundleIdentifiers.contains(bundleIdentifier) { return false }
    if let flashBundleIdentifier, bundleIdentifier == flashBundleIdentifier { return false }
    return true
  }

  /// Whether a physical mouse/trackpad left-click in an external app window is
  /// eligible for direct INSERT entry (rejects Flash's own UI, revealed native
  /// menu bar / status items, Dock / Mission Control / Notification Center /
  /// Control Center, desktop wallpaper, and modified/non-primary clicks).
  static func isEligiblePhysicalClick(
    action: JumpAction,
    modifiers: ClickModifiers,
    topmostLayer: Int?,
    bundleIdentifier: String?,
    flashBundleIdentifier: String?,
    hitsFlashWindow: Bool,
    pointIsInMenuBar: Bool,
    statusBarYieldsToNativeMenuBar: Bool
  ) -> Bool {
    guard isUnmodifiedPrimaryClick(action: action, modifiers: modifiers) else { return false }
    return isDirectInsertExternalAppSurface(
      topmostLayer: topmostLayer,
      bundleIdentifier: bundleIdentifier,
      flashBundleIdentifier: flashBundleIdentifier,
      hitsFlashWindow: hitsFlashWindow,
      pointIsInMenuBar: pointIsInMenuBar,
      statusBarYieldsToNativeMenuBar: statusBarYieldsToNativeMenuBar)
  }

  /// Terminal multiplexer pane roles (`f` on a pane body) represent editable
  /// typing surfaces, whereas `tmux-window` status tabs, `tmux-pane-title`
  /// headers, terminal links, and terminal chrome buttons do not.
  static let terminalInputPaneRoles: Set<String> = [
    "tmux-pane",
    "wezterm-pane",
    "kitty-pane",
  ]

  /// Smart INSERT decision for `f` (`mouse target`), `F` (`mouse grid`),
  /// `s` (`mouse text`), `mouse pointer`, and `mouse repeat` commits.
  ///
  /// - `.grid` (`F`): unmodified primary click on an external app window enters
  ///   INSERT immediately (`.mouseGridInputCommit`); system chrome, Flash UI,
  ///   and bare desktop wallpaper stay in NORMAL.
  /// - `.hint` (`f`) and `.bigram` (`s`): strict target-metadata rule — enter
  ///   INSERT immediately ONLY when the target itself is an editable text input
  ///   (`target.isTextInput`) or a terminal input pane (`tmux-pane`,
  ///   `wezterm-pane`, `kitty-pane`). Never runs a post-click focus-change
  ///   probe and never enters INSERT for buttons, rows, plain static text,
  ///   links, terminal links, tmux status tabs/titles, or terminal chrome.
  /// - `.pointer` and `.repeatClick`: smart-probed — immediate in terminals,
  ///   `.stayNormal` on non-external/system surfaces, otherwise probes.
  static func hintCommitAction(
    origin: ClickOrigin,
    targetBundleID: String?,
    action: JumpAction,
    modifiers: ClickModifiers,
    isChain: Bool = false,
    isTerminalEmulator: Bool? = nil,
    isExternalAppSurface: Bool = true,
    flashBundleIdentifier: String? = nil
  ) -> HintCommitAction {
    guard isUnmodifiedPrimaryClick(action: action, modifiers: modifiers, isChain: isChain) else {
      return .stayNormal
    }
    let inTerminal = isTerminalEmulator ?? TerminalEmulators.contains(targetBundleID)
    switch origin {
    case .hint(let target):
      return targetCommitAction(target: target, entry: .hintInputCommit)
    case .bigram(let target):
      return targetCommitAction(target: target, entry: .mouseGridInputCommit)
    case .grid:
      guard isExternalAppSurface,
        let bundle = targetBundleID, !bundle.isEmpty,
        !systemChromeBundleIdentifiers.contains(bundle),
        flashBundleIdentifier.map({ bundle != $0 }) ?? true
      else {
        return .stayNormal
      }
      return .enterImmediately(.mouseGridInputCommit)
    case .pointer, .repeatClick:
      guard isExternalAppSurface else { return .stayNormal }
      if let bundle = targetBundleID {
        if systemChromeBundleIdentifiers.contains(bundle) { return .stayNormal }
        if let flashBundleIdentifier, bundle == flashBundleIdentifier { return .stayNormal }
      }
      if inTerminal {
        return .enterImmediately(.mouseGridInputCommit)
      }
      guard let bundle = targetBundleID, !bundle.isEmpty else { return .stayNormal }
      return .probeFocusChange(.mouseGridInputCommit, hitTestPoint: true)
    }
  }

  private static func targetCommitAction(
    target: JumpTarget,
    entry: InsertEntry
  ) -> HintCommitAction {
    if target.role == JumpTarget.terminalLinkRole
      || target.role == JumpTarget.ocrLinkRole
      || target.role == "AXLink"
    {
      return .stayNormal
    }
    if nonAppSurfaceProviders.contains(target.providerID) {
      return .stayNormal
    }
    if target.role == "AXMenuBarItem" || target.role == "AXMenuItem" {
      return .stayNormal
    }
    if target.isTextInput || target.role.map(terminalInputPaneRoles.contains) == true {
      return .enterImmediately(entry)
    }
    return .stayNormal
  }

  /// Smart INSERT behavior for a dispatched `URLCommand`.
  static func commandBehavior(for command: URLCommand) -> CommandBehavior {
    switch command {
    case .find, .tabNew, .urlEdit, .focusInput, .paneSplitVertical, .paneSplitHorizontal:
      return .immediate
    case .windowNew:
      return .browserTerminalOrProbe
    default:
      return .none
    }
  }

  /// Only successful dispatches may enter INSERT — never `.failed`,
  /// `.unavailable`, `.noTarget`, or `.refused`.
  static func commandSucceeded(_ outcome: NormalModeCommandOutcome) -> Bool {
    switch outcome {
    case .performed, .chordSent: return true
    case .failed, .unavailable, .noTarget, .refused: return false
    }
  }

  /// Whether `window new` enters INSERT immediately for `bundleID` (browsers
  /// focus the address bar; terminals open a shell prompt).
  static func windowNewEntersInsertImmediately(bundleID: String?) -> Bool {
    TerminalEmulators.contains(bundleID)
      || BrowserEngines.declared.table.engine(of: bundleID) != nil
  }

  /// Pure post-click focus-change evaluation:
  /// - Direct editable hit-test (`hitEditable == true`) always enters INSERT
  ///   (handles clicking back into an already-focused field after leaving INSERT).
  /// - Links (`hitWasLink == true`) NEVER enter INSERT even if navigation
  ///   autofocuses a search box.
  /// - Otherwise enters INSERT iff focus moved to a *newly-focused* editable
  ///   element (`afterFocusedEditable && !isSameAsBefore`), catching disguised
  ///   search/composer wrappers and double-click inline renames while keeping
  ///   plain buttons/backgrounds cleanly in NORMAL.
  static func shouldEnterInsertAfterProbe(
    hitEditable: Bool,
    hitWasLink: Bool,
    beforeFocusedPresent: Bool,
    afterFocusedPresent: Bool,
    afterFocusedEditable: Bool,
    isSameElement: Bool
  ) -> Bool {
    if hitEditable { return true }
    if hitWasLink { return false }
    guard afterFocusedPresent, afterFocusedEditable else { return false }
    if beforeFocusedPresent, isSameElement { return false }
    return true
  }
}

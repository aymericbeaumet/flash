import AppKit
@preconcurrency import ApplicationServices
import Darwin
import FlashCore
import os

/// Main-thread snapshot of a running regular application for off-main AX work.
struct RunningAppSnapshot: Equatable, Sendable {
  let pid: pid_t
  let bundleID: String?
}

/// Owns the single prepared AX window catalog, interactive window moves,
/// semantic layout tracking, directional focus, placement rules and tiling.
///
/// Interactive commands run on `queue` (`.userInitiated`); single-pass AX
/// catalog discovery runs on `navigationBuildQueue` (`.utility`); multi-app
/// display recovery runs on `recoveryQueue` (`.utility`) so recovery walks
/// never starve interactive commands.
///
/// The prepared catalog (`catalogState`, guarded by a short unfair lock) holds
/// every user window of every regular app — active Space, minimized, and
/// remembered off-Space windows — together with focus recency and app metadata
/// (bundle ID, localized name, Retina icon). Opening `window switch`,
/// `window last`, `@windows`, setting/jumping marks, and recording movement
/// history all read directly from memory without blocking on AX or WindowServer.
///
/// `@unchecked Sendable`: mutable layout state is confined to `queue`,
/// catalog walks run on `navigationBuildQueue`, display recovery runs on
/// `recoveryQueue`, and cross-queue state lives behind `recoveryControl` and
/// `catalogState`.
final class WindowLayoutManager: @unchecked Sendable {
  typealias ScreenLayoutsProvider = (Bool, Config.StatusBar.Monitor) -> [WindowScreenLayout]

  static let defaultScreenRecoveryDelaysMs = [80, 250, 750, 1_500, 3_000]

  /// How long AX window events for one app coalesce before it is read again.
  /// A closing window destroys its whole subtree and a loading page retitles
  /// its window several times; one read after the burst covers them all.
  static let catalogEventCoalescingMs = 250

  /// AX notifications that can add, close, retitle or minimize a window.
  static let windowCatalogNotifications: Set<String> = [
    kAXWindowCreatedNotification as String,
    kAXUIElementDestroyedNotification as String,
    kAXWindowMiniaturizedNotification as String,
    kAXWindowDeminiaturizedNotification as String,
    kAXTitleChangedNotification as String,
  ]

  /// A window's identity: its app and its AX element, compared by CFEqual.
  /// `@unchecked Sendable`: immutable identity value; `element` wraps `window`.
  struct WindowKey: Hashable, @unchecked Sendable {
    let pid: pid_t
    let element: AnyHashable
    let window: AXUIElement

    init(pid: pid_t, window: AXUIElement) {
      self.pid = pid
      self.element = AnyHashable(window)
      self.window = window
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.pid == rhs.pid && lhs.element == rhs.element
    }

    func hash(into hasher: inout Hasher) {
      hasher.combine(pid)
      hasher.combine(element)
    }
  }

  /// An app's name and icon, read once per app on the catalog build queue.
  struct AppInfo: @unchecked Sendable {
    let name: String
    let icon: CGImage?
  }

  /// One cataloged AX window owned by `WindowLayoutManager`.
  struct NavigationWindow: Equatable, @unchecked Sendable {
    let key: WindowKey
    var pid: pid_t { key.pid }
    var axElement: AXUIElement { key.window }
    var bundleIdentifier: String?
    var appName: String
    var title: String
    var windowNumber: CGWindowID?
    var frame: CGRect
    var role: String?
    var subrole: String?
    var isMinimized: Bool
    /// False for a remembered window no longer listed by `kAXWindows` (on
    /// another macOS Space) that still answers Accessibility as alive.
    var onActiveSpace: Bool
    var updatedAt: DispatchTime

    init(
      key: WindowKey,
      bundleIdentifier: String? = nil,
      appName: String = "",
      title: String = "",
      windowNumber: CGWindowID? = nil,
      frame: CGRect = .zero,
      role: String? = kAXWindowRole as String,
      subrole: String? = nil,
      isMinimized: Bool = false,
      onActiveSpace: Bool = true,
      updatedAt: DispatchTime = .now()
    ) {
      self.key = key
      self.bundleIdentifier = bundleIdentifier
      self.appName = appName
      self.title = title
      self.windowNumber = windowNumber
      self.frame = frame
      self.role = role
      self.subrole = subrole
      self.isMinimized = isMinimized
      self.onActiveSpace = onActiveSpace
      self.updatedAt = updatedAt
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.key == rhs.key
        && lhs.bundleIdentifier == rhs.bundleIdentifier
        && lhs.appName == rhs.appName
        && lhs.title == rhs.title
        && lhs.windowNumber == rhs.windowNumber
        && lhs.frame == rhs.frame
        && lhs.role == rhs.role
        && lhs.subrole == rhs.subrole
        && lhs.isMinimized == rhs.isMinimized
        && lhs.onActiveSpace == rhs.onActiveSpace
    }

    var switcherWindow: WindowSwitcherWindow<WindowKey> {
      WindowSwitcherWindow(
        id: key, pid: key.pid, title: title, minimized: isMinimized, onActiveSpace: onActiveSpace)
    }

    func isActiveOnScreens(_ screens: [WindowScreenLayout]) -> Bool {
      !isMinimized && onActiveSpace && frame.width > 0 && frame.height > 0
        && screens.contains { $0.frame.intersects(frame) }
    }
  }

  /// Enriched read-only projection of a prepared AX window in MRU order.
  struct PreparedWindowInfo: Equatable, @unchecked Sendable {
    let key: WindowKey
    var pid: pid_t { key.pid }
    var axElement: AXUIElement { key.window }
    let bundleIdentifier: String?
    let appName: String
    let title: String
    let windowNumber: CGWindowID?
    let frame: CGRect
    let role: String?
    let subrole: String?
    let isMinimized: Bool
    let onActiveSpace: Bool
    let isFocused: Bool
    let mruRank: Int
  }

  /// Reads one app's windows on `navigationBuildQueue`: listed `kAXWindows`
  /// plus each `remembered` window that still answers as alive. Nil when the
  /// app did not answer, keeping its last good windows.
  typealias CatalogReader = (
    _ pid: pid_t, _ remembered: [AXUIElement], _ primaryHeight: CGFloat?
  ) -> [NavigationWindow]?
  typealias AppInfoLoader = (_ pid: pid_t) -> AppInfo?

  private struct TrackedLayout: Sendable {
    var bundleID: String?
    var intent: WindowLayoutIntent
    var revision: UInt64
  }

  private struct RecoveryControl: Sendable {
    var token: UInt64 = 0
    var sessionSuspended = false
    var topologyChanged = false
  }

  /// Main-queue-only callbacks carried through `queue` back to main.
  private struct RecoveryCallbacks: @unchecked Sendable {
    let settledScreens: () -> [WindowScreenLayout]
    let afterRecoveryPass: (([WindowScreenLayout]) -> Void)?
  }

  private struct RecoverySession: Sendable {
    let token: UInt64
    let startedAtMs: Int
    let callbacks: RecoveryCallbacks

    var settledScreens: () -> [WindowScreenLayout] { callbacks.settledScreens }
    var afterRecoveryPass: (([WindowScreenLayout]) -> Void)? { callbacks.afterRecoveryPass }
  }

  private enum RestoreOutcome: Sendable {
    case restored, alreadyCorrect, refused, unreadable, minimized
  }

  private struct RestoreResult: Sendable {
    let key: WindowKey
    let revision: UInt64
    let intent: WindowLayoutIntent
    let outcome: RestoreOutcome
    let dead: Bool
  }

  /// Cross-thread snapshot of the single AX window catalog. Guarded by a short
  /// unfair lock; never held across AX or AppKit calls.
  private struct CatalogState: @unchecked Sendable {
    var recency = WindowRecency<WindowKey>()
    var windowsByApp: [pid_t: [NavigationWindow]] = [:]
    /// Fallback order for apps never activated while Flash ran.
    var appOrder: [pid_t] = []
    /// Regular apps whose windows are cataloged; non-regular processes are ignored.
    var listed: Set<pid_t> = []
    /// Bumped on app termination so an in-flight read installs nothing.
    var lifetimes: [pid_t: UInt64] = [:]
    var reading: Set<pid_t> = []
    var stale: Set<pid_t> = []
    var eventPIDs: Set<pid_t> = []
    var apps: [pid_t: AppInfo] = [:]
    var bundleIDs: [pid_t: String] = [:]
    var latestScreens: [WindowScreenLayout] = []

    func switcherCatalog() -> [pid_t: [WindowSwitcherWindow<WindowKey>]] {
      windowsByApp.mapValues { $0.map(\.switcherWindow) }
    }

    func switcherRows() -> [WindowSwitcherWindow<WindowKey>] {
      WindowSwitcherPlanner.rows(
        recency: recency, catalog: switcherCatalog(), catalogOrder: appOrder)
    }

    func orderedWindows() -> [NavigationWindow] {
      let rows = switcherRows()
      var byKey: [WindowKey: NavigationWindow] = [:]
      for windows in windowsByApp.values {
        for window in windows { byKey[window.key] = window }
      }
      return rows.compactMap { byKey[$0.id] }
    }

    mutating func removeApp(_ pid: pid_t) {
      listed.remove(pid)
      lifetimes[pid, default: 0] &+= 1
      windowsByApp.removeValue(forKey: pid)
      apps.removeValue(forKey: pid)
      bundleIDs.removeValue(forKey: pid)
      appOrder.removeAll { $0 == pid }
      reading.remove(pid)
      stale.remove(pid)
      eventPIDs.remove(pid)
      recency.removeApp(pid, windows: Set(recency.windows.filter { $0.pid == pid }))
    }
  }

  private let queue = DispatchQueue(label: "flash.window-layout", qos: .userInitiated)
  let navigationBuildQueue: DispatchQueue
  let recoveryQueue = DispatchQueue(label: "flash.window-recovery", qos: .utility)

  private let recoveryControl = OSAllocatedUnfairLock(initialState: RecoveryControl())
  private let catalogState = OSAllocatedUnfairLock(initialState: CatalogState())
  private let pollScheduler: PollScheduler
  private let screenRecoveryDeadline: PollDeadline
  private let catalogEventDeadline: PollDeadline
  private let catalogCoalescingMs: Int
  private let catalogReader: CatalogReader
  private let appInfoLoader: AppInfoLoader

  private var tracked: [WindowKey: TrackedLayout] = [:]
  /// Prior NSScreen frame before the most recent `window move` (swapped by `window undo`).
  private var previousFrames: [WindowKey: CGRect] = [:]
  private var trackedRevision: UInt64 = 0
  private var bundleIDs: [pid_t: String] = [:]
  private var terminatedPIDs: Set<pid_t> = []
  private var currentScreens: [WindowScreenLayout] = []
  private var screenChangeGeneration: UInt64 = 0
  private var screenChangeKeys: Set<WindowKey> = []
  private var screenChangeBaseline: [WindowScreenLayout] = []
  private var screenChangeTopologyChanged = false
  private var screenChangeActiveUntil = DispatchTime(uptimeNanoseconds: 0)
  private var selfAuthoredChangesUntil: [WindowKey: DispatchTime] = [:]
  private var sessionSuspended = false
  private var suspendedTopologyBaseline: [WindowScreenLayout]?
  private var pendingRestoreKeys: Set<WindowKey> = []
  private var declaredLayouts: [WindowLayout] = []
  private var minimizedByFlash: [(pid: pid_t, window: AXUIElement)] = []
  private var navigationWindows: [WindowKey: NavigationWindow] = [:]
  private var focusedWindowKey: WindowKey?
  private var appCycleRun: WindowAppCycleRun<WindowKey>?
  private var windowRules: [WindowRule] = []
  private var ruleChecks = PlacementRuleChecks<WindowKey>()
  var hostWindows: HostWindows?
  var hasWindowEventListener: ((HostEvent) -> Bool)?
  var onEmitWindowEvent: ((PluginEvent) -> Void)?
  var onRouteTilingWindowMove:
    ((_ windowID: UInt64, _ position: String, _ fallback: @escaping () -> Void) -> Void)?
  var onRouteTilingFocusDirectional:
    (
      (_ windowID: UInt64, _ direction: WindowFocusDirection, _ fallback: @escaping () -> Void) ->
        Void
    )?
  private var tilingDragKey: WindowKey?
  private var tilingDragResized = false

  private let screenRecoveryDelaysMs: [Int]
  private let screenLayoutsProvider: ScreenLayoutsProvider
  private let recoveryApplications: () -> [NSRunningApplication]
  private static let authoredChangeGraceMs = 300

  init(
    screenRecoveryDelaysMs: [Int] = WindowLayoutManager.defaultScreenRecoveryDelaysMs,
    recoveryApplications: @escaping () -> [NSRunningApplication] = {
      NSWorkspace.shared.runningApplications
    },
    screenLayouts: @escaping ScreenLayoutsProvider = { visible, monitor in
      WindowMover.screenLayouts(statusBarReservesSpace: visible, statusBarMonitor: monitor)
    },
    pollScheduler: PollScheduler = .shared,
    catalogQueue: DispatchQueue? = nil,
    catalogCoalescingMs: Int = WindowLayoutManager.catalogEventCoalescingMs,
    catalogReader: CatalogReader? = nil,
    appInfoLoader: AppInfoLoader? = nil
  ) {
    self.screenRecoveryDelaysMs = screenRecoveryDelaysMs
    self.screenLayoutsProvider = screenLayouts
    self.recoveryApplications = recoveryApplications
    self.pollScheduler = pollScheduler
    self.navigationBuildQueue =
      catalogQueue ?? DispatchQueue(label: "flash.window-navigation-build", qos: .utility)
    self.catalogCoalescingMs = catalogCoalescingMs
    self.catalogReader = catalogReader ?? WindowLayoutManager.readCatalogWindows
    self.appInfoLoader = appInfoLoader ?? WindowLayoutManager.loadAppInfo
    self.screenRecoveryDeadline = PollDeadline(
      "core:window_screen_recovery", priority: .high, on: .main, scheduler: pollScheduler)
    // `.normal`: a closed window lingering in the catalog is visible only if the
    // switcher opens within the burst; armed only by an AX window event.
    self.catalogEventDeadline = PollDeadline(
      "core:window_catalog_refresh", priority: .normal, on: .main, scheduler: pollScheduler)
  }

  // MARK: - Single AX window catalog reads (non-blocking from memory)

  /// Every cataloged window for `window switch`, `window last` and `@windows`,
  /// most recently focused first.
  var switcherRows: [WindowSwitcherWindow<WindowKey>] {
    catalogState.withLock { $0.switcherRows() }
  }

  /// Every cataloged window with full enriched metadata in MRU order.
  var preparedWindows: [PreparedWindowInfo] {
    catalogState.withLock { state in
      let current = state.recency.current
      return state.orderedWindows().enumerated().map { index, window in
        PreparedWindowInfo(
          key: window.key, bundleIdentifier: window.bundleIdentifier, appName: window.appName,
          title: window.title, windowNumber: window.windowNumber, frame: window.frame,
          role: window.role, subrole: window.subrole, isMinimized: window.isMinimized,
          onActiveSpace: window.onActiveSpace, isFocused: window.key == current, mruRank: index)
      }
    }
  }

  /// The window the user is currently in, when Flash has seen focus resolve.
  var currentWindowKey: WindowKey? {
    catalogState.withLock { $0.recency.current }
  }

  /// Focus recency value state (for tests and diagnostics).
  var windowRecency: WindowRecency<WindowKey> {
    catalogState.withLock { $0.recency }
  }

  /// The app's display name cached during its first catalog read, falling back
  /// to AppKit before that read lands.
  func appName(for pid: pid_t) -> String? {
    catalogState.withLock { $0.apps[pid]?.name }
      ?? NSRunningApplication(processIdentifier: pid)?.localizedName
  }

  /// The app's Retina icon cached during its first catalog read.
  func appIcon(for pid: pid_t) -> CGImage? {
    catalogState.withLock { $0.apps[pid]?.icon }
  }

  /// The focused window known to the catalog for `pid`, else its first window.
  func focusedWindowInfo(for pid: pid_t) -> NavigationWindow? {
    catalogState.withLock { state in
      if let key = state.recency.focused[pid],
        let found = state.windowsByApp[pid]?.first(where: { $0.key == key })
      {
        return found
      }
      return state.windowsByApp[pid]?.first
    }
  }

  /// Whether the catalog has already enumerated `pid` or `bundleIdentifier`.
  func hasCatalogedApp(pid: pid_t, bundleIdentifier: String) -> Bool {
    catalogState.withLock { state in
      if state.windowsByApp[pid] != nil { return true }
      guard !bundleIdentifier.isEmpty else { return false }
      return state.windowsByApp.keys.contains { state.bundleIDs[$0] == bundleIdentifier }
    }
  }

  /// Locate a specific cataloged window: `windowNumber` first, then exact
  /// `windowTitle` within `bundleIdentifier` (or `pid` when unbundled).
  func findWindow(
    bundleIdentifier: String,
    pid: pid_t? = nil,
    windowNumber: CGWindowID? = nil,
    windowTitle: String? = nil
  ) -> NavigationWindow? {
    let ordered = catalogState.withLock { $0.orderedWindows() }
    return Self.matchWindow(
      in: ordered, bundleIdentifier: bundleIdentifier, pid: pid,
      windowNumber: windowNumber, windowTitle: windowTitle)
  }

  /// Pure matcher for mark jumps and movement-history restores.
  static func matchWindow(
    in orderedWindows: [NavigationWindow],
    bundleIdentifier: String,
    pid: pid_t? = nil,
    windowNumber: CGWindowID? = nil,
    windowTitle: String? = nil
  ) -> NavigationWindow? {
    let scoped: [NavigationWindow]
    if !bundleIdentifier.isEmpty {
      scoped = orderedWindows.filter {
        if let windowBundle = $0.bundleIdentifier, !windowBundle.isEmpty {
          return windowBundle == bundleIdentifier
        }
        return pid != nil && $0.pid == pid
      }
    } else if let pid {
      scoped = orderedWindows.filter { $0.pid == pid }
    } else {
      scoped = orderedWindows
    }
    if let windowNumber, windowNumber > 0 {
      if let pid,
        let exact = scoped.first(where: { $0.windowNumber == windowNumber && $0.pid == pid })
      {
        return exact
      }
      if let matched = scoped.first(where: { $0.windowNumber == windowNumber }) {
        return matched
      }
    }
    if let windowTitle, !windowTitle.isEmpty {
      if let pid,
        let exact = scoped.first(where: { $0.title == windowTitle && $0.pid == pid })
      {
        return exact
      }
      if let matched = scoped.first(where: { $0.title == windowTitle }) {
        return matched
      }
    }
    return nil
  }

  // MARK: - Main-thread AppKit snapshots & shared helpers

  private static func bundleIDOnMain(for pid: pid_t) -> String? {
    Thread.isMainThread ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
  }

  private static func snapshotRegularAppsOnMain(
    from apps: [NSRunningApplication]
  ) -> [RunningAppSnapshot] {
    let flashPID = ProcessInfo.processInfo.processIdentifier
    return apps.compactMap { app in
      guard app.activationPolicy == .regular, !app.isTerminated, app.processIdentifier != flashPID
      else { return nil }
      return RunningAppSnapshot(pid: app.processIdentifier, bundleID: app.bundleIdentifier)
    }
  }

  private static func isProcessAlive(_ pid: pid_t) -> Bool {
    pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
  }

  private func recordBundleID(_ bundleID: String?, for pid: pid_t) {
    terminatedPIDs.remove(pid)
    if let bundleID {
      bundleIDs[pid] = bundleID
      catalogState.withLock { $0.bundleIDs[pid] = bundleID }
    }
  }

  private func markSelfAuthored(_ key: WindowKey) {
    selfAuthoredChangesUntil[key] = .now() + .milliseconds(Self.authoredChangeGraceMs)
  }

  private func storeTracked(_ key: WindowKey, intent: WindowLayoutIntent, authored: Bool) {
    trackedRevision &+= 1
    tracked[key] = TrackedLayout(
      bundleID: bundleIDs[key.pid], intent: intent, revision: trackedRevision)
    if authored { markSelfAuthored(key) }
  }

  private func isWithinGracePeriod(_ key: WindowKey) -> Bool {
    let now = DispatchTime.now()
    return now < screenChangeActiveUntil
      || now < (selfAuthoredChangesUntil[key] ?? DispatchTime(uptimeNanoseconds: 0))
  }

  private func removeKeyState(_ key: WindowKey) {
    tracked.removeValue(forKey: key)
    previousFrames.removeValue(forKey: key)
    selfAuthoredChangesUntil.removeValue(forKey: key)
    screenChangeKeys.remove(key)
    pendingRestoreKeys.remove(key)
    navigationWindows.removeValue(forKey: key)
    ruleChecks.forget(key)
    catalogState.withLock { state in
      if var windows = state.windowsByApp[key.pid] {
        windows.removeAll { $0.key == key }
        state.windowsByApp[key.pid] = windows
      }
      state.recency.remove(key)
    }
  }

  private func updateCatalogFrame(_ frame: CGRect, for key: WindowKey) {
    catalogState.withLock { state in
      guard var windows = state.windowsByApp[key.pid],
        let index = windows.firstIndex(where: { $0.key == key })
      else { return }
      windows[index].frame = frame
      windows[index].updatedAt = .now()
      state.windowsByApp[key.pid] = windows
    }
  }

  private func upsertCatalogWindow(_ window: NavigationWindow) {
    catalogState.withLock { state in
      let pid = window.pid
      guard state.listed.contains(pid) || state.windowsByApp[pid] != nil else { return }
      var enriched = window
      if enriched.bundleIdentifier == nil || enriched.bundleIdentifier?.isEmpty == true {
        enriched.bundleIdentifier = state.bundleIDs[pid]
      }
      if enriched.appName.isEmpty {
        enriched.appName = state.apps[pid]?.name ?? ""
      }
      var windows = state.windowsByApp[pid] ?? []
      if let index = windows.firstIndex(where: { $0.key == window.key }) {
        windows[index] = enriched
      } else {
        windows.insert(enriched, at: 0)
      }
      state.windowsByApp[pid] = windows
    }
  }

  // MARK: - Interactive window commands

  /// Maps standard NORMAL `ctrl+w H/J/K/L/o/=` `window move` parameters to
  /// position names routed to `tiling.v1` (`route_window_move`) while the
  /// `tiling` plugin manages the focused window.
  static func tilingMovePosition(for params: MoveWindowParams) -> String? {
    guard params.screen == 0, case .position(let position)? = params.layout else { return nil }
    switch position {
    case .leftHalf, .rightHalf, .topHalf, .bottomHalf, .maximized, .centered:
      return position.rawValue
    default:
      return nil
    }
  }

  /// Restore the focused window's previous NSScreen frame from before its last
  /// `window move`, swapping the current frame back into history so pressing
  /// `window undo` again toggles back.
  func undoMove(
    statusBarReservesSpace: Bool,
    statusBarMonitor: Config.StatusBar.Monitor,
    targetPID: pid_t
  ) {
    let screens = screenLayoutsProvider(statusBarReservesSpace, statusBarMonitor)
    let capturedBundle = Self.bundleIDOnMain(for: targetPID)
    queue.async { [weak self] in
      guard let self else { return }
      self.currentScreens = screens
      self.recordBundleID(capturedBundle, for: targetPID)
      guard let primaryHeight = WindowMover.primaryHeight(in: screens) else { return }
      let axApp = AXApp.make(pid: targetPID)
      let bundle = self.bundleIDs[targetPID]
      GeckoAccessibility.withWindowManagement(
        pid: targetPID, bundleIdentifier: bundle, app: axApp
      ) { axApp, prepareGeometry in
        guard let window = WindowMover.resolveWindow(axApp)?.window else { return }
        AXUIElementSetMessagingTimeout(window, AXApp.defaultMessagingTimeout)
        let key = WindowKey(pid: targetPID, window: window)
        guard let prior = self.previousFrames[key],
          let current = WindowMover.readWindowFrameInNSCoords(
            window: window, primaryHeight: primaryHeight)
        else { return }
        let targetScreen = screens[WindowMover.screenIndex(forFrame: prior, screens: screens)]
        prepareGeometry()
        _ = WindowMover.apply(
          rect: prior, toWindow: window, axApp: axApp, primaryHeight: primaryHeight,
          bundleIdentifier: bundle, from: current, within: targetScreen.usableFrame)
        self.previousFrames[key] = current
        self.tracked.removeValue(forKey: key)
        self.selfAuthoredChangesUntil.removeValue(forKey: key)
      }
    }
  }

  func move(
    _ params: MoveWindowParams, statusBarReservesSpace: Bool,
    statusBarMonitor: Config.StatusBar.Monitor, targetPID: pid_t
  ) {
    let screens = screenLayoutsProvider(statusBarReservesSpace, statusBarMonitor)
    let capturedBundle = Self.bundleIDOnMain(for: targetPID)
    queue.async { [weak self] in
      guard let self else { return }
      self.currentScreens = screens
      self.recordBundleID(capturedBundle, for: targetPID)
      let performStandardMove: () -> Void = { [weak self] in
        guard let self else { return }
        self.queue.async { [weak self] in
          guard let self else { return }
          guard
            let result = WindowMover.move(
              params, targetPID: targetPID, bundleIdentifier: self.bundleIDs[targetPID],
              screens: screens,
              existingLayout: { self.tracked[WindowKey(pid: targetPID, window: $0)]?.intent.layout }
            )
          else { return }
          let key = WindowKey(pid: targetPID, window: result.window)
          if !WindowMover.framesApproximatelyEqual(result.previousFrame, result.appliedFrame) {
            self.previousFrames[key] = result.previousFrame
          }
          if let layout = result.layout {
            self.storeTracked(
              key, intent: WindowLayoutIntent(layout: layout, placedOn: result.screen),
              authored: true)
          } else {
            self.tracked.removeValue(forKey: key)
            self.selfAuthoredChangesUntil.removeValue(forKey: key)
          }
        }
      }
      if let hostWindows = self.hostWindows,
        hostWindows.isOwnerActive,
        let key = self.focusedWindowKey, key.pid == targetPID,
        hostWindows.isManaged(key),
        let position = Self.tilingMovePosition(for: params),
        let route = self.onRouteTilingWindowMove
      {
        let wid = hostWindows.windowID(for: key)
        route(wid, position, performStandardMove)
        return
      }
      performStandardMove()
    }
  }

  /// Places an app's front window at `frame` on `screen`, raising it and
  /// returning its updated `HostWindowEntry` (used by `host.windows place_app_window`).
  func placeHostAppWindow(
    pid: pid_t,
    frame: CGRect,
    screen: WindowScreenLayout,
    screens: [WindowScreenLayout],
    hostWindows: HostWindows,
    completion: @escaping (Bool, ProtocolV1.HostWindowEntry?) -> Void
  ) {
    let capturedBundle = Self.bundleIDOnMain(for: pid)
    let deliver = MainQueueCompletion(completion)
    queue.async { [weak self] in
      guard let self else {
        deliver.deliver { (false, nil) }
        return
      }
      self.currentScreens = screens
      self.recordBundleID(capturedBundle, for: pid)
      guard let primaryHeight = WindowMover.primaryHeight(in: screens) else {
        deliver.deliver { (false, nil) }
        return
      }
      let axApp = AXApp.make(pid: pid)
      guard let (window, _) = WindowMover.resolveWindow(axApp) else {
        deliver.deliver { (false, nil) }
        return
      }
      let key = WindowKey(pid: pid, window: window)
      let bundleID = self.bundleIDs[pid]
      let existing = self.navigationWindows[key]
      let subrole =
        existing?.subrole ?? WindowMover.readString(window, attribute: kAXSubroleAttribute)
      let role = existing?.role ?? kAXWindowRole as String
      let appName = existing?.appName ?? self.catalogState.withLock { $0.apps[pid]?.name } ?? ""
      self.markSelfAuthored(key)
      self.tracked.removeValue(forKey: key)
      _ = GeckoAccessibility.withWindowManagement(
        pid: pid, bundleIdentifier: bundleID, app: axApp
      ) { axApp, prepareGeometry in
        let current =
          WindowMover.readWindowFrameInNSCoords(window: window, primaryHeight: primaryHeight)
          ?? frame
        prepareGeometry()
        return WindowMover.apply(
          rect: frame, toWindow: window, axApp: axApp, primaryHeight: primaryHeight,
          bundleIdentifier: bundleID, from: current, within: screen.usableFrame)
      }
      WindowMover.raiseWindow(window, pid: pid)
      var updated =
        existing
        ?? NavigationWindow(
          key: key, bundleIdentifier: bundleID, appName: appName, frame: frame,
          role: role, subrole: subrole)
      updated.frame = frame
      updated.subrole = subrole
      updated.updatedAt = .now()
      self.navigationWindows[key] = updated
      self.upsertCatalogWindow(updated)
      self.focusedWindowKey = key
      let entry = hostWindows.wireEntry(updated)
      deliver.deliver { (true, entry) }
    }
  }

  func setWindowState(_ action: WindowStateAction, targetPID: pid_t) {
    queue.async { [weak self] in
      guard let self else { return }
      if case .restore = action {
        while let prior = self.minimizedByFlash.popLast() {
          if WindowMover.setWindowState(action, targetPID: prior.pid, restoreWindow: prior.window)
            != nil
          {
            return
          }
        }
      }
      if let window = WindowMover.setWindowState(action, targetPID: targetPID),
        case .minimize = action
      {
        self.minimizedByFlash.append((targetPID, window))
      }
    }
  }

  func setDeclaredLayouts(_ layouts: [WindowLayout]) {
    queue.async { [weak self] in self?.declaredLayouts = layouts }
  }

  func setWindowRules(_ rules: [WindowRule]) {
    queue.async { [weak self] in
      guard let self, self.windowRules != rules else { return }
      self.windowRules = rules
      if self.hasWindowEventListener?(.windowsRulesChanged) == true {
        self.onEmitWindowEvent?(
          PluginEvent(
            .windowsRulesChanged,
            payload: ["rules": rules.map(HostWindows.rulePayload)]))
      }
      self.ruleChecks.reset()
      let screens = self.currentScreens
      for candidate in self.navigationWindows.values {
        self.applyPlacementRule(for: candidate.key, screens: screens)
      }
    }
  }

  // MARK: - Single AX window catalog lifecycle

  /// Main thread: an app came to the front. Updates MRU recency immediately.
  func appActivated(pid: pid_t) {
    catalogState.withLock { $0.recency.appActivated(pid) }
  }

  /// Main thread: any app's focused window resolved (background apps included).
  /// Updates MRU recency immediately and reads the app if the window is new to
  /// the catalog.
  func observedFocusResolved(pid: pid_t, window: AXUIElement) {
    let key = WindowKey(pid: pid, window: window)
    let needsRead = catalogState.withLock { state -> Bool in
      state.recency.focusResolved(key, pid: pid)
      return state.listed.contains(pid)
        && !(state.windowsByApp[pid]?.contains { $0.key == key } ?? false)
    }
    if needsRead {
      readCatalogApp(pid)
    }
  }

  /// Main thread: a regular app launched; its windows are read once its launch
  /// burst settles.
  func appLaunched(
    pid: pid_t,
    bundleID: String? = nil,
    statusBarReservesSpace: Bool? = nil,
    statusBarMonitor: Config.StatusBar.Monitor? = nil
  ) {
    let screens: [WindowScreenLayout]? =
      if let visible = statusBarReservesSpace, let monitor = statusBarMonitor {
        screenLayoutsProvider(visible, monitor)
      } else {
        nil
      }
    catalogState.withLock { state in
      state.listed.insert(pid)
      if let bundleID { state.bundleIDs[pid] = bundleID }
      if let screens, !screens.isEmpty { state.latestScreens = screens }
    }
    if let screens, !screens.isEmpty {
      queue.async { [weak self] in
        guard let self else { return }
        self.currentScreens = screens
        self.recordBundleID(bundleID, for: pid)
      }
    }
    windowsMayHaveChanged(pid: pid)
  }

  /// Main thread (safe from any thread): an AX notification indicates `pid`'s
  /// windows may have been created, destroyed, minimized, deminiaturized, or
  /// retitled. Coalesces bursts into one read per app via `PollScheduler`.
  func windowsMayHaveChanged(pid: pid_t) {
    let shouldArm = catalogState.withLock { state -> Bool in
      guard state.listed.contains(pid) else { return false }
      state.eventPIDs.insert(pid)
      return true
    }
    guard shouldArm else { return }
    let armOnMain: @Sendable () -> Void = { [weak self] in
      guard let self, !self.catalogEventDeadline.isArmed else { return }
      self.catalogEventDeadline.arm(afterMs: self.catalogCoalescingMs) { [weak self] in
        guard let self else { return }
        let pids = self.catalogState.withLock { state -> [pid_t] in
          let pending = state.eventPIDs.filter { state.listed.contains($0) }.sorted()
          state.eventPIDs.removeAll()
          return pending
        }
        for pid in pids { self.readCatalogApp(pid) }
      }
    }
    if Thread.isMainThread {
      armOnMain()
    } else {
      DispatchQueue.main.async(execute: armOnMain)
    }
  }

  /// Refresh the unified AX window catalog across all regular running apps:
  /// at launch, when the active Space changes, or after display topology settles.
  func refreshNavigationCatalog(
    statusBarReservesSpace: Bool,
    statusBarMonitor: Config.StatusBar.Monitor,
    stackedPIDs: [pid_t] = []
  ) {
    let running = NSWorkspace.shared.runningApplications
    let apps = Self.snapshotRegularAppsOnMain(from: running)
    var allBundleIDs: [pid_t: String] = [:]
    for app in running where !app.isTerminated {
      if let bundle = app.bundleIdentifier { allBundleIDs[app.processIdentifier] = bundle }
    }
    let screens = screenLayoutsProvider(statusBarReservesSpace, statusBarMonitor)
    let pids = apps.map(\.pid)
    let order = WindowSwitcherPlanner.appOrder(stacked: stackedPIDs, running: pids)
    refreshWindowCatalog(pids: pids, order: order, bundleIDs: allBundleIDs, screens: screens)
  }

  /// Direct catalog refresh entry point shared by `refreshNavigationCatalog`
  /// and unit tests. Reads every listed app once on `navigationBuildQueue`
  /// while pruning apps no longer running.
  func refreshWindowCatalog(
    pids: [pid_t],
    order: [pid_t],
    bundleIDs capturedBundleIDs: [pid_t: String] = [:],
    screens: [WindowScreenLayout] = []
  ) {
    let activePIDs = Set(pids)
    catalogState.withLock { state in
      state.appOrder = order
      state.listed = activePIDs
      if !screens.isEmpty { state.latestScreens = screens }
      for (pid, bundle) in capturedBundleIDs { state.bundleIDs[pid] = bundle }
      for pid in Array(state.windowsByApp.keys) where !activePIDs.contains(pid) {
        state.removeApp(pid)
      }
    }
    if !screens.isEmpty {
      queue.async { [weak self] in
        guard let self else { return }
        self.currentScreens = screens
        for (pid, bundle) in capturedBundleIDs { self.bundleIDs[pid] = bundle }
        self.terminatedPIDs = self.terminatedPIDs.filter {
          !activePIDs.contains($0) && Self.isProcessAlive($0)
        }
        self.navigationWindows = self.navigationWindows.filter { activePIDs.contains($0.key.pid) }
      }
    }
    for pid in pids { readCatalogApp(pid) }
  }

  private func readCatalogApp(_ pid: pid_t) {
    let request:
      (
        lifetime: UInt64, remembered: [WindowKey], needsApp: Bool, screens: [WindowScreenLayout],
        bundleID: String?
      )? = catalogState.withLock { state in
        guard !state.reading.contains(pid) else {
          state.stale.insert(pid)
          return nil
        }
        state.reading.insert(pid)
        let lifetime = state.lifetimes[pid, default: 0]
        var remembered = (state.windowsByApp[pid] ?? []).map(\.key)
        for key in state.recency.windows where key.pid == pid && !remembered.contains(key) {
          remembered.append(key)
        }
        let needsApp = state.apps[pid] == nil
        return (lifetime, remembered, needsApp, state.latestScreens, state.bundleIDs[pid])
      }
    guard let request else { return }
    let elements = request.remembered.map(\.window)
    let primaryHeight = WindowMover.primaryHeight(in: request.screens)
    navigationBuildQueue.async { [weak self] in
      guard let self else { return }
      let windows = self.catalogReader(pid, elements, primaryHeight)
      let appInfo = request.needsApp ? self.appInfoLoader(pid) : nil
      self.installCatalogRead(
        windows, appInfo: appInfo, pid: pid, lifetime: request.lifetime,
        remembered: request.remembered, bundleID: request.bundleID, screens: request.screens)
    }
  }

  private func installCatalogRead(
    _ windows: [NavigationWindow]?,
    appInfo: AppInfo?,
    pid: pid_t,
    lifetime: UInt64,
    remembered: [WindowKey],
    bundleID: String?,
    screens: [WindowScreenLayout]
  ) {
    let outcome: (installed: [NavigationWindow]?, shouldReread: Bool, resolvedBundleID: String?) =
      catalogState.withLock { state in
        guard state.lifetimes[pid, default: 0] == lifetime else { return (nil, false, nil) }
        state.reading.remove(pid)
        if let appInfo { state.apps[pid] = appInfo }
        let resolvedBundle = bundleID ?? state.bundleIDs[pid]
        let resolvedAppName = state.apps[pid]?.name ?? ""
        var enriched: [NavigationWindow]?
        if let windows {
          let alive = Set(windows.map(\.key))
          for key in remembered where !alive.contains(key) {
            state.recency.remove(key)
          }
          let merged = windows.map { window -> NavigationWindow in
            var copy = window
            if copy.bundleIdentifier == nil || copy.bundleIdentifier?.isEmpty == true {
              copy.bundleIdentifier = resolvedBundle
            }
            if copy.appName.isEmpty { copy.appName = resolvedAppName }
            return copy
          }
          state.windowsByApp[pid] = merged
          enriched = merged
        }
        let reread = state.stale.remove(pid) != nil
        return (enriched, reread, resolvedBundle)
      }
    if outcome.shouldReread {
      readCatalogApp(pid)
    }
    guard let installed = outcome.installed, !screens.isEmpty else { return }
    let active = installed.filter { $0.isActiveOnScreens(screens) }
    queue.async { [weak self] in
      self?.installNavigationWindows(
        active, pid: pid, bundleID: outcome.resolvedBundleID, screens: screens)
    }
  }

  /// Off main: `NSRunningApplication` reads atomically and the icon is rendered
  /// once, at the size a switcher row draws it on a Retina display.
  static func loadAppInfo(pid: pid_t) -> AppInfo? {
    guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
    var rect = CGRect(x: 0, y: 0, width: 40, height: 40)
    return AppInfo(
      name: app.localizedName ?? app.bundleIdentifier ?? "",
      icon: app.icon?.cgImage(forProposedRect: &rect, context: nil, hints: nil))
  }

  /// Single-pass Accessibility reader for one app: reads `kAXWindows` plus
  /// remembered off-Space windows, one batched 7-attribute IPC per window.
  static func readCatalogWindows(
    pid: pid_t, remembered: [AXUIElement], primaryHeight: CGFloat?
  ) -> [NavigationWindow]? {
    let app = AXApp.make(pid: pid, messagingTimeout: 1)
    var raw: CFTypeRef?
    let listed: [AXUIElement]
    switch AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) {
    case .success: listed = raw as? [AXUIElement] ?? []
    case .noValue, .attributeUnsupported: listed = []
    default: return nil
    }
    return catalogWindows(
      pid: pid, listed: listed, remembered: remembered,
      read: { WindowMover.readCatalogWindow($0, primaryHeight: primaryHeight) })
  }

  /// Pure builder converting listed + remembered AX elements into cataloged
  /// `NavigationWindow` entries. Returns `nil` as soon as one element goes
  /// unanswered so a busy app keeps its last good windows without stalling the
  /// build queue one timeout per window.
  static func catalogWindows(
    pid: pid_t,
    bundleIdentifier: String? = nil,
    appName: String = "",
    listed: [AXUIElement],
    remembered: [AXUIElement],
    read: (AXUIElement) -> WindowMover.CatalogWindowAnswer
  ) -> [NavigationWindow]? {
    var windows: [NavigationWindow] = []
    var seen = Set<WindowKey>()
    for (element, isListed) in listed.map({ ($0, true) }) + remembered.map({ ($0, false) }) {
      let key = WindowKey(pid: pid, window: element)
      guard seen.insert(key).inserted else { continue }
      switch read(element) {
      case .window(let window) where window.switchable:
        windows.append(
          NavigationWindow(
            key: key, bundleIdentifier: bundleIdentifier, appName: appName,
            title: window.title, windowNumber: window.windowNumber, frame: window.frame,
            role: window.role, subrole: window.subrole, isMinimized: window.minimized,
            onActiveSpace: isListed || window.minimized))
      case .window, .gone:
        continue
      case .unresponsive:
        return nil
      }
    }
    return windows
  }

  // MARK: - Navigation focus

  func focusWindow(_ direction: WindowFocusDirection, targetPID: pid_t) {
    queue.async { [weak self] in
      guard let self, let source = self.focusedWindowKey, source.pid == targetPID else { return }
      let fallbackFocus: () -> Void = { [weak self] in
        guard let self else { return }
        self.queue.async { [weak self] in
          guard let self else { return }
          guard
            let selected = WindowFocusPlanner.nearest(
              direction, from: source, in: self.sortedNavigationCandidates())
          else { return }
          self.raiseNavigationWindow(selected)
        }
      }
      // Tier 3 (unified `ctrl+w h/j/k/l`): when the `tiling` plugin manages
      // `source`, delegate to `tiling.v1` `focus_directional` and fall back to
      // nearest visible window if at the boundary.
      if let hostWindows = self.hostWindows,
        hostWindows.isOwnerActive,
        hostWindows.isManaged(source),
        let route = self.onRouteTilingFocusDirectional
      {
        route(hostWindows.windowID(for: source), direction, fallbackFocus)
        return
      }
      fallbackFocus()
    }
  }

  func focusWindow(cycle: WindowFocusCycle, targetPID: pid_t, zOrder: [WindowFocusZEntry]) {
    queue.async { [weak self] in
      guard let self, let source = self.focusedWindowKey, source.pid == targetPID else { return }
      let catalog = self.zOrderedCatalog(zOrder: zOrder)
      guard
        let selected = WindowFocusPlanner.cycle(
          cycle, from: source, ordered: catalog.ordered, frames: catalog.frames)
      else { return }
      self.raiseNavigationWindow(selected)
    }
  }

  func focusFrontmostWindow(
    onScreen identity: String, screens: [WindowScreenLayout], zOrder: [WindowFocusZEntry]
  ) {
    queue.async { [weak self] in
      guard let self else { return }
      let catalog = self.zOrderedCatalog(zOrder: zOrder)
      guard
        let selected = WindowFocusPlanner.frontmost(
          onScreen: identity, screens: screens, ordered: catalog.ordered, frames: catalog.frames)
      else {
        FlashLog.debug("[screens] focus no_window display=\(identity)")
        return
      }
      self.raiseNavigationWindow(selected)
    }
  }

  func focusAppWindow(_ cycle: WindowAppCycle, targetPID: pid_t, zOrder: [WindowFocusZEntry]) {
    queue.async { [weak self] in
      guard let self, let source = self.focusedWindowKey, source.pid == targetPID else { return }
      let catalog = self.zOrderedCatalog(zOrder: zOrder, pid: targetPID)
      guard
        let run = WindowFocusPlanner.appCycle(
          cycle, focused: source, ordered: catalog.ordered, run: self.appCycleRun)
      else { return }
      self.appCycleRun = run
      self.raiseNavigationWindow(run.selected)
    }
  }

  enum SwitcherAXAction {
    case close
    case minimize(Bool)
  }

  func performSwitcherWindowAction(_ action: SwitcherAXAction, pid: pid_t, window: AXUIElement) {
    queue.async { [weak self] in
      AXUIElementSetMessagingTimeout(window, AXApp.defaultMessagingTimeout)
      switch action {
      case .close:
        var rawButton: CFTypeRef?
        guard
          AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &rawButton)
            == .success,
          let rawButton, CFGetTypeID(rawButton) == AXUIElementGetTypeID()
        else { return }
        let button = rawButton as! AXUIElement
        _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
        self?.windowsMayHaveChanged(pid: pid)
      case .minimize(let minimized):
        _ = AXUIElementSetAttributeValue(
          window, kAXMinimizedAttribute as CFString, minimized as CFBoolean)
        self?.windowsMayHaveChanged(pid: pid)
      }
    }
  }

  func focusSwitcherWindow(
    pid: pid_t, window: AXUIElement, completion: @escaping (Bool) -> Void
  ) {
    let deliver = MainQueueCompletion(completion)
    queue.async {
      let raised = WindowMover.raiseSwitcherWindow(window, pid: pid)
      deliver.deliver { raised }
    }
  }

  func readFocusedWindowFullScreen(pid: pid_t, completion: @escaping (Bool?) -> Void) {
    let deliver = MainQueueCompletion(completion)
    queue.async {
      let fullScreen = WindowMover.focusedWindowIsFullScreen(pid: pid)
      deliver.deliver { fullScreen }
    }
  }

  private func sortedNavigationCandidates() -> [WindowFocusCandidate<WindowKey>] {
    navigationWindows.values.filter { !(hostWindows?.isParked($0.key) ?? false) }.sorted {
      if $0.key.pid != $1.key.pid { return $0.key.pid < $1.key.pid }
      if $0.frame.minX != $1.frame.minX { return $0.frame.minX < $1.frame.minX }
      return $0.frame.minY < $1.frame.minY
    }.map { WindowFocusCandidate(id: $0.key, frame: $0.frame) }
  }

  private func zOrderedCatalog(
    zOrder: [WindowFocusZEntry], pid filterPID: pid_t? = nil
  ) -> (ordered: [WindowKey], frames: [WindowKey: CGRect]) {
    let candidates = sortedNavigationCandidates().filter {
      filterPID == nil || $0.id.pid == filterPID
    }
    return (
      WindowFocusPlanner.zOrdered(candidates, zOrder: zOrder) { $0.pid },
      Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0.frame) })
    )
  }

  private func raiseNavigationWindow(_ selected: WindowKey) {
    guard navigationWindows[selected] != nil else { return }
    WindowMover.raiseWindow(selected.window, pid: selected.pid)
  }

  /// AX window reader for stranded-window display recovery (all subroles).
  private func loadRecoveryWindows(
    pid: pid_t, primaryHeight: CGFloat, accept: (CGRect) -> Bool
  ) -> [NavigationWindow]? {
    let axApp = AXApp.make(pid: pid)
    AXUIElementSetMessagingTimeout(axApp, 1)
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &raw) == .success,
      let windows = raw as? [AXUIElement]
    else { return nil }
    return windows.compactMap { window in
      AXUIElementSetMessagingTimeout(window, 1)
      guard
        let geometry = WindowMover.readWindowGeometry(
          window: window, primaryHeight: primaryHeight, subroles: nil),
        !geometry.minimized, accept(geometry.frame)
      else { return nil }
      return NavigationWindow(
        key: WindowKey(pid: pid, window: window), frame: geometry.frame, subrole: geometry.subrole)
    }
  }

  private func installNavigationWindows(
    _ snapshot: [NavigationWindow], pid: pid_t, bundleID: String?, screens: [WindowScreenLayout]
  ) {
    guard !terminatedPIDs.contains(pid), Self.isProcessAlive(pid) else { return }
    if let bundleID { bundleIDs[pid] = bundleID }
    let previous = navigationWindows.filter { $0.key.pid == pid }
    navigationWindows = navigationWindows.filter { $0.key.pid != pid }
    for candidate in snapshot {
      let fresh =
        previous[candidate.key].flatMap {
          $0.updatedAt.uptimeNanoseconds > candidate.updatedAt.uptimeNanoseconds ? $0 : nil
        } ?? candidate
      navigationWindows[candidate.key] = fresh
      applyPlacementRule(for: candidate.key, screens: screens)
      adoptCatalogedLayout(fresh, screens: screens)
    }
    emitWindowCatalogSnapshot(snapshot)
  }

  private func adoptCatalogedLayout(_ candidate: NavigationWindow, screens: [WindowScreenLayout]) {
    let key = candidate.key
    guard hostWindows?.isOwnerActive != true, tracked[key] == nil, !sessionSuspended,
      currentScreens == screens,
      !isWithinGracePeriod(key),
      let intent = WindowLayoutIntent.observed(
        frame: candidate.frame, screens: screens, existing: nil, declared: declaredLayouts)
    else { return }
    storeTracked(key, intent: intent, authored: false)
  }

  // MARK: - Observed window events & placement rules

  func observedWindowEvent(
    pid: pid_t, window: AXUIElement?, notification: String,
    statusBarReservesSpace: Bool, statusBarMonitor: Config.StatusBar.Monitor
  ) {
    let screens = screenLayoutsProvider(statusBarReservesSpace, statusBarMonitor)
    let capturedBundle = Self.bundleIDOnMain(for: pid)
    if !screens.isEmpty {
      catalogState.withLock { state in
        state.latestScreens = screens
        if let capturedBundle { state.bundleIDs[pid] = capturedBundle }
      }
    }
    if Self.windowCatalogNotifications.contains(notification) {
      windowsMayHaveChanged(pid: pid)
    }
    queue.async { [weak self] in
      guard let self, !screens.isEmpty else { return }
      self.recordBundleID(capturedBundle, for: pid)
      if let window {
        let key = WindowKey(pid: pid, window: window)
        if notification == kAXUIElementDestroyedNotification as String {
          self.navigationWindows.removeValue(forKey: key)
          self.ruleChecks.forget(key)
          self.emitWindowRemoved(key, reason: "destroyed")
        } else if notification == kAXWindowMiniaturizedNotification as String {
          self.emitWindowRemoved(key, reason: "minimized")
        }
      }
      if notification == kAXWindowCreatedNotification as String, let window {
        self.applyPlacementRule(for: WindowKey(pid: pid, window: window), screens: screens)
      }
    }
  }

  private func applyPlacementRule(for key: WindowKey, screens: [WindowScreenLayout]) {
    guard hostWindows?.isOwnerActive != true, !windowRules.isEmpty, !sessionSuspended,
      !screens.isEmpty
    else { return }
    let bundleID = bundleIDs[key.pid]
    let cataloged = navigationWindows[key]
    let cachedAppName =
      (cataloged?.appName.isEmpty == false ? cataloged?.appName : nil)
      ?? catalogState.withLock { $0.apps[key.pid]?.name }
    guard
      let rule = ruleChecks.rule(
        for: key, in: windowRules, bundleID: bundleID, appName: cachedAppName,
        role: {
          cataloged?.role ?? WindowMover.readString(key.window, attribute: kAXRoleAttribute)
        },
        subrole: {
          cataloged?.subrole ?? WindowMover.readString(key.window, attribute: kAXSubroleAttribute)
        },
        title: {
          if let title = cataloged?.title, !title.isEmpty { return title }
          return WindowMover.readString(key.window, attribute: kAXTitleAttribute)
        }),
      let move = rule.move
    else { return }
    guard
      let result = WindowMover.move(
        move, targetPID: key.pid, bundleIdentifier: bundleID, screens: screens,
        window: key.window,
        existingLayout: { [weak self] in
          self?.tracked[WindowKey(pid: key.pid, window: $0)]?.intent.layout
        })
    else { return }
    ruleChecks.applied(key)
    if var updated = navigationWindows[key],
      let primaryHeight = WindowMover.primaryHeight(in: screens),
      let frame = WindowMover.readWindowFrameInNSCoords(
        window: key.window, primaryHeight: primaryHeight)
    {
      updated.frame = frame
      updated.updatedAt = .now()
      navigationWindows[key] = updated
      updateCatalogFrame(frame, for: key)
    }
    if let layout = result.layout {
      storeTracked(
        key, intent: WindowLayoutIntent(layout: layout, placedOn: result.screen), authored: true)
    }
  }

  func observedWindowFrameChange(
    pid: pid_t, window: AXUIElement, frame: CGRect, notification: String,
    statusBarReservesSpace: Bool, statusBarMonitor: Config.StatusBar.Monitor
  ) {
    let screens = screenLayoutsProvider(statusBarReservesSpace, statusBarMonitor)
    let capturedBundle = Self.bundleIDOnMain(for: pid)
    queue.async { [weak self] in
      guard let self else { return }
      self.recordBundleID(capturedBundle, for: pid)
      let key = WindowKey(pid: pid, window: window)
      if notification == kAXUIElementDestroyedNotification as String {
        self.removeKeyState(key)
        return
      }
      if var cataloged = self.navigationWindows[key] {
        cataloged.frame = frame
        cataloged.updatedAt = .now()
        self.navigationWindows[key] = cataloged
        self.updateCatalogFrame(frame, for: key)
      }
      guard self.currentScreens == screens, !self.sessionSuspended,
        !self.pendingRestoreKeys.contains(key), !self.isWithinGracePeriod(key)
      else { return }
      self.selfAuthoredChangesUntil.removeValue(forKey: key)
      if self.hostWindows?.isManaged(key) == true {
        self.scheduleTilingSettle(
          key, resized: notification == kAXWindowResizedNotification as String)
        return
      }
      self.recordObservedLayout(key: key, frame: frame, screens: screens)
    }
  }

  func observedFocusedWindow(
    pid: pid_t, window: AXUIElement,
    statusBarReservesSpace: Bool, statusBarMonitor: Config.StatusBar.Monitor
  ) {
    let screens = screenLayoutsProvider(statusBarReservesSpace, statusBarMonitor)
    let capturedBundle = Self.bundleIDOnMain(for: pid)
    if !screens.isEmpty {
      catalogState.withLock { state in
        state.latestScreens = screens
        if let capturedBundle { state.bundleIDs[pid] = capturedBundle }
      }
    }
    queue.async { [weak self] in
      guard let self, let primaryHeight = WindowMover.primaryHeight(in: screens) else { return }
      self.recordBundleID(capturedBundle, for: pid)
      let key = WindowKey(pid: pid, window: window)
      self.focusedWindowKey = key
      self.appCycleRun = self.appCycleRun?.observing(key)
      if self.currentScreens.isEmpty { self.currentScreens = screens }
      guard self.currentScreens == screens else {
        self.emitWindowFocused(key: key, cataloged: self.navigationWindows[key])
        return
      }
      let read: WindowMover.CatalogWindowRead?
      if case .window(let value) = WindowMover.readCatalogWindow(
        window, primaryHeight: primaryHeight), value.switchable
      {
        read = value
      } else {
        read = nil
      }
      var activeCataloged: NavigationWindow? = self.navigationWindows[key]
      if let read {
        let appName = self.catalogState.withLock { $0.apps[pid]?.name } ?? ""
        let cataloged = NavigationWindow(
          key: key, bundleIdentifier: self.bundleIDs[pid], appName: appName,
          title: read.title, windowNumber: read.windowNumber, frame: read.frame,
          role: read.role, subrole: read.subrole, isMinimized: read.minimized,
          onActiveSpace: true)
        self.upsertCatalogWindow(cataloged)
        if cataloged.isActiveOnScreens(screens) {
          self.navigationWindows[key] = cataloged
          activeCataloged = cataloged
        }
      }
      self.emitWindowFocused(key: key, cataloged: activeCataloged)
      if self.pendingRestoreKeys.contains(key), !self.sessionSuspended,
        let layout = self.tracked[key]
      {
        let bundleSnapshot = self.bundleIDs
        self.recoveryQueue.async { [weak self] in
          guard let self else { return }
          let results = self.executeRestoreTracked(
            [(key, layout)], using: screens, bundleIDs: bundleSnapshot, token: nil)
          self.queue.async { [weak self] in
            self?.commitRestoreResults(results, considered: 1, dropped: 0)
          }
        }
        return
      }
      guard !self.isWithinGracePeriod(key), let frame = read?.frame,
        frame.width > 0, frame.height > 0
      else { return }
      self.selfAuthoredChangesUntil.removeValue(forKey: key)
      self.recordObservedLayout(key: key, frame: frame, screens: screens)
      self.applyPlacementRule(for: key, screens: screens)
    }
  }

  private func recordObservedLayout(
    key: WindowKey, frame: CGRect, screens: [WindowScreenLayout], home: String? = nil
  ) {
    guard hostWindows?.isManaged(key) != true else { return }
    guard
      let intent = WindowLayoutIntent.observed(
        frame: frame, screens: screens, existing: tracked[key]?.intent,
        declared: declaredLayouts, home: home)
    else {
      tracked.removeValue(forKey: key)
      return
    }
    storeTracked(key, intent: intent, authored: false)
  }

  // MARK: - Display-change recovery (PollScheduler + recoveryQueue)

  func setSessionSuspended(
    _ suspended: Bool, statusBarReservesSpace: Bool, statusBarMonitor: Config.StatusBar.Monitor,
    beforeRecoveryPass: (() -> Void)? = nil,
    afterRecoveryPass: (([WindowScreenLayout]) -> Void)? = nil
  ) {
    recoveryControl.withLock { $0.sessionSuspended = suspended }
    let resumeRecovery = MainQueueCompletion<Void> { [weak self] _ in
      self?.screenParametersDidChange(
        statusBarReservesSpace: statusBarReservesSpace, statusBarMonitor: statusBarMonitor,
        beforeRecoveryPass: beforeRecoveryPass, afterRecoveryPass: afterRecoveryPass)
    }
    queue.async { [weak self] in
      guard let self, self.sessionSuspended != suspended else { return }
      self.sessionSuspended = suspended
      let displaysChanged =
        self.suspendedTopologyBaseline.map { $0 != self.currentScreens } ?? false
      guard !suspended, !self.pendingRestoreKeys.isEmpty || displaysChanged else {
        if !suspended { self.suspendedTopologyBaseline = nil }
        return
      }
      FlashLog.debug(
        "[placement] session_resumed pending=\(self.pendingRestoreKeys.count) "
          + "displays_changed=\(displaysChanged)")
      resumeRecovery.deliver { () }
    }
  }

  func screenParametersDidChange(
    statusBarReservesSpace: Bool, statusBarMonitor: Config.StatusBar.Monitor,
    forceRecovery: Bool = true, beforeRecoveryPass: (() -> Void)? = nil,
    afterRecoveryPass: (([WindowScreenLayout]) -> Void)? = nil
  ) {
    let provider = screenLayoutsProvider
    scheduleScreenRecovery(
      initialScreens: provider(statusBarReservesSpace, statusBarMonitor),
      forceRecovery: forceRecovery,
      settledScreens: {
        beforeRecoveryPass?()
        return provider(statusBarReservesSpace, statusBarMonitor)
      },
      afterRecoveryPass: afterRecoveryPass)
  }

  func screenParametersDidChange(
    screens: [WindowScreenLayout], afterRecoveryPass: (([WindowScreenLayout]) -> Void)? = nil
  ) {
    scheduleScreenRecovery(
      initialScreens: screens, forceRecovery: false, settledScreens: { screens },
      afterRecoveryPass: afterRecoveryPass)
  }

  private func scheduleScreenRecovery(
    initialScreens: [WindowScreenLayout], forceRecovery: Bool,
    settledScreens: @escaping () -> [WindowScreenLayout],
    afterRecoveryPass: (([WindowScreenLayout]) -> Void)?
  ) {
    let callbacks = RecoveryCallbacks(
      settledScreens: settledScreens, afterRecoveryPass: afterRecoveryPass)
    queue.async { [weak self] in
      guard let self else { return }
      if self.sessionSuspended, self.suspendedTopologyBaseline == nil, !self.currentScreens.isEmpty
      {
        self.suspendedTopologyBaseline = self.currentScreens
      }
      let previousScreens =
        self.sessionSuspended
        ? self.currentScreens : self.suspendedTopologyBaseline ?? self.currentScreens
      if !self.sessionSuspended { self.suspendedTopologyBaseline = nil }
      if !initialScreens.isEmpty {
        self.currentScreens = initialScreens
        self.catalogState.withLock { $0.latestScreens = initialScreens }
      }
      guard !previousScreens.isEmpty, !initialScreens.isEmpty,
        forceRecovery || previousScreens != initialScreens
      else { return }

      FlashLog.debug(
        "[placement] screen_change screens=\(initialScreens.count) tracked=\(self.tracked.count) "
          + "usable=\(initialScreens.map { NSStringFromRect($0.usableFrame) }.joined(separator: " "))"
      )
      let now = DispatchTime.now()
      if now >= self.screenChangeActiveUntil {
        self.screenChangeKeys = Set(self.tracked.keys)
        self.screenChangeBaseline = previousScreens
        self.screenChangeTopologyChanged = previousScreens != initialScreens
      } else {
        self.screenChangeKeys.formUnion(self.tracked.keys)
        if previousScreens != initialScreens { self.screenChangeTopologyChanged = true }
      }
      self.screenChangeActiveUntil =
        now + .milliseconds((self.screenRecoveryDelaysMs.last ?? 0) + Self.authoredChangeGraceMs)
      let topologyChanged = self.screenChangeTopologyChanged
      let token = self.recoveryControl.withLock { control -> UInt64 in
        control.token &+= 1
        control.topologyChanged = topologyChanged
        return control.token
      }
      self.screenChangeGeneration = token
      let session = RecoverySession(
        token: token, startedAtMs: PollScheduler.continuousNowMs(), callbacks: callbacks)
      DispatchQueue.main.async { [weak self] in self?.armScreenRecoveryPass(0, session: session) }
    }
  }

  /// Main-queue-only: arms pass `index` on `PollScheduler`, skipping
  /// `settledScreens()` when superseded so stale generations do zero main work.
  private func armScreenRecoveryPass(_ index: Int, session: RecoverySession) {
    guard recoveryControl.withLock({ $0.token == session.token }) else { return }
    guard screenRecoveryDelaysMs.indices.contains(index) else {
      queue.async { [weak self] in
        guard let self, self.screenChangeGeneration == session.token else { return }
        self.screenChangeKeys.removeAll()
      }
      return
    }
    let scheduledMs = screenRecoveryDelaysMs[index]
    let delayMs =
      index == 0
      ? scheduledMs
      : max(0, scheduledMs - max(0, PollScheduler.continuousNowMs() - session.startedAtMs))
    screenRecoveryDeadline.arm(
      afterMs: delayMs, priority: scheduledMs <= 250 ? .high : .normal
    ) { [weak self] in
      guard let self else { return }
      let control = self.recoveryControl.withLock { $0 }
      guard control.token == session.token else { return }
      let screens = session.settledScreens()
      let apps =
        (!screens.isEmpty && !control.sessionSuspended && control.topologyChanged)
        ? Self.snapshotRegularAppsOnMain(from: self.recoveryApplications()) : []
      self.runRecoveryPass(index, session: session, screens: screens, apps: apps)
    }
  }

  private func runRecoveryPass(
    _ index: Int, session: RecoverySession, screens: [WindowScreenLayout],
    apps: [RunningAppSnapshot]
  ) {
    let isLastPass = index == screenRecoveryDelaysMs.count - 1
    queue.async { [weak self] in
      guard let self, self.screenChangeGeneration == session.token else { return }
      @Sendable func finishPass(notify: Bool) {
        if isLastPass { self.screenChangeKeys.removeAll() }
        DispatchQueue.main.async { [weak self] in
          if notify { session.afterRecoveryPass?(screens) }
          if !isLastPass { self?.armScreenRecoveryPass(index + 1, session: session) }
        }
      }
      guard !screens.isEmpty else {
        finishPass(notify: false)
        return
      }
      self.currentScreens = screens
      self.catalogState.withLock { $0.latestScreens = screens }
      self.emitScreensChanged(screens)
      if self.sessionSuspended {
        if !self.screenChangeKeys.isEmpty {
          self.pendingRestoreKeys.formUnion(
            self.screenChangeKeys.filter { self.tracked[$0] != nil })
          FlashLog.debug(
            "[placement] restore_deferred reason=session_suspended "
              + "pending=\(self.pendingRestoreKeys.count)")
        }
        finishPass(notify: true)
        return
      }

      let keys = self.screenChangeKeys
      var trackedSnapshots: [(WindowKey, TrackedLayout)] = []
      var dropped = 0
      for key in keys {
        if let layout = self.tracked[key] {
          trackedSnapshots.append((key, layout))
        } else {
          self.pendingRestoreKeys.remove(key)
          dropped += 1
        }
      }
      let baseline = self.screenChangeBaseline
      let topologyChanged = self.screenChangeTopologyChanged
      let excludedKeys = Set(self.tracked.keys).union(self.hostWindows?.allManagedKeys ?? [])
      var bundleSnapshot = self.bundleIDs
      for app in apps {
        if let bundle = app.bundleID { bundleSnapshot[app.pid] = bundle }
      }
      let snapshotsToRestore = trackedSnapshots
      let droppedCount = dropped
      let resolvedBundles = bundleSnapshot

      self.recoveryQueue.async { [weak self] in
        guard let self else { return }
        let restores = self.executeRestoreTracked(
          snapshotsToRestore, using: screens, bundleIDs: resolvedBundles, token: session.token)
        let fits =
          topologyChanged
          ? self.executeFitStranded(
            previous: baseline, current: screens, apps: apps, excluded: excludedKeys,
            token: session.token) : []
        self.queue.async { [weak self] in
          guard let self else { return }
          if !keys.isEmpty {
            self.commitRestoreResults(restores, considered: keys.count, dropped: droppedCount)
          }
          self.commitStrandedFits(fits, previous: baseline, current: screens)
          guard self.screenChangeGeneration == session.token else { return }
          finishPass(notify: true)
        }
      }
    }
  }

  /// Runs on `recoveryQueue`: one batched `readWindowGeometry` IPC per window,
  /// zero AppKit calls.
  private func executeRestoreTracked(
    _ snapshots: [(WindowKey, TrackedLayout)], using screens: [WindowScreenLayout],
    bundleIDs: [pid_t: String], token: UInt64?
  ) -> [RestoreResult] {
    guard !snapshots.isEmpty, let primaryHeight = WindowMover.primaryHeight(in: screens) else {
      return []
    }
    var results: [RestoreResult] = []
    results.reserveCapacity(snapshots.count)
    for (key, snapshot) in snapshots {
      if let token, !recoveryControl.withLock({ $0.token == token && !$0.sessionSuspended }) {
        break
      }
      var layout = snapshot
      guard Self.isProcessAlive(key.pid) else {
        results.append(
          RestoreResult(
            key: key, revision: layout.revision, intent: layout.intent, outcome: .unreadable,
            dead: true))
        continue
      }
      let bundleID = layout.bundleID ?? bundleIDs[key.pid]
      let outcome = GeckoAccessibility.withWindowManagement(
        pid: key.pid, bundleIdentifier: bundleID, app: AXApp.make(pid: key.pid)
      ) { axApp, prepareGeometry -> RestoreOutcome in
        guard
          let geometry = WindowMover.readWindowGeometry(
            window: key.window, primaryHeight: primaryHeight, subroles: nil)
        else { return .unreadable }
        if geometry.minimized { return .minimized }
        guard let plan = layout.intent.recoveryPlan(currentFrame: geometry.frame, screens: screens)
        else { return .unreadable }
        layout.intent.recovered(on: plan.screen)
        guard !WindowMover.framesMatchPlacement(geometry.frame, plan.frame) else {
          return .alreadyCorrect
        }
        let startedAt = DispatchTime.now()
        prepareGeometry()
        let applied = WindowMover.apply(
          rect: plan.frame, toWindow: key.window, axApp: axApp, primaryHeight: primaryHeight,
          bundleIdentifier: bundleID, from: geometry.frame, within: plan.screen.usableFrame)
        let elapsedMs = WindowMover.elapsedMs(since: startedAt)
        if elapsedMs >= 100 {
          FlashLog.warn(
            "[placement] slow restore pid=\(key.pid) "
              + "layout=\(WindowMover.description(of: layout.intent.layout)) "
              + "elapsed_ms=\(Int(elapsedMs.rounded()))")
        }
        switch applied.outcome {
        case .converged: return .restored
        case .refused: return .refused
        case .unreadable: return .unreadable
        }
      }
      results.append(
        RestoreResult(
          key: key, revision: layout.revision, intent: layout.intent, outcome: outcome, dead: false)
      )
    }
    return results
  }

  /// Runs on `recoveryQueue`: rescales untracked windows left off the displays.
  private func executeFitStranded(
    previous: [WindowScreenLayout], current: [WindowScreenLayout],
    apps: [RunningAppSnapshot], excluded: Set<WindowKey>, token: UInt64
  ) -> [(key: WindowKey, originalFrame: CGRect, fittedFrame: CGRect)] {
    guard !apps.isEmpty, let primaryHeight = WindowMover.primaryHeight(in: current) else {
      return []
    }
    var fitted: [(key: WindowKey, originalFrame: CGRect, fittedFrame: CGRect)] = []
    for app in apps {
      guard recoveryControl.withLock({ $0.token == token && !$0.sessionSuspended }) else { break }
      guard
        let windows = loadRecoveryWindows(
          pid: app.pid, primaryHeight: primaryHeight, accept: { $0.width > 1 && $0.height > 1 })
      else { continue }
      let axApp = AXApp.make(pid: app.pid)
      for candidate in windows where !excluded.contains(candidate.key) {
        guard let frame = WindowMover.relocatedFrame(candidate.frame, from: previous, to: current)
        else { continue }
        let outcome = GeckoAccessibility.withWindowManagement(
          pid: app.pid, bundleIdentifier: app.bundleID, app: axApp, needsWake: false
        ) { axApp, prepareGeometry in
          prepareGeometry()
          return WindowMover.apply(
            rect: frame, toWindow: candidate.key.window, axApp: axApp, primaryHeight: primaryHeight,
            bundleIdentifier: app.bundleID, from: candidate.frame,
            within: WindowMover.screenContaining(frame: frame, screens: current)?.usableFrame
              ?? frame
          ).outcome
        }
        if outcome == .converged { fitted.append((candidate.key, candidate.frame, frame)) }
      }
    }
    return fitted
  }

  private func commitRestoreResults(
    _ results: [RestoreResult], considered: Int, dropped initialDropped: Int
  ) {
    var counts: [RestoreOutcome: Int] = [:]
    var dropped = initialDropped
    for result in results {
      if result.dead {
        tracked.removeValue(forKey: result.key)
        selfAuthoredChangesUntil.removeValue(forKey: result.key)
        pendingRestoreKeys.remove(result.key)
        dropped += 1
        continue
      }
      counts[result.outcome, default: 0] += 1
      markSelfAuthored(result.key)
      guard var current = tracked[result.key], current.revision == result.revision else { continue }
      if result.outcome == .unreadable || result.outcome == .minimized {
        pendingRestoreKeys.insert(result.key)
      } else {
        pendingRestoreKeys.remove(result.key)
      }
      current.intent = result.intent
      tracked[result.key] = current
    }
    FlashLog.debug(
      "[placement] restore_pass considered=\(considered) restored=\(counts[.restored] ?? 0) "
        + "already_correct=\(counts[.alreadyCorrect] ?? 0) refused=\(counts[.refused] ?? 0) "
        + "unreadable=\(counts[.unreadable] ?? 0) minimized=\(counts[.minimized] ?? 0) "
        + "untracked=\(dropped) pending=\(pendingRestoreKeys.count)")
  }

  private func commitStrandedFits(
    _ fits: [(key: WindowKey, originalFrame: CGRect, fittedFrame: CGRect)],
    previous: [WindowScreenLayout], current: [WindowScreenLayout]
  ) {
    guard !fits.isEmpty else { return }
    for fit in fits {
      markSelfAuthored(fit.key)
      guard tracked[fit.key] == nil, hostWindows?.isManaged(fit.key) != true else { continue }
      let departed = WindowMover.screenOwning(frame: fit.originalFrame, screens: previous).flatMap {
        screen in current.contains { $0.identity == screen.identity } ? nil : screen.identity
      }
      recordObservedLayout(key: fit.key, frame: fit.fittedFrame, screens: current, home: departed)
    }
    FlashLog.debug("[placement] fit_stranded count=\(fits.count)")
  }

  // MARK: - Host window plugin HAL (`host.windows` + `core:windows.*` / `core:screens.changed`)

  func listHostWindows(
    hostWindows: HostWindows,
    completion: @escaping ([ProtocolV1.HostWindowEntry], UInt64?) -> Void
  ) {
    let deliver = MainQueueCompletion(completion)
    queue.async { [weak self] in
      guard let self else {
        deliver.deliver { ([], nil) }
        return
      }
      let entries = self.navigationWindows.values.sorted {
        if $0.key.pid != $1.key.pid { return $0.key.pid < $1.key.pid }
        if $0.frame.minX != $1.frame.minX { return $0.frame.minX < $1.frame.minX }
        return $0.frame.minY < $1.frame.minY
      }.map { hostWindows.wireEntry($0) }
      let focusedID = self.focusedWindowKey.map { hostWindows.windowID(for: $0) }
      deliver.deliver { (entries, focusedID) }
    }
  }

  func windowRulesSnapshot(completion: @escaping ([ProtocolV1.HostWindowRule]) -> Void) {
    let deliver = MainQueueCompletion(completion)
    queue.async { [weak self] in
      let rules = self?.windowRules.map(HostWindows.wireRule) ?? []
      deliver.deliver { rules }
    }
  }

  func applyHostWindowBatch(
    pluginID: String,
    ops: [ProtocolV1.HostWindowBatchOp],
    hostWindows: HostWindows,
    completion: @escaping (Bool) -> Void
  ) {
    let deliver = MainQueueCompletion(completion)
    queue.async { [weak self] in
      guard let self else {
        deliver.deliver { false }
        return
      }
      guard let primaryHeight = WindowMover.primaryHeight(in: self.currentScreens) else {
        deliver.deliver { false }
        return
      }
      let fallbackScreen =
        self.currentScreens.first(where: { $0.frame.origin == .zero }) ?? self.currentScreens.first
      for op in ops {
        guard let key = hostWindows.windowKey(for: op.windowID) else { continue }
        if op.park {
          guard let px = op.parkX, let py = op.parkY else { continue }
          let restoreFrame =
            self.navigationWindows[key]?.frame
            ?? WindowMover.readWindowFrameInNSCoords(
              window: key.window, primaryHeight: primaryHeight)
            ?? fallbackScreen.map {
              $0.usableFrame.insetBy(dx: $0.usableFrame.width / 6, dy: $0.usableFrame.height / 6)
            }
            ?? CGRect(x: 100, y: 100, width: 800, height: 600)
          hostWindows.recordParked(pluginID: pluginID, key: key, restoreFrame: restoreFrame)
          self.applyPark(key, topLeft: CGPoint(x: px, y: py), primaryHeight: primaryHeight)
        } else if let wireFrame = op.frame {
          let frame = HostWindows.cgRect(wireFrame)
          let bounds =
            op.bounds.map(HostWindows.cgRect)
            ?? WindowMover.screenOwning(frame: frame, screens: self.currentScreens)?.usableFrame
            ?? fallbackScreen?.usableFrame ?? frame
          hostWindows.clearParked(pluginID: pluginID, key: key)
          self.applyManagedFrame(frame, to: key, within: bounds, primaryHeight: primaryHeight)
        }
      }
      deliver.deliver { true }
    }
  }

  func raiseHostWindow(
    windowID: UInt64,
    switcher: Bool,
    hostWindows: HostWindows,
    completion: @escaping (Bool) -> Void
  ) {
    let deliver = MainQueueCompletion(completion)
    queue.async {
      guard let key = hostWindows.windowKey(for: windowID) else {
        deliver.deliver { false }
        return
      }
      if switcher {
        let raised = WindowMover.raiseSwitcherWindow(key.window, pid: key.pid)
        deliver.deliver { raised }
      } else {
        WindowMover.raiseWindow(key.window, pid: key.pid)
        deliver.deliver { true }
      }
    }
  }

  /// Crash-safety net invoked by `HostWindows.pluginStopped` / `shutdown()`:
  /// moves every parked window back onto its saved visible frame.
  func unparkHostWindows(
    _ parked: [HostWindows.ParkedWindow],
    synchronousTimeout: TimeInterval? = nil
  ) {
    guard !parked.isEmpty else { return }
    let work: () -> Void = { [weak self] in
      guard let self, let primaryHeight = WindowMover.primaryHeight(in: self.currentScreens) else {
        return
      }
      let main =
        self.currentScreens.first(where: { $0.frame.origin == .zero }) ?? self.currentScreens.first
      for item in parked {
        let bounds =
          WindowMover.screenOwning(frame: item.restoreFrame, screens: self.currentScreens)?
          .usableFrame ?? main?.usableFrame ?? item.restoreFrame
        self.applyManagedFrame(
          item.restoreFrame, to: item.key, within: bounds, primaryHeight: primaryHeight)
      }
    }
    if let timeout = synchronousTimeout {
      let done = DispatchSemaphore(value: 0)
      queue.async {
        work()
        done.signal()
      }
      _ = done.wait(timeout: .now() + timeout)
    } else {
      queue.async(execute: work)
    }
  }

  private func emitWindowCatalogSnapshot(_ snapshot: [NavigationWindow]) {
    guard !snapshot.isEmpty, hasWindowEventListener?(.windowsCatalog) == true,
      let hostWindows
    else { return }
    for win in snapshot { tracked.removeValue(forKey: win.key) }
    onEmitWindowEvent?(
      PluginEvent(
        .windowsCatalog,
        payload: ["windows": snapshot.map { hostWindows.windowPayload($0) }]))
  }

  private func emitWindowFocused(key: WindowKey, cataloged: NavigationWindow?) {
    guard hasWindowEventListener?(.windowsFocused) == true, let hostWindows else { return }
    var payload: [String: Any] =
      cataloged.map { hostWindows.windowPayload($0) } ?? [
        "window_id": hostWindows.windowID(for: key),
        "pid": Int(key.pid),
      ]
    if payload["bundle_id"] == nil, let bundle = bundleIDs[key.pid] {
      payload["bundle_id"] = bundle
    }
    onEmitWindowEvent?(PluginEvent(.windowsFocused, payload: payload))
  }

  private func emitWindowRemoved(_ key: WindowKey, reason: String) {
    guard let hostWindows else { return }
    let id =
      reason == "destroyed"
      ? hostWindows.remove(key: key)
      : hostWindows.existingWindowID(for: key)
    guard let id, hasWindowEventListener?(.windowsRemoved) == true else { return }
    onEmitWindowEvent?(
      PluginEvent(.windowsRemoved, payload: ["window_id": id, "reason": reason]))
  }

  private func emitScreensChanged(_ screens: [WindowScreenLayout]) {
    guard !screens.isEmpty, hasWindowEventListener?(.screensChanged) == true else { return }
    let activeID =
      screens.first(where: { $0.frame.origin == .zero })?.identity
      ?? screens.first?
      .identity
    onEmitWindowEvent?(
      PluginEvent(
        .screensChanged,
        payload: [
          "screens": screens.map { HostWindows.screenPayload($0, activeIdentity: activeID) }
        ]))
  }

  /// Settle a hand drag once the mouse button is up (`core:tiling_settle`),
  /// then emit `core:windows.drag_settled` to window-manager plugins.
  private func scheduleTilingSettle(_ key: WindowKey, resized: Bool) {
    if tilingDragKey != key { tilingDragResized = false }
    tilingDragKey = key
    tilingDragResized = tilingDragResized || resized
    pollScheduler.scheduleOnce("core:tiling_settle", afterMs: 200, priority: .high, on: queue) {
      [weak self] in self?.settleTilingDrag()
    }
  }

  private func settleTilingDrag() {
    guard let key = tilingDragKey, let hostWindows, hostWindows.isManaged(key) else { return }
    if CGEventSource.buttonState(.hidSystemState, button: .left) {
      scheduleTilingSettle(key, resized: false)
      return
    }
    let resized = tilingDragResized
    tilingDragKey = nil
    tilingDragResized = false
    guard let primaryHeight = WindowMover.primaryHeight(in: currentScreens),
      let frame = WindowMover.readWindowFrameInNSCoords(
        window: key.window, primaryHeight: primaryHeight)
    else { return }
    guard hasWindowEventListener?(.windowsDragSettled) == true else { return }
    var payload: [String: Any] = [
      "window_id": hostWindows.windowID(for: key),
      "frame": HostWindows.rectPayload(frame),
      "resized": resized,
    ]
    if !resized,
      let pointer = CGEvent(source: nil).map({
        ScreenPoint<AXSpace>($0.location).toNS(primaryHeight: primaryHeight).cgPoint
      })
    {
      payload["pointer"] = ["x": Double(pointer.x), "y": Double(pointer.y)]
    }
    onEmitWindowEvent?(PluginEvent(.windowsDragSettled, payload: payload))
  }

  func appDidTerminate(pid: pid_t) {
    catalogState.withLock { $0.removeApp(pid) }
    hostWindows?.removePID(pid)
    queue.async { [weak self] in
      guard let self else { return }
      self.terminatedPIDs.insert(pid)
      self.bundleIDs.removeValue(forKey: pid)
      for key in self.tracked.keys where key.pid == pid { self.removeKeyState(key) }
      self.minimizedByFlash.removeAll { $0.pid == pid }
      self.navigationWindows = self.navigationWindows.filter { $0.key.pid != pid }
      self.ruleChecks.forget { $0.pid == pid }
      if self.focusedWindowKey?.pid == pid { self.focusedWindowKey = nil }
    }
  }

  private func applyManagedFrame(
    _ frame: CGRect, to key: WindowKey, within bounds: CGRect, primaryHeight: CGFloat
  ) {
    let bundleID = bundleIDs[key.pid]
    markSelfAuthored(key)
    tracked.removeValue(forKey: key)
    _ = GeckoAccessibility.withWindowManagement(
      pid: key.pid, bundleIdentifier: bundleID, app: AXApp.make(pid: key.pid)
    ) { axApp, prepareGeometry in
      let current =
        WindowMover.readWindowFrameInNSCoords(window: key.window, primaryHeight: primaryHeight)
        ?? frame
      prepareGeometry()
      return WindowMover.apply(
        rect: frame, toWindow: key.window, axApp: axApp, primaryHeight: primaryHeight,
        bundleIdentifier: bundleID, from: current, within: bounds)
    }
    if var cataloged = navigationWindows[key] {
      cataloged.frame = frame
      cataloged.updatedAt = .now()
      navigationWindows[key] = cataloged
      updateCatalogFrame(frame, for: key)
    }
  }

  private func applyPark(_ key: WindowKey, topLeft: CGPoint, primaryHeight: CGFloat) {
    markSelfAuthored(key)
    WindowMover.park(
      window: key.window, pid: key.pid, bundleIdentifier: bundleIDs[key.pid],
      topLeft: topLeft, primaryHeight: primaryHeight)
  }
}

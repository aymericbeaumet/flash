import AppKit
import ApplicationServices
import Carbon.HIToolbox
import FlashCore
import FlashProviders

final class AppDelegate: NSObject, NSApplicationDelegate, OverlayCoordinator {
  var config = Config.default {
    // What the inspector derived from the previous configuration.
    didSet { inspectorConfigCache = nil }
  }
  /// The inspector snapshot's configuration-only parts, built once per
  /// `config` (`inspectorConfigSnapshot()`).
  var inspectorConfigCache: InspectorConfigSnapshot?
  /// When this resident started; the inspector derives uptime from it.
  let runtimeStartedAt = Date()
  let pluginManager = PluginManager()
  /// `[app] keyboard_layout`'s reference table, rebuilt off the key path and
  /// handed to the overlay.
  let keyboardLayoutMonitor = KeyboardLayoutMonitor()
  let wifiInfoProvider = WiFiInfoProvider()
  let statusItemController = StatusItemController()
  /// Cached TCC accessibility grant so `statusItemController.refreshIcon()` on
  /// mode/dictation transitions never performs blocking IPC; refreshed on
  /// launch, config reload, and when the user opens the menu-bar menu.
  var cachedAccessibilityGranted = true
  /// Flat-JSON frecency persistence — keyed by stable item key
  /// (`app.bundle:…`, `url:…`, `command:…`), boost capped below the
  /// smallest `CandidateFinder` match-quality tier so it reorders
  /// within tiers without crossing them. Nil only if the support
  /// directory can't be created (read-only home, missing permission).
  var frecencyStore: FrecencyStore?
  /// Bumped on every keystroke. The scoring queue captures it at
  /// submission time and discards any late DB walk that returns after
  /// the user has typed past the query.
  var registry: SourceRegistry!
  var monitor: AppMonitor!
  var debugServer: DebugServer?
  /// The help server's access token (`HelpAccess`): the private file's, or a
  /// fresh in-memory one inside the test runner or when the file cannot be
  /// written (the page Flash opens then still works until Flash restarts).
  lazy var helpAccessToken: String = {
    guard NSClassFromString("XCTestCase") == nil else { return HelpAccess.newToken() }
    do {
      return try HelpAccess.loadOrCreate()
    } catch {
      FlashLog.error("[debug] help_token_unavailable error=\(error)")
      return HelpAccess.newToken()
    }
  }()
  /// The telemetry store with `[telemetry.receiver]` and
  /// `[telemetry.exporter]`, when enabled; see `TelemetryCoordinator`.
  let telemetry = TelemetryCoordinator()
  /// The notifications only the inspector needs; see `attachDebugServer`.
  var inspectorChangeObservers: InspectorChangeObservers?
  var overlay: OverlayPanel!
  /// Pushes the system appearance to the overlay for `[overlay.dark]`.
  var appearanceObserver: AppearanceObserver?
  var fullScreenPresentationObserver: FullScreenPresentationObserver?
  var statusBarController: FlashStatusBarController?
  /// Desktop widget windows; the status controller evaluates their lines.
  var widgetController: WidgetController?
  /// Last plugin-declared preset set merged into status surfaces.
  var lastAppliedPluginPresets = PluginPresetMerger.Presets()
  /// Native local speech-to-text dictation controller (`[dictation]`).
  var dictationController: DictationController?
  /// Generic host-owned composer paste+submit executor for `host.input`.
  lazy var hostPromptInput = HostPromptInput(owner: self)
  /// Composable runtime module lifecycle coordinator (`FlashModules.swift`).
  let moduleRegistry = ModuleRegistry(installedPluginIDs: {
    PluginRepository.officialPluginIDs()
  })
  /// Whether `overlay.warmPool(count: 128)` has run for the `.hints` module.
  var hintPoolWarmed = false
  /// Latest `[monitors.<name>]` rows pushed by the `monitors` plugin for
  /// Inspector `/api/state["monitors"]`.
  var monitorSnapshotsJSON: [[String: Any]] = []
  /// Demand-gating watches for enabled event monitors so core OS event sources
  /// stay dormant when no monitor subscribes.
  var eventMonitorWatches: [String: EventMonitorWatch] = [:]
  let systemEventObservers = SystemEventObservers()
  /// `.` and the macro registers (`MacroCommands`).
  var macros = MacroState()
  /// A monitor alert held while a confirmation owns the centred alert; shown
  /// when the session ends (`clearHintSessionState`).
  var pendingMonitorAlert: StatusAlert?
  let mainRunLoopStallObserver = MainRunLoopStallObserver()
  var terminalInputMappings: TerminalInputMappingHandler<StatusTerminalInputOrigin>?
  /// The resident's socket (`IPCServer`): nil until launch reaches it, or
  /// when it could not listen.
  var ipcServer: IPCServer?
  /// Which socket clients subscribe to which host events.
  let ipcEvents = IPCEventHub()
  var configSources: [DispatchSourceFileSystemObject] = []
  /// Trailing-edge coalescer for config file events (one reload per burst).
  let configReload = PollDeadline("core:config_reload", priority: .normal, on: .main)
  /// The read of the user's file `config` was parsed from; an event that
  /// leaves its path and bytes unchanged (editor temp/rename dance, `touch`)
  /// is a no-op. Nil until launch loaded it.
  var loadedConfigFile: ConfigLoader.UserFile?
  var autoLaunchReconciled = false
  let mappings = MappingsCoordinator()
  var windowLayoutManager = WindowLayoutManager()
  /// Bumped by every switcher opened and every window it chose, so only the
  /// latest choice activates its app.
  var windowSwitcherFocusGeneration: UInt64 = 0
  /// `WindowLayoutManager` owns AX window placement, directional focus,
  /// display-change recovery, and the `host.windows` HAL.
  /// Per-focused-app effective mapping tables and the one applied; cleared
  /// on config reload and when a plugin's mappings change.
  var effectiveMappingCache = EffectiveMappingCache()
  /// The config error last shown: its message, so an unchanged error is not
  /// re-shown on every reload, and its toast, so clearing the error closes
  /// that toast and never another one.
  struct ShownConfigError {
    let message: String
    let toastToken: UInt64
  }
  var shownConfigError: ShownConfigError?

  /// Owns transient hint content and any primary button held by pointer mode.
  /// The overlay's key routing and the focus border's visibility are
  /// projections of it, pushed here on every change so neither keeps a copy
  /// that could disagree.
  /// The focused window's text for `mouse bigram`. Nil until the first
  /// activation; cleared by generation, not by dropping the object, so a walk
  /// already on `axQueue` cannot present after Escape.
  var bigramSearch: BigramSearch?
  var hintSession = HintSession() {
    didSet {
      guard let overlay else { return }
      overlay.hintKeyRoute = hintSession.keyRoute
      overlay.hintSessionCapture = hintSession.capture
      if debugServer != nil, !hintSession.showsSameInspectorState(as: oldValue) {
        debugStateDidChange()
      }
      if oldValue.isActive != hintSession.isActive {
        refreshOverlayInputRouting()
        updateActiveWindowBorder(
          reason: hintSession.isActive ? "hint_session_started" : "hint_session_ended")
      }
    }
  }
  /// Where the pointer last left each display through `mouse screens`, for
  /// `--to=last`. Main thread only.
  var screenPointerMemory = ScreenPointerMemory()
  /// Recent hint activations per app, for `flash resident status` and `flash resident doctor`.
  /// Main thread only; recorded where `[latency]` lines are logged.
  var hintActivationStats = HintActivationStats()
  /// The single source of truth for the app's mode. Every UI-facing fact
  /// (overlay input routing, status bar, badge, capture, mapping scope) is a
  /// projection of `modeStore.mode`; transitions go through `dispatchMode`.
  let modeStore = ModeStore()
  /// The coarse insert/normal axis, projected from the unified mode.
  var flashMode: FlashMode { modeStore.mode.flashMode }
  /// Advanced mode (the normal/insert system) is configured — true unless the
  /// mode is `.disabled`, i.e. the user has an all-mode `mode leave` or `mode normal` binding.
  /// Gates capture and the active-window border, NOT the status bar's
  /// visibility.
  var modeBadgeEnabled: Bool { modeStore.mode.advancedEnabled }
  /// Whether the persistent top status bar is enabled and reserves its band.
  /// Mirrors `config.statusBar.enabled`, independent of `modeBadgeEnabled`.
  /// Only the bar window steps aside while `frontmostAppIsFullScreen`.
  var statusBarVisible = false
  /// What says the frontmost app is full screen: its presentation options,
  /// pushed by `fullScreenPresentationObserver`, and its focused window's
  /// native full screen (`refreshNativeFullScreen`). Flash steps aside while
  /// either holds (`updateFullScreenSignals`).
  var fullScreenSignals = FullScreenSignals()
  var frontmostAppIsFullScreen: Bool { fullScreenSignals.isFullScreen }

  /// Flash-owned and hardware synthetic occluders subtracted from visible
  /// window regions (elevated status bar bands, visible hover popup panel,
  /// and camera-housing notches when the native menu bar is hidden).
  func currentSyntheticOccluders() -> [CGRect] {
    guard overlay != nil else { return [] }
    let snapshot = OverlayPanel.currentScreenSnapshot()
    let bands =
      statusBarVisible && !frontmostAppIsFullScreen ? overlay.statusBarPaintedBands : []
    return AppMonitor.syntheticOccluders(
      statusBarPaintedBands: bands,
      statusBarYieldsToNativeMenuBar: overlay.statusBarYieldsToNativeMenuBar,
      hoverPopupFrame: overlay._statusPopupController?.previewFrame,
      screens: snapshot.screens.map { ($0.frame, $0.visibleFrame, $0.notch) },
      nativeMenuBarAutoHidden: NativeMenuBarAutoHide.isHidden())
  }
  /// The latest native full-screen read; an older one's answer is dropped.
  var nativeFullScreenReadGeneration: UInt64 = 0
  /// Reads whether a pid's focused window is in native full screen,
  /// completing on main. Replaced in tests.
  lazy var focusedWindowFullScreenReader: (pid_t, @escaping (Bool?) -> Void) -> Void = {
    [windowLayoutManager] pid, done in
    windowLayoutManager.readFocusedWindowFullScreen(pid: pid, completion: done)
  }
  var normalModeTargetPID: pid_t?
  /// Vim-style yank/paste registers. The unnamed register is the system
  /// clipboard; named registers (`a`–`z`, `0`–`9`) are in-process buffers.
  let registers = RegisterStore()
  /// Presses the menu items a plugin's `bindings` name (`{"menu": [...]}`).
  var menuPathPresser: MenuPathPresser = AXMenuPathPresser()
  let finder = CandidateFinderSession()
  /// First clipboard history page mirrored for the inspector's Clipboard tab.
  var clipboardEntries: [ClipboardModalEntry] = [] {
    didSet { debugStateDidChange() }
  }
  var clipboardNextOffset: Int?
  var clipboardTotal = 0
  /// MIME types for image entries served to the inspector, including pages
  /// fetched after the first one.
  var clipboardImageMimes = ClipboardImageCache()
  let pluginStateRefresh = PollDeadline("core:plugin_state_refresh", priority: .normal, on: .main)
  /// The pull a burst of plugin `changed` notifications ends with
  /// (`pluginLiveSourceChanged`). `.normal`: it replaces rows already on
  /// screen. Armed only while a flashlight query shows the changed source.
  lazy var liveSourceChangeDeadline = PollDeadline(
    "core:flashlight_live_changed", priority: .normal, on: .main)
  /// Every page path and alias of the bundled manual, read once at launch:
  /// `:help` completes them and plugin topics cannot take them.
  var manualTopicNames: [String] = []
  /// Past executed command-line inputs and the recall in progress. up/down
  /// (and ctrl+n/p, which route to the same handler) recall them when no
  /// candidate or completion list is active — see `recallCommandLineHistory`.
  /// Loaded from `commandHistoryStore` at startup so recall survives
  /// restarts/reinstalls.
  var commandLineHistory = CommandLineHistory()
  /// On-disk persistence for `commandLineHistory`.
  var commandHistoryStore: CommandHistoryStore?
  /// Last non-Flash PID for which `.focusedAppChanged` was dispatched through
  /// `modeStore`, preventing duplicate dispatches when Tahoe's tap-time
  /// reconcile and `didActivateApplicationNotification` report the same switch.
  var lastDispatchedFocusedAppPID: pid_t?
  /// Generation token scoping post-click / post-command automatic INSERT
  /// focus-change probes and forwarded physical-click INSERT completions.
  var postClickInsertProbeToken: UInt64 = 0
  /// PID targeted by the active post-click insert probe or forwarded physical
  /// click so activating that same app does not cancel its own completion.
  var postClickInsertProbePID: pid_t?
  /// Testability seam replacing the live `WindowSnapshot.topmostWindowAt`
  /// lookup for pointer and mouse-grid surface classification.
  var topmostSurfaceProvider: ((CGPoint) -> TopmostSurface?)?
  /// Testability seam intercepting `forwardPhysicalPointerClick` so unit tests
  /// can assert activation-order timing without synthesizing real mouse events.
  var forwardPhysicalPointerClickOverride:
    ((OverlayPointerClick, pid_t?, @escaping () -> Void) -> Void)?
  /// True while a command bar opened from INSERT is active so closing to NORMAL
  /// still engages the focused field in `TextScope`.
  var pendingEngageAfterCommandFromInsert = false
  /// The last click Flash committed (hints, grid, or multi session), replayed
  /// by `mouse repeat`. Deliberately outside `hintSession`: it must survive
  /// the session reset so a repeat works after the overlay is gone.
  struct LastCommittedClick {
    var point: CGPoint
    var action: JumpAction
    var modifiers: ClickModifiers
    var pid: pid_t?
  }
  var lastCommittedClick: LastCommittedClick?
  /// The stops behind `movement back` / `movement forward`; see
  /// `MovementHistory`.
  var movementHistory = MovementHistory()
  var ambientLocationRecordToken: UInt64 = 0
  /// The pending ambient-location record or its retry; a newer focus
  /// replaces it.
  let ambientLocationRecord = PollDeadline(
    "core:ambient_location", priority: .normal, on: .main)
  var movementLocationResolutionGeneration: UInt64 = 0
  var sourceItemResolutionGeneration: UInt64 = 0
  /// The app MRU behind `app next` / `app previous`; see `AppNavigationHistory`.
  var appNavigation = AppNavigationHistory()
  struct FocusedAppIdentity {
    let app: NSRunningApplication
    let processID: pid_t
    let bundleIdentifier: String
  }
  var observedFocusedAppPID: pid_t?
  var cachedFocusedAppIdentity: FocusedAppIdentity?
  /// The last app plugins heard focus move to; see `FocusEmissionGate`.
  var focusEmissionGate = FocusEmissionGate()
  var lastFocusedApplicationPID: pid_t? {
    observedFocusedAppPID.flatMap { $0 == getpid() ? nil : $0 }
  }
  var workspaceTokens: [NSObjectProtocol] = []
  var localNotificationTokens: [NSObjectProtocol] = []
  var resignKeyToken: NSObjectProtocol?
  var normalModeRecaptureToken: UInt64 = 0
  /// Consolidated recapture-suppression windows. The named accessors below
  /// forward to it so existing call sites and tests keep their field names
  /// while the storage + predicate live in one tested value.
  var recaptureSuppression = RecaptureSuppression()
  var menuBarInteractionRecaptureSuppressedUntil: Date? {
    get { recaptureSuppression.menuBarUntil }
    set { recaptureSuppression.menuBarUntil = newValue }
  }
  var contextMenuInteractionRecaptureSuppressedUntil: Date? {
    get { recaptureSuppression.contextMenuUntil }
    set { recaptureSuppression.contextMenuUntil = newValue }
  }
  /// Whether a native surface (context menu / OS popup) owns the keyboard.
  /// The sole non-base-mode input to the capture projection — begun by
  /// `suspendNormalCaptureForNativeSurface`, ended by the surface's close
  /// notification, an explicit mode entry, another app coming forward, or a
  /// recapture after the bounded window for a surface Flash never saw open.
  /// Keeps `overlay.inputMode` and the badge's capture flag from drifting
  /// away from the mode.
  var nativeSurfaceOwnership = NativeSurfaceOwnership() {
    didSet {
      if oldValue.isOwned != nativeSurfaceOwnership.isOwned { refreshOverlayInputRouting() }
    }
  }
  var nativeSurfaceSuspended: Bool { nativeSurfaceOwnership.isOwned }
  /// Set when a hint click leaves the pointer parked on non-scrollable window
  /// chrome (toolbar, tab strip, top header band). Cleared on user mouse
  /// movement, explicit `mf` / `scroll target`, or clicks on content targets.
  var chromeParkedPointer: NormalModeDispatcher.ChromeParkedPointer?
  var aboutWindowVisible = false {
    didSet { if oldValue != aboutWindowVisible { refreshOverlayInputRouting() } }
  }
  var normalModePendingCommandToken: UInt64 = 0
  /// Where the focus sits in the focused app, for `move` (`FocusRegion`),
  /// re-read after each focus change.
  lazy var focusRegionTracker = makeFocusRegionTracker()
  /// The field NORMAL acts on, once engaged (`TextScope`); changed only
  /// through `updateTextScope`.
  var textScope = TextScope()
  /// The last `f` `F` `t` `T` search, which `;` and `,` repeat.
  var lastCharacterSearch: TextCharacterSearch?
  /// VISUAL's selection while VISUAL is on (`VisualSession`).
  var visualSession: VisualSession?
  /// The selection VISUAL last ended with, which `gv` selects again
  /// (`mode visual --reselect`).
  var lastVisualSession: VisualSession?
  /// VISUAL's steps waiting their turn (`runVisualStep`).
  var visualSteps: [(@escaping () -> Void) -> Void] = []
  var visualStepRunning = false
  /// The which-key palette's pause after a NORMAL prefix. `.high`: it is
  /// what the user looks at next. Armed only while a prefix is pending.
  lazy var whichKeyDeadline = PollDeadline("core:which-key", priority: .high, on: .main)
  /// Post-hover observation window and settle delay (`HoverRehintTracker`):
  /// armed only right after `mf` over a target hint and cancelled on any input.
  var hoverRehint = HoverRehintTracker()
  lazy var hoverRehintWindowDeadline = PollDeadline(
    "core:hover_rehint_window", priority: .high, on: .main)
  lazy var hoverRehintSettleDeadline = PollDeadline(
    "core:hover_rehint_settle", priority: .high, on: .main)
  /// Whether the which-key palette is drawn.
  var whichKeyShown = false
  /// The next read of a Mission Control view the Dock is still building.
  /// `.high`: the user is waiting on its labels. Armed only while an
  /// activation over Mission Control or App Exposé waits on the tree.
  lazy var missionControlReadyDeadline = PollDeadline(
    "core:mission_control_ready", priority: .high, on: .main)
  /// A click chain's walk after its app reported a change. `.high`: the
  /// labels on screen follow it. Armed only while a `--multi` chain waits
  /// for its next pick (`ClickChain.refreshes`).
  lazy var clickChainRefreshDeadline = PollDeadline(
    "core:click_chain_refresh", priority: .high, on: .main)
  /// Numbers each chain refresh; a session change, a pick or a newer refresh
  /// moves it, so an old walk's result is dropped.
  var clickChainRefreshGeneration: UInt64 = 0
  /// A change arrived while a label was half typed: refresh once the prefix
  /// is empty again.
  var clickChainRefreshPending = false
  /// Numbers each yank's pasteboard wait on the shared clock.
  var pasteboardWaitSerial: UInt64 = 0
  /// Numbers each clipboard loan's give-back deadline (`borrowPasteboard`).
  var pasteboardLoanSerial: UInt64 = 0
  var clipboardMonitor: ClipboardMonitor?
  var powerSourceMonitor: PowerSourceMonitor?
  /// `desktop`, `missioncontrol`, `appwindows`, `launchpad`,
  /// `notificationcenter` and `controlcenter`; see `performSystemSurface`.
  /// Lazy, so a delegate that never launches (a test) observes no Dock.
  /// The Dock's view it reports lands in `dockViewChanged`.
  lazy var systemSurfaces = SystemSurfaceController(dockViewChanged: { [weak self] view in
    self?.dockViewChanged(view)
  })
  /// The Dock's view as the Dock last reported it (nil: unknown); see
  /// `missionControlView`. Main-thread only.
  var observedDockView: DockView?
  /// `notify send` and monitors with `notify = true`; nil in the test runner,
  /// which has no notification center. Lazy: authorization waits for a post.
  lazy var notifications = NotificationController.live()
  /// `[app] updates` and the `updates` commands; see `UpdateCoordinator`.
  /// Without a controller in the test runner, so no test reaches GitHub or
  /// replaces a bundle.
  lazy var updates = UpdateCoordinator(
    controller: NSClassFromString("XCTestCase") == nil ? UpdateController.live() : nil,
    host: UpdateCoordinator.Host(
      alert: { [weak self] alert in self?.overlay.displayAlert(alert) },
      activity: { [weak self] in self?.updateActivity ?? UpdateApplyPolicy.Activity() },
      installAboutActions: { [weak self] actions in
        self?.statusItemController.updateActions = actions
      }))
  /// What the user is in the middle of: an update never applies over it.
  var updateActivity: UpdateApplyPolicy.Activity {
    var activity = UpdateApplyPolicy.Activity()
    activity.hintSession = hintSession.isActive
    activity.popup = overlay.statusPopupController.presentation.name != nil
    if case .command = modeStore.mode { activity.commandLine = true }
    activity.holdingButton = modeStore.mode.isHold
    return activity
  }
  /// `core:network.changed` and `core:volumes.changed`, each observed only
  /// while a plugin listens; see `reconcileHostEventSources`.
  lazy var hostEventSources = HostEventSources([
    HostEvent.networkChanged.rawValue: { [weak self] in
      NetworkChangeMonitor { self?.emitSignal(.networkChanged) }
    },
    HostEvent.volumesChanged.rawValue: { [weak self] in
      VolumeChangeMonitor { self?.emitSignal(.volumesChanged) }
    },
    // The calendar database, read only by the host for `host.calendar_events`.
    HostEvent.calendarChanged.rawValue: { [weak self] in
      CalendarChangeSource { self?.pluginManager.hostRPC.calendarEvents }
    },
    // Keyed by the attach event, it serves core:usb.detached's listeners too
    // (`reconcileHostEventSources`).
    HostEvent.usbAttached.rawValue: { [weak self] in
      USBDeviceMonitor { event, payload in
        self?.emitHostEvent(PluginEvent(event, payload: payload))
      }
    },
    // Keyed by the idle event, it serves core:user.active's listeners too
    // (`reconcileHostEventSources`).
    HostEvent.userIdle.rawValue: { [weak self] in
      UserIdleMonitor(
        thresholds: { self?.userIdleThresholds() ?? [] },
        announce: { self?.announceUserIdle($0) })
    },
    HostEvent.clockMinute.rawValue: { [weak self] in
      ClockMinuteMonitor(
        wants: { self?.clockWants() ?? .init() },
        announce: { self?.announceClockMinute($0) })
    },
  ])
  /// Captures NORMAL / hints keystrokes without taking key-window focus. nil
  /// (no grant) falls back to the legacy key-window capture in
  /// `captureKeyboardInput`.
  var keyboardCaptureTap: KeyboardCaptureTap? {
    didSet { debugStateDidChange() }
  }
  /// See `noteSecureInput`.
  var secureInputObserved = false
  let secureInputFixer = SecureInputFixer()
  /// What the active-window stroke knows between events; see
  /// `ActiveWindowBorderState`.
  var activeWindowBorder = ActiveWindowBorderState()
  /// Focus recovery when the frontmost app closes or minimizes its last
  /// window; see `LastWindowCloseFocus`.
  var lastWindowCloseFocus = LastWindowCloseFocus()
  /// The window-list read behind `performActiveWindowBorderRead`, on main
  /// (see `scheduleActiveWindowBorderRead`); tests substitute a frame.
  var activeWindowBorderFrameReader: (pid_t) -> CGRect? = {
    AppMonitor.topApplicationWindowFrame(for: $0, primaryH: ScreenSpace.primaryHeight)
  }
  /// The latest `input focus` request; an older one still queued is dropped.
  var focusTextInputRequest: UInt64 = 0
  var activationLifecycle = ActivationLifecycle<HintActivationRequest>() {
    didSet {
      guard oldValue.inFlight != activationLifecycle.inFlight else { return }
      refreshOverlayInputRouting()
      debugStateDidChange()
    }
  }
  var activationInFlight: Bool { activationLifecycle.inFlight }
  var activationGen: UInt64 { activationLifecycle.generation }
  /// AX trust is checked once per session — until we observe `true`, we
  /// re-query each time. Once granted, the value is sticky for the rest
  /// of the run. Saves one IPC per activation in the steady state.
  /// Reset to `false` if an activation walk returns zero targets, which
  /// is the symptom of permission revocation mid-session.
  var cachedAccessibilityTrusted: Bool = false
  var lastPermissionPromptAt: Date?
  /// SIGTERM (the installer's `pkill`) runs the normal quit, so owned state
  /// such as a lingering Gecko accessibility mode is restored on the way out.
  private var terminationSignal: DispatchSourceSignal?
  /// Keeps App Nap off for the resident's life (`ResidentActivity`).
  private var residentActivity: NSObjectProtocol?
  /// Launched without Accessibility and still waiting for the grant; see
  /// `checkAccessibilityAtLaunch`.
  var awaitingAccessibilityGrant = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    let launchStartedAt = LatencyProbe.now
    var launchStages = LatencyStages()
    // First, so the cached primary-screen height refreshes before any other
    // screen-parameter observer reads it.
    ScreenSpace.startObserving()
    // Before any AX work: every element without a timeout of its own is
    // bounded from here on.
    AXApp.configureProcessMessagingTimeout()
    mainRunLoopStallObserver.start()
    residentActivity = ResidentActivity.begin()
    signal(SIGTERM, SIG_IGN)
    let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termination.setEventHandler { NSApp.terminate(nil) }
    termination.resume()
    terminationSignal = termination
    // Resolve the login-shell environment once, off the main thread, so every
    // `script:`/`command:` task, mapping, and plugin inherits the same PATH
    // and tooling the user has in their terminal. A GUI launch from Finder/
    // launchd would otherwise hand children a bare environment. Until this
    // lands the seeded cache (process env + PATH fallback) keeps commands
    // usable, so the spawn need not block startup. Applying the launch
    // configuration below does not ask again: this is the one launch refresh.
    FlashProcessEnvironment.shared.refresh { [weak self] _ in
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.reloadTerminalPopupConfiguration()
        self.overlay.statusTerminals.retryFailedLaunches()
      }
    }
    // First run: give the user a working shortcut before the first load.
    StarterConfig.seedIfNeeded(environment: ProcessInfo.processInfo.environment)
    manualTopicNames = HelpDocs.manualNames(root: DebugServer.bundledDocs)
    launchStages.measure("config") {
      loadLaunchConfig(environment: ProcessInfo.processInfo.environment)
    }
    FlashTunables.apply(config)
    frecencyStore = FrecencyStore(
      configuration: FrecencyStore.Configuration(
        halfLifeDays: config.flashlight.frecencyHalfLifeDays,
        maxBoost: config.flashlight.frecencyMaxBoost))
    commandHistoryStore = CommandHistoryStore()
    commandHistoryStore?.loadAsync { [weak self] entries in
      self?.commandLineHistory.mergeLoaded(entries)
    }
    let launchRunningApplications = NSWorkspace.shared.runningApplications
    let launchFrontmostApp = NSWorkspace.shared.frontmostApplication
    let manager = pluginManager
    registry = SourceRegistry(
      flashlight: config.flashlight,
      runningApplications: launchRunningApplications,
      runningApplicationsProvider: { NSWorkspace.shared.runningApplications },
      pluginSourcesProvider: { manager.sources },
      registersSource: RegisterFlashlightSource(
        registers: { [weak self] in self?.registers.namedSnapshot() ?? [] },
        deliver: { [weak self] row, delivery, targetPID in
          self?.deliverRegisterRow(row, delivery, targetPID: targetPID)
        }),
      windows: WindowListSource(
        rows: { [weak self] in self?.windowListRows() ?? ([], nil) },
        focus: { [weak self] key in self?.focusWindowSwitcherChoice(key) }),
      ocrSource: OCRHintSource(
        isEnabled: config.hints.ocrFallback,
        options: OCROptions(recognitionLevel: config.hints.ocrRecognitionLevel),
        windowFrameLookup: { windowNumber in
          WindowSnapshot.windowFrame(for: windowNumber)
        }))
    monitor = AppMonitor(registry: registry, config: config)
    monitor.syntheticOccludersProvider = { [weak self] in
      self?.currentSyntheticOccluders() ?? []
    }
    // A held mouse button enters HOLD:
    // whichever path presses or releases it, the mode follows the hold, from
    // NORMAL, a layer or INSERT (an all-mode `mode hold` chord).
    ActionDispatcher.heldButtonDidChange = { [weak self] held in
      guard let self else { return }
      let mode = self.modeStore.mode
      if let held, mode == .normal || mode.isInsert || mode.isLayer || mode.isHold {
        self.dispatchMode(.buttonHeld(held.purpose, button: held.button))
      } else if held == nil, self.modeStore.mode.buttonHold != nil {
        self.dispatchMode(.buttonReleased)
      }
    }
    // A native menu's own open and close are the evidence that decides how
    // long it keeps the keyboard (`NativeSurfaceOwnership`), and the menus
    // they name are what `f` walks while one is open. Left-clicked popup /
    // dropdown menus (`AXPopUpButton`, `AXMenuButton`, toolbar menus) in NORMAL
    // mode enter `.owned(open:)` automatically so NORMAL yields arrows/typing
    // and `f` labels `.openMenus`.
    monitor.menuDidChange = { [weak self] pid, opened, menu in
      guard let self else { return }
      if opened {
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let isFocusedTarget =
          pid == self.observedFocusedAppPID || pid == self.normalModeTargetPID
          || pid == frontmostPID
        let allowBegin =
          self.modeStore.mode == .normal && !self.hintSession.isActive && isFocusedTarget
        let wasOwned = self.nativeSurfaceOwnership.isOwned
        self.nativeSurfaceOwnership.menuOpened(
          pid: pid, menu: menu, beginIfUnowned: allowBegin)
        if !wasOwned && self.nativeSurfaceOwnership.isOwned {
          self.cancelPostClickInsertProbe(reason: "native_menu_opened")
          self.applyModeOverlay()
        }
      } else if self.nativeSurfaceOwnership.menuClosed(menu), self.flashMode == .normal {
        self.scheduleNormalModeRecapture()
      }
    }
    monitor.staleOpenMenusDetected = { [weak self] pid in
      guard let self, self.nativeSurfaceOwnership.openMenuPID == pid else { return }
      self.nativeSurfaceOwnership.end()
    }
    // Every observed AX notification reaches plugins exactly once, here.
    monitor.focusedElementDidChange = { [weak self] pid, bundleID, notification in
      if WindowLayoutManager.windowCatalogNotifications.contains(notification) {
        self?.windowLayoutManager.windowsMayHaveChanged(pid: pid)
      }
      guard let self, self.pluginManager.hasListener(for: .axChanged) else {
        return
      }
      self.pluginManager.emit(
        .axChanged(pid: pid, notification: notification, bundleID: bundleID))
    }
    // `move` reads where the focus sits from a cache each focus change
    // refreshes off the main loop.
    monitor.focusedElementMayHaveChanged = { [weak self] pid in
      guard let self else { return }
      if let pendingPID = self.hoverRehint.pending?.pid, pendingPID != pid {
        self.cancelHoverRehint()
      }
      // Another app: the engaged field is no longer focused.
      self.updateTextScope { $0.focusMayHaveChanged(pid: pid) }
      self.focusRegionTracker.focusMayHaveChanged(pid: pid)
    }
    // A click chain waiting for its next pick follows its app's changes.
    monitor.uiDidChange = { [weak self] pid in
      self?.clickChainUIDidChange(pid: pid)
      self?.hoverRehintUIDidChange(pid: pid)
    }
    monitor.activeWindowMayHaveChanged = { [weak self] pid, notification, window in
      self?.activeWindowBorder.noteWindowEvent()
      self?.activeWindowMayHaveChanged(
        pid: pid, notification: notification, observedWindow: window)
    }
    monitor.focusedWindowDidResolve = { [weak self] pid, window in
      // Every app's resolution, background ones included: the catalog promotes
      // only the frontmost app's recency and remembers the rest.
      self?.windowLayoutManager.observedFocusResolved(pid: pid, window: window)
      // Identity, not a window-list scan: resolution fires on every focus
      // swap, and the list's top window can belong to another app.
      guard let self, self.currentNonFlashRunningApplication()?.processIdentifier == pid
      else { return }
      self.windowLayoutManager.observedFocusedWindow(
        pid: pid,
        window: window,
        statusBarReservesSpace: self.statusBarVisible,
        statusBarMonitor: self.config.statusBar.monitor)
      // A launching app activates before it has a window, so the stroke found
      // nothing; its focused window resolving is the first sign one exists.
      if self.overlay.activeWindowBorderFrame == nil {
        self.updateActiveWindowBorder(reason: "focused_window_resolved")
      }
    }
    // A relaunched Dock is observed again at once; see `SystemSurfaceController`.
    monitor.applicationDidLaunch = { [weak self] app in
      self?.systemSurfaces.applicationLaunched(bundleIdentifier: app.bundleIdentifier)
    }
    systemSurfaces.start()
    statusBarVisible = config.statusBar.enabled
    if let front = launchFrontmostApp,
      front.bundleIdentifier != Bundle.main.bundleIdentifier
    {
      windowLayoutManager.appActivated(pid: front.processIdentifier)
    }
    refreshWindowCatalog()
    pluginManager.onStateChanged = { [weak self] in
      self?.pluginStateDidChange()
    }
    pluginManager.onOwnTextEditingAppsChanged = { [weak self] in
      guard let self else { return }
      self.applyTextScopePolicy(self.config.mode, invalidatesPending: true)
    }
    pluginManager.onNormalModeTargetRequested = { [weak self] in
      guard let self,
        let context = self.normalModeDispatchContext()
      else { return nil }
      let window = HintWindowSnapshot.current(
        pid: context.processID, primaryHeight: ScreenSpace.primaryHeight)
      return (
        pid: context.processID, bundleID: context.bundleIdentifier, windowID: window?.number,
        frontWindowFrame: window?.frame
      )
    }
    pluginManager.wifiInfoProvider = wifiInfoProvider
    pluginManager.onLiveSourceChanged = { [weak self] pluginID, source in
      self?.pluginLiveSourceChanged(pluginID: pluginID, source: source)
    }
    pluginManager.onCatalogsChanged = { [weak self] in
      self?.handlePluginCatalogsChanged()
      self?.recordPublishedLocations()
    }
    pluginManager.onSyntheticKeysRequested = { [weak self] pid, chords, intervalMs, isCurrent in
      for (index, chord) in chords.enumerated() {
        DispatchQueue.main.asyncAfter(
          deadline: .now() + .milliseconds(index * intervalMs)
        ) {
          guard isCurrent() else { return }
          self?.mappings.noteSyntheticKey(
            virtualKey: UInt32(chord.key), flags: chord.flags)
          NormalModeDispatcher.sendKey(virtualKey: chord.key, flags: chord.flags, to: pid)
        }
      }
    }
    // Generic host-owned composer paste+submit for `host.input` (`input_paste`).
    pluginManager.hostRPC.blockedLoopbackPortsProvider = { [weak self] in
      guard let config = self?.config else { return [] }
      return Set([config.debug.httpInspectorPort, config.telemetry.receiver.port])
    }
    pluginManager.hostRPC.onHostInput = { [weak self] params, scope, completion in
      guard let self else {
        completion(false)
        return
      }
      switch params {
      case .borrowPasteAndSubmit(
        let pid, let bundleID, let text, let newChatMenuTitles, let submit, let enterInsert):
        self.hostPromptInput.performBorrowPasteAndSubmit(
          pid: pid, bundleID: bundleID, text: text, newChatMenuTitles: newChatMenuTitles,
          submit: submit, enterInsert: enterInsert ?? true, scope: scope, completion: completion)
      }
    }
    pluginManager.hostRPC.onHostClipboardWrite = {
      [weak self] pluginID, params, scope, completion in
      guard let self else {
        completion(false)
        return
      }
      self.handleHostClipboardWrite(
        pluginID: pluginID, params: params, scope: scope, completion: completion)
    }
    wireHostWindowsBridge()
    wireMonitorsAndStartupBridge()
    pluginManager.onRowActionAlert = { [weak self] alert in
      self?.finder.followedRow = nil
      MainActor.assumeIsolated {
        self?.overlay?.displayAlert(alert)
      }
    }
    pluginManager.onPluginEmittedEvent = { [weak self] event in
      if event.name == "clipboard:history.changed" {
        DispatchQueue.main.async { [weak self] in
          self?.refreshClipboardDashboardCache()
        }
      } else if event.name == "monitors:snapshot" || event.name == "monitors:triggered" {
        DispatchQueue.main.async { [weak self] in
          self?.handleMonitorsPluginEvent(event)
        }
      }
    }
    // The machine and session actions `host.system_action` serves; wired
    // here alone, so nothing reaches them before launch or inside a test.
    pluginManager.hostRPC.systemActions = LiveSystemActions(lockScreen: { [weak self] in
      self?.postLockScreenChord() ?? false
    })
    // `kill(2)` for `host.process_signal`, wired here alone like the above.
    pluginManager.hostRPC.processSignals = LiveProcessSignals()
    // libproc for `host.process_table`, wired here alone too: no plugin
    // reads another process.
    pluginManager.hostRPC.processTable = HostProcessTable(kernel: LibprocKernel())
    // EventKit for `host.calendar_events`, wired here alone too. A burst of
    // database changes, or the user answering macOS's prompt, is one
    // `core:calendar.changed`.
    pluginManager.hostRPC.calendarEvents = HostCalendarEvents(
      provider: LiveCalendarEvents(),
      changed: { [weak self] in
        DispatchQueue.main.async { self?.emitHostEvent(PluginEvent(.calendarChanged)) }
      })
    // Notes, Reminders and Contacts for `host.notes`, `host.reminders` and
    // `host.contacts`, wired here alone too.
    for (kind, provider) in LiveAppItems.providers() {
      pluginManager.hostRPC.appItems[kind] = HostAppItems(kind: kind, provider: provider)
    }
    let launchApplications = launchRunningApplications.compactMap { app -> [String: Any]? in
      guard let bundleID = app.bundleIdentifier, !app.isTerminated,
        app.activationPolicy == .regular
      else { return nil }
      return [
        "bundle_id": bundleID,
        "localized_name": app.localizedName ?? "",
        "pid": Int(app.processIdentifier),
      ]
    }
    pluginManager.cacheRunningApplicationsSnapshot(launchApplications)

    overlay = OverlayPanel()
    overlay.coordinator = self
    appearanceObserver = AppearanceObserver(NSApplication.shared) { [weak self] dark in
      self?.overlay.darkAppearance = dark
    }
    fullScreenPresentationObserver = FullScreenPresentationObserver(NSApplication.shared) {
      [weak self] options in self?.frontmostPresentationDidChange(options)
    }
    fullScreenSignals.presentation = FullScreenPresentationObserver.isFullScreen(
      NSApplication.shared.currentSystemPresentationOptions)
    mappings.setSuspended(frontmostAppIsFullScreen)
    overlay.fullScreenAppFrontmost = frontmostAppIsFullScreen
    refreshNativeFullScreen(pid: launchFrontmostApp?.processIdentifier, reason: "launch")
    keyboardLayoutMonitor.onChange = { [weak self] state in
      self?.overlay.keyboardLayout = state.reference.table
    }
    widgetController = WidgetController(setVisible: { [weak self] name, visible in
      self?.statusBarController?.setWidgetVisible(name: name, visible)
      self?.pluginManager.setWidgetVisible(name: name, visible)
    })
    let statusBarStartedAt = LatencyProbe.now
    statusBarController = FlashStatusBarController(
      overlay: overlay,
      template: config.statusBar.template,
      popupTemplates: config.textPopups,
      sources: config.statusBar.sources,
      terminalPopupNames: config.terminalPopupNames,
      refreshIntervalSeconds: config.statusBar.refreshIntervalSeconds,
      pluginStatusesProvider: { [weak self] in
        self?.pluginManager.statusBarInfos() ?? []
      },
      widgetSink: { [weak self] name, lines in self?.widgetController?.show(name, lines: lines) },
      onMonitorInputsChanged: { [weak self] in self?.pokeMonitorsEvaluation() },
      // Called on the controller's queue; the manager applies it on its own.
      pluginSegmentsSink: { [pluginManager] segments in
        pluginManager.setShownStatusSegments(segments)
      },
      popupAwaitsValuesSink: { [weak self] names in
        self?.overlay.statusPopupController.awaitValues(names)
      },
      telemetry: telemetry.sink)
    launchStages.add("statusbar", since: statusBarStartedAt)
    pluginManager.onPluginRawState = { [weak self] pluginID, key, value in
      if pluginID == "telemetry" {
        self?.telemetry.handleRawState(key: key, value: value)
      }
    }
    telemetry.wire(
      pluginManager: pluginManager,
      stateChanged: { [weak self] in self?.debugStateDidChange() },
      observedChanged: { [weak statusBarController] in statusBarController?.telemetryDidChange() })
    statusBarController?.updateFocusedApplication(launchFrontmostApp)
    // Once at launch; afterwards the tap, hint activations and the secure-input
    // poll refresh it. The poll is what notices a hold that starts while the
    // tap is blind.
    noteSecureInput(IsSecureEventInputEnabled())
    secureInputFixer.onFlag = { [weak self] enabled in
      DispatchQueue.main.async { self?.noteSecureInput(enabled) }
    }
    secureInputFixer.start()
    overlay.statusBarActionHandler = { [weak self] name in
      self?.performStatusBarClickAction(named: name)
    }
    overlay.statusBarCycleStepHandler = { [weak self] key, delta in
      self?.statusBarController?.stepCycle(key: key, by: delta)
    }
    configureTerminalPopupInput()
    wireInspectorChangeSources()
    monitor.updateSyntheticOccluders(currentSyntheticOccluders())
    statusItemController.aboutKeyDidChange = { [weak self] in
      guard let self else { return }
      self.refreshOverlayInputRouting()
      // About went behind another app: NORMAL takes that app's keys again.
      if self.aboutWindowVisible, !self.statusItemController.aboutWindowIsKey,
        self.flashMode == .normal
      {
        self.scheduleNormalModeRecapture()
      }
    }
    statusItemController.aboutVisibilityDidChange = { [weak self] visible in
      self?.aboutWindowVisibilityDidChange(visible)
    }
    configureStatusItem()

    startIPCServer()
    mappings.start(
      dispatch: { [weak self] action in
        self?.dispatchNativeMappingAction(action)
      })
    modeStore.perform = { [weak self] effects, previous, next in
      self?.applyModeEffects(effects, previous: previous, next: next)
    }

    if let app = launchFrontmostApp,
      app.bundleIdentifier != Bundle.main.bundleIdentifier
    {
      movementHistory = MovementHistory(
        current: windowLocationEntry(
          for: app.processIdentifier, fallbackBundleID: app.bundleIdentifier)
          ?? .app(pid: app.processIdentifier))
      appNavigation = AppNavigationHistory(current: app.processIdentifier)
      observedFocusedAppPID = app.processIdentifier
    }
    configureModuleRegistry()
    launchStages.measure("apply") {
      applyLaunchConfig()
      watchConfigFile(knownFile: loadedConfigFile)
    }
    // After the first configuration load, once per launch; a reload never
    // runs the list again.
    runStartupCommandsAtLaunch()
    selectInitialModeIfNeeded()
    checkAccessibilityAtLaunch()
    installDismissObservers()
    activateNotificationClicks()
    startPowerSourceMonitor()
    systemEventObservers.start { [weak self] event in
      guard let self, self.hostEventHasSubscriber(event.name) else { return }
      self.emitHostEvent(event)
    }
    if moduleRegistry.isActive(.plugins) {
      pluginManager.emitRunningApplicationsChanged(snapshot: { launchApplications })
    }
    // From the process's own start, so the time before this method (dyld,
    // AppKit) counts; `main_ms` is this method alone.
    launchStages.add("main", since: launchStartedAt)
    LatencyProbe.arm(.launchReady, at: LatencyProbe.processStartUptime() ?? launchStartedAt)
      .finish(fields: launchStages.fields)
    // AOT pre-warm common Flashlight icons and the resident bang index after
    // launch-ready so the very first Flashlight open and `!` keystroke hit
    // warm memory with zero cold LaunchServices or index-build tax.
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      FlashlightIconCache.shared.prewarmCommonIcons(
        runningApplications: launchRunningApplications)
      self.prewarmResidentBangIndex()
    }
  }

  /// Dispatch `cmd`. With a `completion`, it runs once with how the command
  /// ended and any output it produced, which the caller presents; without
  /// one, a plugin's output shows on a banner.
  @discardableResult
  func handleURLCommand(
    _ cmd: URLCommand,
    completion: ((NormalModeCommandOutcome, String?) -> Void)? = nil
  ) -> Bool {
    FlashLog.trace(
      "[url] command=\(cmd.diagnosticDescription) mode=\(flashMode) hints=\(hintSession.hints.count) "
        + "in_flight=\(activationInFlight) overlay=\(String(describing: overlay?.inputMode))")
    moduleRegistry.ensureActive(for: cmd)
    var completesLater = false
    defer { if !completesLater { completion?(.performed, nil) } }
    switch cmd {
    case .mouseTarget(let command):
      activateMouseTarget(command, contextOverride: nil)
    case .mouseText(let command):
      activateMouseText(command, contextOverride: nil)
    case .mouseTargetScreen(let command):
      activateScreenScopeHints(command)
    case .mouseTargetSystem(let command):
      activateSystemScopeHints(command)
    case .mouseTargetOCR(let command):
      activateMouseTarget(command, contextOverride: nil, forceOCR: true)
    case .mouseScreens(let request):
      activateScreens(request)
    case .mouseStep(let direction):
      performMouseStep(direction)
    case .mouseNudge(let direction, let distance):
      performMouseNudge(direction, distance: distance)
    case .mouseMove(let x, let y):
      performMouseMove(x: x, y: y)
    case .mouseJump(let jump):
      performMouseJump(jump)
    case .trackpadGesture(let fingers, let motion):
      performGesture(fingers: fingers, motion: motion)
    case .selection(let action, let register):
      performSelection(action, register: register)
    case .selectionObject(let object):
      performVisualTextObject(object, repeatCount: 1) { _ in }
    case .selectionReplace(let ch):
      performVisualReplace(ch) { _ in }
    case .textEdit(let action, let register):
      performTextEdit(action, register: register, repeatCount: 1) { _ in }
    case .textOperator(let request):
      performTextOperator(request, repeatCount: 1) { _ in }
    case .mouseGrid(let request):
      activateMouseGrid(request, contextOverride: nil)
    case .mouseRepeat:
      performMouseRepeat()
    case .mousePointer:
      enterPointerMode()
    case .mouseButton(let request):
      performMouseButton(request)
    case .holdMode(let button):
      toggleHoldMode(button)
    case .focusInput:
      focusTextInputInNormalMode(index: 1)
    case .scrollTarget:
      activateScrollTargetHints()
    case .normalMode:
      enterNormalMode()
    case .leaveMode:
      leaveMode()
    case .popupRestart(let name):
      restartPopup(named: name)
    case .popupQuit(let name):
      quitPopup(named: name)
    case .insertMode:
      enterInsertMode(.explicitCommand)
    case .insertPlaced(let placement):
      performInsertPlaced(placement) { _ in }
    case .commandMode:
      enterCommandLineMode()
    case .terminalMode(let name):
      enterTerminalMode(named: name)
    case .layerMode(let name):
      if let rejection = enterLayer(named: name) {
        completesLater = true
        completion?(.failed, rejection)
      }
    case .scroll, .reload, .undo, .redo, .archive, .resourceNext, .resourcePrevious,
      .tabClose, .find, .findNext, .findPrevious, .flashlight,
      .enterCommand, .copyURL, .urlNavigate, .typeText, .yankSelection, .paste,
      .tabNext, .tabPrev, .tabFirst, .tabLast, .tabSelect,
      .tabMovePrev, .tabMoveNext, .tabReopen,
      .paneNext, .panePrev, .paneFocus, .paneSplitVertical, .paneSplitHorizontal, .paneClose,
      .historyBack, .historyForward,
      .movementBack, .movementForward, .appPrev, .appNext,
      .quitApp, .saveAndQuit, .appClose, .tabNew, .save, .print, .documentOpen, .windowNew,
      .windowClose,
      .clipboardCopy, .clipboardCut, .clipboardPaste, .lookUp, .zoomIn, .zoomOut, .zoomReset,
      .viewSource, .inputMotion, .move, .cursor, .scrollCursor, .visualMode, .visualReselect,
      .documentSaveAs, .documentExportPDF, .documentRevert, .documentDuplicate,
      .documentRename, .documentPageSetup, .appSettings, .selectAll, .appHelp, .appCancel,
      .appStop, .appDownloads, .developerTools, .windowCloseAll, .windowZoom, .urlBookmark,
      .urlEdit, .historyShow, .tabDuplicate, .tabPin, .tabMute, .tabDetach, .appVisibility,
      .menuPress,
      .sendKey, .sendKeys, .systemKey, .functionKey, .arrow:
      if let completion {
        completesLater = true
        performMappedCommand(cmd, completion: { completion($0, nil) })
      } else {
        performMappedCommand(cmd)
      }
    case .showAlert(let alert):
      shownConfigError = nil
      overlay.displayAlert(alert.alert)
    case .confirm(let request):
      presentConfirmation(request.prompt, command: request.command)
    case .dismissAlert:
      shownConfigError = nil
      overlay.dismissAlert()
    case .showUsage(let topic):
      showHelp(topic: topic)
    case .showMappings:
      showMappings()
    case .showPlugins:
      openDebugDashboard(.plugins(id: nil))
    case .reloadPlugins(let id):
      reloadPlugins(id: id)
    case .loadPlugin(let id):
      loadPlugin(id: id)
    case .unloadPlugin(let id):
      unloadPlugin(id: id)
    case .enablePlugin(let id):
      setPluginEnabled(id: id, enabled: true)
    case .disablePlugin(let id):
      setPluginEnabled(id: id, enabled: false)
    case .showLogs:
      openDebugDashboard(.logs)
    case .showCommands:
      openDebugDashboard(.commands)
    case .showMonitors:
      openDebugDashboard(.monitors)
    case .showTelemetry:
      openDebugDashboard(.telemetry)
    case .showAbout:
      statusItemController.showAbout()
    case .dismissHints:
      cancelOverlay()
    case .quit:
      // The caller hears back before the resident goes away.
      completesLater = true
      completion?(.performed, nil)
      DispatchQueue.main.async { NSApp.terminate(nil) }
    case .openApp(let name):
      openSourceItem(matching: name)
    case .clipboardHistory(let action, let id, let offset):
      if action == "show", offset == 0 {
        openClipboardDashboard()
      } else {
        let args = action == "show" ? ["offset=\(offset ?? 0)"] : ["id=\(id ?? "")"]
        completesLater = true
        _ = performClipboardHistoryCommand(subcommand: action, args: args) {
          [weak self] ok, output in
          if ok {
            if action != "show" { self?.refreshClipboardDashboardCache() }
            if let completion {
              completion(.performed, output)
            } else {
              self?.presentPluginResult(output)
            }
          } else {
            if let output {
              self?.displayCommandWarning(output)
            } else {
              self?.warnCommandFailure(cmd.diagnosticDescription)
            }
            completion?(.failed, output)
          }
        }
      }
    case .clipboardRestore(let id, let paste, let plain):
      completesLater = true
      restoreClipboardEntry(id: id, paste: paste, plain: plain) { [weak self] ok in
        if ok {
          completion?(.performed, nil)
        } else {
          self?.warnCommandFailure(cmd.diagnosticDescription)
          completion?(.failed, nil)
        }
      }
    case .clipboardCapture(let control):
      switch control {
      case .pause:
        clipboardMonitor?.setPaused(true)
        overlay.displayAlert(.message("Clipboard recording paused"))
      case .resume:
        clipboardMonitor?.setPaused(false)
        overlay.displayAlert(.message("Clipboard recording resumed"))
      case .skipNext:
        clipboardMonitor?.skipNext()
        overlay.displayAlert(.message("Skipping next clipboard copy"))
      }
    case .clipboardClear(let keepPinned):
      completesLater = true
      clearClipboardHistory(keepPinned: keepPinned) { [weak self] ok in
        if ok {
          self?.refreshClipboardDashboardCache()
          let note =
            keepPinned ? "Unpinned clipboard history cleared" : "Clipboard history cleared"
          if let completion {
            completion(.performed, note)
          } else {
            self?.overlay.displayAlert(.message(note))
          }
        } else {
          self?.warnCommandFailure(cmd.diagnosticDescription)
          completion?(.failed, nil)
        }
      }
    case .pluginCommand:
      completesLater = true
      return performPluginCommand(cmd, completion: completion)
    case .moveWindow(let params):
      // Use the *non-Flash* frontmost app as the move target. Without
      // this, normal-mode capture (which activates Flash to satisfy the
      // Tahoe key-window rule) makes `frontmostApplication` resolve to
      // Flash itself, and the verb cheerfully maximises the status-bar
      // panel instead of the user's actual window.
      if let targetPID = currentNonFlashProcessID() {
        windowLayoutManager.move(
          params,
          statusBarReservesSpace: statusBarVisible,
          statusBarMonitor: config.statusBar.monitor,
          targetPID: targetPID)
      } else {
        FlashLog.warn("[window] no non-flash frontmost app")
      }
    case .focusWindow(let request):
      if let target = currentNonFlashRunningApplication() {
        focusWindow(request, targetPID: target.processIdentifier)
      }
    case .windowState(let action):
      if let targetPID = currentNonFlashProcessID() {
        windowLayoutManager.setWindowState(action, targetPID: targetPID)
      } else {
        FlashLog.warn("[window] no non-flash frontmost app")
      }
    case .windowSwitch(let request):
      performWindowSwitch(request)
    case .windowLast:
      performWindowLast()
    case .windowUndo:
      if let targetPID = currentNonFlashProcessID() {
        windowLayoutManager.undoMove(
          statusBarReservesSpace: statusBarVisible,
          statusBarMonitor: config.statusBar.monitor,
          targetPID: targetPID)
      } else {
        FlashLog.warn("[window] no non-flash frontmost app")
      }
    case .systemSurface(let command):
      if let completion {
        completesLater = true
        performSystemSurface(command) { failure in
          completion(failure == nil ? .performed : .failed, failure)
        }
      } else {
        performSystemSurface(command)
      }
    case .statusPush(let push):
      completesLater = true
      // A script pushes on every event, so a wrong name is logged, not alerted;
      // the CLI exits 1 with it.
      pushStatusSource(push) { rejection in
        if let rejection {
          FlashLog.info(
            "[statusbar] push_rejected", fields: ["reason": rejection], source: "core:Command")
          completion?(.failed, rejection)
        } else {
          completion?(.performed, nil)
        }
      }
    case .notify(let notify):
      completesLater = true
      performNotify(notify) { failure in
        completion?(failure == nil ? .performed : .failed, failure)
      }
    case .logWrite(let write):
      performLogWrite(write)
    case .metricRecord(let record):
      performMetricRecord(record)
    case .menuChoose(let file, let prompt):
      completesLater = true
      performMenuChoose(file: file, prompt: prompt) { result in
        switch result {
        case .success(let picked): completion?(.performed, picked)
        case .failure(let failure): completion?(.failed, failure.description)
        }
      }
    case .statusRefresh(let source):
      completesLater = true
      refreshStatusSource(source) { refusal in
        if let refusal {
          FlashLog.warn("[statusbar] refresh refused: \(refusal)", source: "core:Command")
          completion?(.failed, refusal)
        } else {
          completion?(.performed, nil)
        }
      }
    case .updates(let command):
      completesLater = true
      updates.perform(command) { [weak self] outcome, text in
        if let completion {
          completion(outcome, text)
        } else if let text {
          self?.overlay.displayBanner(text.split(separator: "\n").first.map(String.init) ?? text)
        }
      }
    case .macro(let command):
      completesLater = true
      performMacroCommand(command, repeatCount: 1) { outcome, message in
        completion?(outcome, message)
      }
    case .dictate(let command):
      performDictationCommand(command)
    case .configReload:
      completesLater = true
      completion?(.performed, reloadConfigNow())
    case .configEdit:
      Self.openConfigurationFile()
    }
    return true
  }

  /// Run a plugin's own command. `count` is the NORMAL count typed before
  /// its key, sent in the one `perform`. Its alert shows wherever it ran;
  /// its output goes to `completion`, or on a banner without one. False when
  /// no loaded plugin owns the command here. The words are held to the
  /// arguments the command's manifest entry declares before anything else:
  /// ones it does not accept run nothing and ask nothing. A command whose
  /// entry declares `confirm` then asks first, from a key, the command line
  /// and the CLI alike, unless the user already said `y` (`confirmed`); the
  /// perform that follows a `y` says so.
  @discardableResult
  func performPluginCommand(
    _ cmd: URLCommand, count: Int = 1, confirmed: Bool = false,
    completion: ((NormalModeCommandOutcome, String?) -> Void)? = nil
  ) -> Bool {
    guard case .pluginCommand(let command, let subcommand, var args) = cmd else { return false }
    let context = pluginSelectorContext()
    if let declared = pluginManager.ownCommandArguments(
      command: command, subcommand: subcommand, in: context)
    {
      guard let canonical = declared.canonical(args) else {
        warnUnsupportedCommand(cmd.diagnosticDescription)
        completion?(
          .failed,
          PluginManager.invalidArgumentsMessage(
            command: command, subcommand: subcommand, args: args))
        return true
      }
      args = canonical
    }
    if !confirmed,
      let prompt = pluginManager.ownCommandConfirmation(
        command: command, subcommand: subcommand, in: context)
    {
      // The question is the outcome; the answer runs the command later.
      presentConfirmation(prompt, command: cmd, repeatCount: count)
      completion?(.performed, nil)
      return true
    }
    let invokePlugin: () -> Bool = {
      self.pluginManager.invoke(
        command: command,
        subcommand: subcommand,
        args: args,
        count: count,
        confirmed: confirmed,
        in: context
      ) { [weak self] result in
        guard result.ok else {
          // The plugin's own reason, when it gave one: shown, and handed to
          // the caller as the failure's text.
          if let reason = result.failureAlert {
            self?.displayCommandWarning(reason)
          } else {
            self?.warnCommandFailure(cmd.diagnosticDescription)
          }
          completion?(.failed, result.error)
          return
        }
        self?.activateCommandTarget(result.targetPID, navigationURL: result.navigationURL)
        self?.presentPluginResult(result, callerPresentsOutput: completion != nil)
        completion?(.performed, result.message)
      }
    }
    if command == "startup", config.plugins.isOfficialPluginEnabled("startup") {
      syncStartupConfigBeforeCommand { [weak self] in
        guard let self else { return }
        if !invokePlugin() {
          self.warnUnsupportedCommand(cmd.diagnosticDescription)
          completion?(.unavailable, nil)
        }
      }
      return true
    }
    let dispatched = invokePlugin()
    if !dispatched {
      warnUnsupportedCommand(cmd.diagnosticDescription)
      completion?(.unavailable, nil)
    }
    return dispatched
  }

  /// An unknown or unsupported command does nothing visible: a typo on the
  /// command line or a key with no handler in this app is not an error worth
  /// a toast. The log keeps the diagnostic, and the CLI still gets its
  /// rejection reply.
  func warnUnsupportedCommand(_ command: String) {
    FlashLog.info(
      "[command] unsupported", fields: ["command": command], source: "core:Command")
  }

  func warnCommandFailure(_ command: String) {
    displayCommandWarning("Command failed or was not handled: \(command). Check :logs for details.")
  }

  /// What a plugin's command shows once it ran: its alert wherever it ran,
  /// and its output on a banner unless the alert or a caller presents it
  /// (the CLI prints it, the command line shows it).
  func presentPluginResult(_ result: PluginCommandResult, callerPresentsOutput: Bool = false) {
    switch result.presentation(callerPresentsOutput: callerPresentsOutput) {
    case .alert(let alert): overlay.displayAlert(alert)
    case .banner(let text): presentPluginResult(text)
    case .nothing: break
    }
  }

  private func presentPluginResult(_ stdout: String?) {
    guard let stdout, !stdout.isEmpty else { return }
    overlay.displayBanner(stdout)
  }

  /// `status set` / `status clear`: `completion` gets nil once the value
  /// landed, or why it could not (no such source).
  func pushStatusSource(_ push: StatusPush, completion: @escaping (String?) -> Void) {
    if let rejection = StatusPush.rejection(
      source: push.source, declared: Set(config.statusBar.sources.keys))
    {
      return completion(rejection)
    }
    guard let controller = statusBarController else { return completion(nil) }
    controller.push(source: push.source, value: push.value) { accepted in
      completion(
        accepted
          ? nil
          : StatusPush.rejection(source: push.source, declared: []))
    }
  }

  func refreshStatusSource(_ source: String, completion: @escaping (String?) -> Void) {
    guard let controller = statusBarController else {
      return completion(
        StatusRefresh.refusal(
          source: source, definition: config.statusBar.sources[source], shown: false))
    }
    controller.refresh(source: source, completion: completion)
  }

  /// A core command that did not run, with why: logged, and shown in the
  /// centred alert.
  func displayCommandFailure(_ name: CommandName, reason: String) {
    FlashLog.warn(
      "[command] failed", fields: ["command": "\(name)", "reason": reason], source: "core:Command")
    overlay.displayAlert(.message(reason, style: .error))
  }

  private func displayCommandWarning(_ message: String) {
    FlashLog.warn("[command] failed", fields: ["message": message], source: "core:Command")
    overlay.displayAlert(.message(message, style: .error))
  }

  private func installDismissObservers() {
    // The user pressing Cmd-Tab, opening Mission Control, clicking another
    // app's window, switching Spaces, etc. should immediately hide the
    // overlay — its hint labels were computed against the previous front
    // app's geometry and would be wrong (and visually confusing) anywhere
    // else. Use the workspace's notification for app switches, plus
    // panel-level resignKey as a belt-and-suspenders catch for cases where
    // focus leaves Flash without an app switch (Spaces, full-screen apps,
    // some screen-saver paths).
    let nc = NSWorkspace.shared.notificationCenter
    let appSwitch = nc.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self else { return }
      self.activeWindowBorder.noteWindowEvent()
      // The inspector's `focused_app` follows every activation, Flash's own too.
      self.debugStateDidChange()
      // Ignore Flash itself activating (it shouldn't, but be safe).
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
        app.bundleIdentifier == Bundle.main.bundleIdentifier
      {
        return
      }
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
        self.lastWindowCloseFocus.appActivated(pid: app.processIdentifier)
        self.terminalInputMappings?.flush()
        self.overlay.relinquishShownStatusPopup(reason: "focus_changed")
        let secureUI = Self.activeWindowBorderSecureUISuspendsSession(
          bundleIdentifier: app.bundleIdentifier)
        self.setSessionSuspended(
          secureUI, source: .secureUI, reason: secureUI ? "secure_ui" : "secure_ui_exit")
        self.applyFocusedApplicationChange(app, emitFocusEvent: true)
        self.refreshNativeFullScreen(pid: app.processIdentifier, reason: "app_activated")
        self.cancelOverlay(departure: .activated(app.processIdentifier))
        // Move the stroke on the activation itself rather than waiting for the
        // new app's first AX geometry notification. `app` is authoritative
        // here; the workspace's frontmost pointer is not yet. With a cached
        // frame the window list is first read by the 80 ms pass, after the
        // activation animation; the later passes run only while it still
        // disagrees, absorbing an app that reports its geometry late.
        self.updateActiveWindowBorder(
          reason: "app_activated", activated: app, read: .onlyWithoutCache)
        self.scheduleActiveWindowBorderReconciliation(
          delaysMs: Self.activeWindowBorderRecoveryDelaysMs, reason: "app_activated",
          endsWhenSettled: true)
        if self.shouldScheduleNormalModeRecaptureAfterWorkspaceActivation() {
          self.scheduleNormalModeRecapture()
        }
      } else {
        self.statusBarController?.updateFocusedApplication(NSWorkspace.shared.frontmostApplication)
        self.cancelOverlay(departure: .focusLost)
        if self.shouldScheduleNormalModeRecaptureAfterWorkspaceActivation() {
          self.scheduleNormalModeRecapture()
        }
      }
    }
    let activeSpace = nc.addObserver(
      forName: NSWorkspace.activeSpaceDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.activeWindowBorder.noteWindowEvent()
      self.lastWindowCloseFocus.cancel()
      self.reconcileFrontmostApplication()
      // Entering or leaving native full screen switches Spaces.
      self.refreshNativeFullScreen(pid: self.lastFocusedApplicationPID, reason: "space_changed")
      // Accessibility lists the active Space's windows: read them all again in one pass.
      self.refreshWindowCatalog()
      // Raising a commit's target can switch Spaces: that is its handoff.
      self.cancelOverlay(departure: .focusLost)
      self.overlay.reassertStatusBar(reason: "space_changed")
      self.scheduleActiveWindowBorderReconciliation(
        delaysMs: [0] + Self.activeWindowBorderRecoveryDelaysMs, reason: "space_changed")
      if self.flashMode == .normal {
        self.scheduleNormalModeRecapture()
      }
    }
    let appLaunched = nc.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self else { return }
      self.registry.scheduleRunningApplicationsRefresh()
      FlashlightIconCache.shared.invalidateDynamicIcons()
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
        // Its first windows, once the launch settles; later ones arrive with
        // its focus and its AX window events.
        if app.activationPolicy == .regular {
          self.windowLayoutManager.appLaunched(
            pid: app.processIdentifier,
            bundleID: app.bundleIdentifier,
            statusBarReservesSpace: self.statusBarVisible,
            statusBarMonitor: self.config.statusBar.monitor)
        }
        self.emitHostEvent(
          PluginEvent(
            .appsLaunched,
            payload: [
              "bundle_id": app.bundleIdentifier ?? "",
              "localized_name": app.localizedName ?? "",
              "pid": Int(app.processIdentifier),
            ],
            bundleID: app.bundleIdentifier))
      } else {
        self.refreshWindowCatalog()
      }
      self.emitRunningApplicationsChanged()
      if self.flashMode == .normal {
        self.scheduleNormalModeRecapture()
      }
    }
    let appTerminated = nc.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self else { return }
      self.activeWindowBorder.noteWindowEvent()
      self.registry.scheduleRunningApplicationsRefresh()
      FlashlightIconCache.shared.invalidateDynamicIcons()
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
        let pid = app.processIdentifier
        self.lastWindowCloseFocus.appTerminated(pid: pid)
        self.windowLayoutManager.appDidTerminate(pid: pid)
        self.pluginManager.appTerminated(pid: pid)
        self.forgetActiveWindowBorderFrames(for: pid)
        // Cmd-Q and a last window that quits the app never pass through
        // `app quit`. Focus the previous app before macOS picks one.
        self.focusAppAfterQuit(of: pid)
        if pid == self.observedFocusedAppPID || self.appNavigation.target != nil {
          self.hideActiveWindowBorder(reason: "app_terminated")
          DispatchQueue.main.async {
            if let aimed = self.appNavigation.target,
              let next = NSRunningApplication(processIdentifier: aimed), !next.isTerminated
            {
              self.applyFocusedApplicationChange(next, emitFocusEvent: true)
            } else {
              self.reconcileFrontmostApplication()
            }
            self.updateActiveWindowBorder(reason: "app_terminated")
            self.scheduleActiveWindowBorderReconciliation(
              delaysMs: Self.activeWindowBorderRecoveryDelaysMs,
              reason: "app_terminated")
          }
        }
        self.emitHostEvent(
          PluginEvent(
            .appsTerminated,
            payload: [
              "bundle_id": app.bundleIdentifier ?? "",
              "localized_name": app.localizedName ?? "",
              "pid": Int(app.processIdentifier),
            ],
            bundleID: app.bundleIdentifier))
      }
      self.emitRunningApplicationsChanged()
    }
    let sessionResigned = nc.addObserver(
      forName: NSWorkspace.sessionDidResignActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.setSessionSuspended(
        true, source: .session, reason: "session_resigned")
    }
    let sessionBecameActive = nc.addObserver(
      forName: NSWorkspace.sessionDidBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.overlay.reassertStatusBar(reason: "session_active")
      self.setSessionSuspended(
        false, source: .session, reason: "session_active")
      // The secure login surface may have activated without a corresponding
      // regular-app activation on the way back. A session switch-in is the
      // authoritative signal that it no longer owns the desktop.
      self.setSessionSuspended(
        false, source: .secureUI, reason: "session_active")
    }
    let screensSlept = nc.addObserver(
      forName: NSWorkspace.screensDidSleepNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.setSessionSuspended(
        true, source: .screens, reason: "screens_sleep")
    }
    let screensWoke = nc.addObserver(
      forName: NSWorkspace.screensDidWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.overlay.reassertStatusBar(reason: "screens_wake")
      self?.setSessionSuspended(
        false, source: .screens, reason: "screens_wake")
    }
    let systemWillSleep = nc.addObserver(
      forName: NSWorkspace.willSleepNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.setSessionSuspended(
        true, source: .systemSleep, reason: "system_sleep")
    }
    let systemWoke = nc.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.overlay.reassertStatusBar(reason: "system_wake")
      self?.setSessionSuspended(
        false, source: .systemSleep, reason: "system_wake")
      self?.dictationController?.prewarmIfEnabled(reason: "wake")
    }
    workspaceTokens = [
      appSwitch, activeSpace, appLaunched, appTerminated,
      sessionResigned, sessionBecameActive, screensSlept, screensWoke,
      systemWillSleep, systemWoke,
    ]

    let screenParameters = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      self.activeWindowBorder.noteWindowEvent()
      self.windowLayoutManager.screenParametersDidChange(
        statusBarReservesSpace: self.statusBarVisible,
        statusBarMonitor: self.config.statusBar.monitor,
        beforeRecoveryPass: { [weak self] in self?.overlay.settleNativeMenuBarHeights() },
        afterRecoveryPass: { [weak self] _ in self?.windowLayoutRecovered() })
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(3_100)) { [weak self] in
        self?.refreshWindowCatalog()
      }
      // OverlayPanel invalidates its screen snapshot from the same notification.
      // Redraw on the next main turn so the border path uses the rebuilt union.
      DispatchQueue.main.async {
        self.updateActiveWindowBorder(reason: "screen_parameters")
        self.scheduleActiveWindowBorderReconciliation(
          delaysMs: Self.activeWindowBorderRecoveryDelaysMs,
          reason: "screen_parameters")
      }
    }
    let appResigned = NotificationCenter.default.addObserver(
      forName: NSApplication.didResignActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      // Deactivation can restore a panel that hidesOnDeactivate left visible,
      // and on Tahoe an app switch sometimes never posts didActivateApplication.
      // Order the popup out on the next turn, once that restoration has run,
      // and only when another app actually holds the front.
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        guard
          NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            != Bundle.main.bundleIdentifier
        else { return }
        self.overlay.relinquishShownStatusPopup(reason: "app_resigned")
      }
    }
    // Flash active in INSERT sends the keys the tap passes to Flash; a
    // surface of its own that needs them keeps it (`IdleActivation`).
    let appActivated = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.handBackActivationIfIdle(reason: "became_active")
    }
    localNotificationTokens = [screenParameters, appResigned, appActivated]

    resignKeyToken = NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification,
      object: overlay,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      // Belt-and-suspenders reconciliation for missed workspace activation
      // notifications. On Tahoe (26), focus can snap back from Flash's panel
      // to another app without `didActivateApplicationNotification`; only
      // updating the status-bar label left app-scoped plugin mappings stale,
      // so terminal chords such as tmux's `cmd+shift+[` leaked to Alacritty.
      self.reconcileFrontmostApplication()
      if !self.hintSession.hints.isEmpty {
        // A key-window session's commit raises its target, which resigns
        // the panel: that is the commit's handoff, not the user leaving.
        self.cancelOverlay(departure: .focusLost)
        return
      }
      if self.overlay.inputMode == .commandLine {
        self.overlay.recoverCommandLineFocusAfterKeyLoss()
        return
      }
      if self.flashMode == .normal {
        self.scheduleNormalModeRecaptureAfterPointerFocusLoss()
      }
    }
  }

  /// Key-path reconcile. The focused app can change through the system app
  /// switcher without a workspace notification landing before the next
  /// keydown, so app-scoped plugin chords must be matched against the actual
  /// frontmost app. This runs inside the tap callback, so it does zero work
  /// when the event already names the observed frontmost pid, one workspace
  /// lookup otherwise, and the full focus refresh only on a real change.
  func reconcileFrontmostApplication(forKeyTargetingPID targetPID: pid_t) {
    if targetPID > 0, targetPID == observedFocusedAppPID { return }
    guard let front = NSWorkspace.shared.frontmostApplication,
      front.processIdentifier != observedFocusedAppPID,
      front.bundleIdentifier != Bundle.main.bundleIdentifier,
      !Self.activeWindowBorderSecureUISuspendsSession(bundleIdentifier: front.bundleIdentifier)
    else { return }
    FlashLog.trace(
      "[focus] key_reconcile target_pid=\(targetPID) observed=\(observedFocusedAppPID ?? 0) "
        + "front=\(front.processIdentifier)")
    // This runs inside the synchronous tap callback. Settle only what this
    // keystroke's swallow decision reads — the observed app and its effective
    // mappings — and let the rest of the focus change (plugin events,
    // running-app snapshots, activation history) follow on the next turn.
    let pid = front.processIdentifier
    observedFocusedAppPID = pid
    cachedFocusedAppIdentity = FocusedAppIdentity(
      app: front, processID: pid, bundleIdentifier: front.bundleIdentifier ?? "")
    UIKitApps.warm(front)
    refreshEffectiveMappings(for: front.bundleIdentifier, allowSynchronousCompile: false)
    DispatchQueue.main.async { [weak self] in
      guard let self, self.observedFocusedAppPID == pid else { return }
      self.applyFocusedApplicationChange(front, emitFocusEvent: true)
    }
  }

  func reconcileFrontmostApplication() {
    guard let front = NSWorkspace.shared.frontmostApplication,
      front.bundleIdentifier != Bundle.main.bundleIdentifier,
      !Self.activeWindowBorderSecureUISuspendsSession(bundleIdentifier: front.bundleIdentifier)
    else { return }
    let changed = observedFocusedAppPID != front.processIdentifier
    cachedFocusedAppIdentity = FocusedAppIdentity(
      app: front, processID: front.processIdentifier,
      bundleIdentifier: front.bundleIdentifier ?? "")
    UIKitApps.warm(front)
    applyFocusedApplicationChange(front, emitFocusEvent: changed)
  }

  func preparePendingApplicationActivation(_ app: NSRunningApplication, reason: String) {
    FlashLog.trace(
      "[focus] prepare_pending reason=\(reason) "
        + "bundle=\(app.bundleIdentifier ?? "") pid=\(app.processIdentifier)")
    refreshFocusDependentState(for: app)
    if flashMode == .normal {
      normalModeTargetPID = app.processIdentifier
    }
  }

  func applyFocusedApplicationChange(_ app: NSRunningApplication, emitFocusEvent: Bool) {
    let pid = app.processIdentifier
    observedFocusedAppPID = pid
    // Another app coming forward ends any native surface of the previous one.
    nativeSurfaceOwnership.end()
    refreshFocusDependentState(for: app)
    if lastDispatchedFocusedAppPID != pid {
      lastDispatchedFocusedAppPID = pid
      cancelPostClickInsertProbeIfAppChanged(to: pid)
      updateTextScope { $0.focusMayHaveChanged(pid: pid) }
      focusRegionTracker.focusMayHaveChanged(pid: pid)
      if modeStore.lifecycle == .running {
        dispatchMode(.focusedAppChanged(pid: pid))
      }
    }
    debugStateDidChange()
    if emitFocusEvent, focusEmissionGate.shouldEmit(pid: pid) {
      overlay.relinquishShownStatusPopup(reason: "focus_changed")
      emitHostEvent(
        PluginEvent(
          .focusChanged,
          payload: [
            "bundle_id": app.bundleIdentifier ?? "",
            "localized_name": app.localizedName ?? "",
            "pid": Int(pid),
          ],
          bundleID: app.bundleIdentifier))
      emitRunningApplicationsChanged()
      recordAppActivation(pid)
      followFocusWithPointer(pid: pid)
    }
    if flashMode == .normal {
      normalModeTargetPID = pid
    }
  }

  private func refreshFocusDependentState(for app: NSRunningApplication) {
    statusBarController?.updateFocusedApplication(app)
    registry.scheduleRunningApplicationsRefresh()
    refreshEffectiveMappings(for: app.bundleIdentifier)
  }

  /// macOS publishes no pasteboard notification, so the core history watches
  /// its change count through the one shared poll scheduler.
  /// Every session-suspension signal lands here: the active-window border
  /// hides, and the shared poll clock holds every registration — nothing a
  /// poll produces can be seen while the displays sleep or the session is
  /// locked or switched out. The last release resumes both.
  func setSessionSuspended(
    _ suspended: Bool, source: ActiveWindowBorderSessionSuspension, reason: String
  ) {
    let poll: PollScheduler.Suspension
    switch source {
    case .session: poll = .session
    case .screens: poll = .screens
    case .systemSleep: poll = .systemSleep
    case .secureUI: poll = .secureUI
    }
    PollScheduler.shared.setSuspended(suspended, reason: poll)
    if suspended { lastWindowCloseFocus.cancel() }
    setActiveWindowBorderSessionSuspended(suspended, source: source, reason: reason)
  }

  /// Start or stop each host event monitor as plugins start or stop
  /// listening to its event.
  func reconcileHostEventSources() {
    // One source serves each pair of events.
    let partner: [String: HostEvent] = [
      HostEvent.userIdle.rawValue: .userActive, HostEvent.usbAttached.rawValue: .usbDetached,
    ]
    hostEventSources.reconcile { event in
      hostEventHasSubscriber(event)
        || partner[event].map { hostEventHasSubscriber($0.rawValue) } == true
    }
    (hostEventSources.source(for: HostEvent.userIdle.rawValue) as? UserIdleMonitor)?.refresh()
    (hostEventSources.source(for: HostEvent.clockMinute.rawValue) as? ClockMinuteMonitor)?
      .refresh()
  }

  /// The minutes `core:clock.minute` announces: every one for a listening
  /// plugin, each listening event monitor's `at` times.
  func clockWants() -> ClockWatch.Wants {
    ClockWatch.Wants(
      everyMinute: hostEventHasClientListener(.clockMinute),
      times: Set(eventMonitorWatches.values.filter(\.listensToClock).flatMap(\.clockTimes)))
  }

  private func announceClockMinute(_ announcement: ClockWatch.Announcement) {
    FlashLog.debug(
      "[events] clock_minute",
      fields: [
        "time": announcement.time.description, "late_s": String(announcement.lateSeconds),
      ])
    emitHostEvent(PluginEvent(.clockMinute, payload: announcement.payload))
  }

  /// The idle times `core:user.idle` announces: each listening event
  /// monitor's `idle`, and the default for a listening plugin.
  func userIdleThresholds() -> [Int] {
    var seconds = Set(eventMonitorWatches.values.filter(\.listensToIdle).map(\.idleSeconds))
    if hostEventHasClientListener(.userIdle) || hostEventHasClientListener(.userActive) {
      seconds.insert(IdleWatch.defaultSeconds)
    }
    return seconds.sorted()
  }

  private func announceUserIdle(_ announcement: IdleWatch.Announcement) {
    switch announcement {
    case .idle(let seconds):
      FlashLog.debug("[events] user_idle", fields: ["seconds": String(seconds)])
      emitHostEvent(PluginEvent(.userIdle, payload: ["seconds": seconds]))
    case .active(let idleSeconds):
      FlashLog.debug("[events] user_active", fields: ["idle_seconds": String(idleSeconds)])
      emitHostEvent(PluginEvent(.userActive, payload: ["idle_seconds": idleSeconds]))
    }
  }

  /// A payload-free change signal: listeners re-read what they show.
  private func emitSignal(_ event: HostEvent) {
    emitHostEvent(PluginEvent(event))
  }

  func configureModuleRegistry() {
    moduleRegistry.register(
      .hints,
      activate: { [weak self] cfg in
        guard let self else { return }
        self.monitor?.updateConfig(cfg)
        self.monitor?.start()
        if !self.hintPoolWarmed {
          self.hintPoolWarmed = true
          self.overlay?.warmPool(count: 128)
        }
        self.overlay?.prewarmHintChipSprites(alphabet: String(cfg.resolvedAlphabet.chars))
      },
      reconfigure: { [weak self] cfg in
        guard let self else { return }
        self.monitor?.updateConfig(cfg)
        self.overlay?.prewarmHintChipSprites(alphabet: String(cfg.resolvedAlphabet.chars))
      },
      deactivate: { [weak self] in
        self?.monitor?.stop()
      })

    moduleRegistry.register(
      .normalMode,
      activate: { _ in },
      reconfigure: { _ in },
      deactivate: {})

    moduleRegistry.register(
      .dictation,
      activate: { [weak self] cfg in
        guard let self else { return }
        let controller = self.ensureDictationController()
        controller.applyConfig(cfg.dictation)
        controller.scheduleStartupPrewarm()
      },
      reconfigure: { [weak self] cfg in
        self?.dictationController?.applyConfig(cfg.dictation)
      },
      deactivate: { [weak self] in
        guard let self else { return }
        self.dictationController?.shutdown()
        self.dictationController = nil
        self.statusBarController?.updateDictation(text: "", state: "")
        self.overlay?.updateDictationPill(.idle, suppressedByStatusBar: true)
      })

    moduleRegistry.register(
      .statusBar,
      activate: { [weak self] cfg in
        self?.applyStatusBarModuleConfig(cfg)
      },
      reconfigure: { [weak self] cfg in
        self?.applyStatusBarModuleConfig(cfg)
      },
      deactivate: { [weak self] in
        guard let self else { return }
        self.statusBarVisible = false
        self.statusBarController?.setBar(enabled: false)
        NativeMenuBarAutoHide.reconcile(hidden: false)
        self.reconcileStatusSurfaceController()
      })

    moduleRegistry.register(
      .widgets,
      activate: { [weak self] cfg in
        guard let self else { return }
        let effective = PluginPresetMerger.merge(
          config: cfg, presets: self.pluginManager.pluginPresets())
        self.statusBarController?.updateWidgets(effective.enabledWidgets.mapValues(\.spec))
        self.widgetController?.apply(
          widgets: effective.enabledWidgets, statusBarReservesSpace: self.statusBarVisible,
          statusBarMonitor: effective.statusBar.monitor,
          hideFromCapture: effective.app.hideFromCapture)
        self.reconcileStatusSurfaceController()
      },
      reconfigure: { [weak self] cfg in
        guard let self else { return }
        let effective = PluginPresetMerger.merge(
          config: cfg, presets: self.pluginManager.pluginPresets())
        self.statusBarController?.updateWidgets(effective.enabledWidgets.mapValues(\.spec))
        self.widgetController?.apply(
          widgets: effective.enabledWidgets, statusBarReservesSpace: self.statusBarVisible,
          statusBarMonitor: effective.statusBar.monitor,
          hideFromCapture: effective.app.hideFromCapture)
        self.reconcileStatusSurfaceController()
      },
      deactivate: { [weak self] in
        guard let self else { return }
        self.statusBarController?.updateWidgets([:])
        self.widgetController?.stop()
        self.reconcileStatusSurfaceController()
      })

    moduleRegistry.register(
      .monitors,
      activate: { [weak self] cfg in
        guard let self else { return }
        let effective = PluginPresetMerger.merge(
          config: cfg, presets: self.pluginManager.pluginPresets())
        self.reconcileMonitorsPlugin(with: effective)
        self.reconcileStatusSurfaceController()
      },
      reconfigure: { [weak self] cfg in
        guard let self else { return }
        let effective = PluginPresetMerger.merge(
          config: cfg, presets: self.pluginManager.pluginPresets())
        self.reconcileMonitorsPlugin(with: effective)
        self.reconcileStatusSurfaceController()
      },
      deactivate: { [weak self] in
        guard let self else { return }
        self.deactivateMonitorsPlugin()
        self.reconcileStatusSurfaceController()
      })

    moduleRegistry.register(
      .flashlight,
      activate: { [weak self] cfg in
        self?.registry?.updateFlashlightConfig(cfg.flashlight)
      },
      reconfigure: { [weak self] cfg in
        guard let self else { return }
        self.registry?.updateFlashlightConfig(cfg.flashlight)
        self.registry?.scheduleRunningApplicationsRefresh()
      },
      deactivate: {})

    moduleRegistry.register(
      .clipboard,
      activate: { [weak self] _ in
        self?.reconcileClipboardMonitor()
      },
      reconfigure: { [weak self] _ in
        self?.reconcileClipboardMonitor()
      },
      deactivate: { [weak self] in
        self?.stopClipboardMonitor()
      })

    moduleRegistry.register(
      .plugins,
      activate: { [weak self] cfg in
        guard let self else { return }
        self.pluginManager.start(config: cfg)
        self.pluginManager.emitRunningApplicationsChanged(
          snapshot: Self.runningApplicationsSnapshot)
      },
      reconfigure: { [weak self] cfg in
        self?.pluginManager.updateConfig(cfg)
      },
      deactivate: { [weak self] in
        self?.pluginManager.suspend()
      })
  }

  func applyStatusBarModuleConfig(_ cfg: Config) {
    let presets = pluginManager.pluginPresets()
    lastAppliedPluginPresets = presets
    let effective = PluginPresetMerger.merge(config: cfg, presets: presets)
    statusBarVisible = effective.statusBar.enabled
    overlay?.statusBarMonitor = effective.statusBar.monitor
    NativeMenuBarAutoHide.reconcile(hidden: statusBarVisible)
    statusBarController?.updateTemplate(
      effective.statusBar.template,
      popupTemplates: effective.textPopups,
      sources: effective.statusBar.sources,
      terminalPopupNames: effective.terminalPopupNames,
      refreshIntervalSeconds: effective.statusBar.refreshIntervalSeconds)
    statusBarController?.setBar(enabled: effective.statusBar.enabled)
    reconcileStatusSurfaceController()
  }

  /// Start `statusBarController` only when at least one active module
  /// (`.statusBar`, `.widgets`, or `.monitors`) has live surfaces to evaluate.
  func reconcileStatusSurfaceController() {
    let needsController =
      (moduleRegistry.isActive(.statusBar) && statusBarVisible)
      || (moduleRegistry.isActive(.widgets) && !config.enabledWidgets.isEmpty)
      || (moduleRegistry.isActive(.monitors) && !config.enabledMonitors.isEmpty)
    if needsController {
      statusBarController?.start()
    } else {
      statusBarController?.stop()
    }
  }

  func reconcileClipboardMonitor() {
    guard moduleRegistry.isActive(.clipboard),
      config.plugins.isOfficialPluginEnabled("clipboard")
    else {
      stopClipboardMonitor()
      return
    }
    // Never in the test runner: the watcher reads the real pasteboard and
    // emits clipboard events at a moment no test chose.
    let filter = ClipboardCaptureFilter.from(pluginSettings: config.plugins.settings["clipboard"])
    if let existing = clipboardMonitor {
      existing.updateFilter(filter)
      return
    }
    guard NSClassFromString("XCTestCase") == nil else { return }
    FlashLog.debug("[clipboard] watcher started")
    let dataDir = pluginManager.dataDir(for: "clipboard")
    clipboardMonitor = ClipboardMonitor(
      filter: filter,
      onChange: { [weak self] item in
        self?.emitClipboardRecordEvent(item, dataDir: dataDir)
      },
      onRestore: { [weak self] id in
        self?.emitHostEvent(
          PluginEvent(.clipboardChanged, payload: ["op": "touch", "id": id]))
      })
    clipboardMonitor?.start()
  }

  func stopClipboardMonitor() {
    guard let monitor = clipboardMonitor else { return }
    monitor.stop()
    clipboardMonitor = nil
    FlashLog.debug("[clipboard] watcher stopped")
  }

  /// Bridge macOS power-source notifications into the plugin event stream.
  /// The sysinfo plugin reads its IOPowerSources snapshot only when this
  /// fires, rather than waking up every N seconds.
  private func startPowerSourceMonitor() {
    powerSourceMonitor = PowerSourceMonitor { [weak self] in
      self?.emitHostEvent(PluginEvent(.powerChanged))
    }
    powerSourceMonitor?.start()
  }

  /// Install the keyboard tap so NORMAL / hints capture no longer needs the
  /// overlay to be the key window. Requires the Accessibility grant (which Flash
  /// already needs); if it's missing the tap won't create and we transparently
  /// fall back to key-window capture.
  func startKeyboardCaptureTap() {
    guard keyboardCaptureTap == nil else { return }
    guard AXIsProcessTrusted() else {
      FlashLog.warn("[tap] no accessibility grant — using key-window capture for normal mode")
      return
    }
    let tap = KeyboardCaptureTap(
      shouldSwallow: { [weak self] event in self?.keyboardTapShouldSwallow(event) ?? .pass },
      handle: { [weak self] event in self?.routeTapCapturedKey(event) },
      handleKeyUp: { [weak self] event in _ = self?.handleLeaderKeyUp(event) },
      keyUpMatters: { [weak self] keyCode in
        self?.config.mode.resolvedHyperMatcher?.mayMatch(keyCode: keyCode) ?? false
      },
      predictTransition: { [weak self] event, speculative in
        self?.predictTapTransition(event, currentSpeculative: speculative)
      },
      handleSwitcherModifierReleased: { [weak self] in
        self?.handleWindowSwitcherModifierReleased()
      })
    tap.setSuspended(frontmostAppIsFullScreen)
    guard tap.start() else { return }
    keyboardCaptureTap = tap
    overlay.keyboardCaptureActive = true
    mappings.setTapActive(true)
  }

  /// Whether the keyboard tap swallows a `keyDown`: the pure
  /// `KeyboardCaptureTap.decide`, then only the effects that decision needs.
  /// Runs on the main thread inside the synchronous tap callback on every
  /// keystroke, so it never resolves the keyboard layout or performs AX IPC.
  /// A mismatched target pid reconciles the active mapping table before the
  /// key is routed. NORMAL is hermetic: `normalModeMappings` carries the same
  /// compiled set the Carbon registry does, and the session tap swallows the
  /// event before Carbon dispatch, so there's no double-fire.
  /// The tap's keyDown decision, with its routing: a swallowed key reaches
  /// `routeTapCapturedKey` unless the decision already acted on it here.
  private func keyboardTapShouldSwallow(_ event: CGEvent) -> KeyboardCaptureTap.KeyDownOutcome {
    let flags = event.flags
    let decision = tapDecision(
      isModifiedChord: flags.contains(.maskCommand) || flags.contains(.maskControl)
        || flags.contains(.maskAlternate),
      isBareEscape: event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Escape)
        && flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty)
    return keyDownOutcome(for: decision, event: event)
  }

  /// What the tap would decide for a Command chord now: `flash resident status`
  /// reads it to say where such a chord goes.
  func modifiedChordDecision() -> KeyboardCaptureTap.Decision {
    tapDecision(isModifiedChord: true, isBareEscape: false)
  }

  /// The tap's decision from the live state, for a key of that shape.
  private func tapDecision(isModifiedChord: Bool, isBareEscape: Bool)
    -> KeyboardCaptureTap.Decision
  {
    let (inputMode, ephemeralPopupShown) = MainActor.assumeIsolated {
      (overlay.inputMode, isBareEscape && overlay.hasActiveStatusPopupPreview)
    }
    return KeyboardCaptureTap.decide(
      isTerminal: modeStore.mode.isTerminal,
      flashMode: flashMode,
      inputMode: inputMode,
      // About in the background is no surface of the keys typed elsewhere.
      aboutWindowVisible: aboutWindowVisible && statusItemController.aboutWindowIsKey,
      aboutWindowOwnsKeyboard: Self.aboutWindowShouldOwnNativeKeyboard(
        visible: aboutWindowVisible, isKey: statusItemController.aboutWindowIsKey,
        hasTransientInput: hintSession.isActive,
        activationInFlight: activationInFlight),
      // This callback is the tap, so a hint session over a menu takes its keys.
      nativeSurfaceSuspended: NativeSurfaceOwnership.ownsKeyboard(
        owned: nativeSurfaceSuspended, hintSessionActive: hintSession.isActive,
        activationInFlight: activationInFlight, tapLive: true),
      isModifiedChord: isModifiedChord,
      isBareEscape: isBareEscape,
      ephemeralPopupShown: ephemeralPopupShown,
      dictationRecording: isBareEscape && dictationController?.state == .recording,
      dockViewShown: missionControlView != nil,
      speculativeMode: keyboardCaptureTap?.speculativeMode)
  }

  private func keyDownOutcome(for decision: KeyboardCaptureTap.Decision, event: CGEvent)
    -> KeyboardCaptureTap.KeyDownOutcome
  {
    let flags = event.flags
    switch decision {
    case .pass:
      return .pass
    case .swallow:
      reconcileFrontmostApplication(
        forKeyTargetingPID: pid_t(event.getIntegerValueField(.eventTargetUnixProcessID)))
      return tapReadsSecureInput() ? .pass : .swallow(route: true)
    case .swallowIfInsertChordIsMapped:
      let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
      reconcileFrontmostApplication(
        forKeyTargetingPID: pid_t(event.getIntegerValueField(.eventTargetUnixProcessID)))
      let mapped =
        keyboardCaptureTap?.speculativeMode == .insert
        ? mappings.hasMapping(virtualKey: keyCode, cgFlags: flags, in: .insert)
        : mappings.hasMapping(virtualKey: keyCode, cgFlags: flags)
      guard mapped else { return .pass }
      return tapReadsSecureInput() ? .pass : .swallow(route: true)
    case .closeEphemeralPopup:
      guard !tapReadsSecureInput() else { return .pass }
      // Out of the synchronous tap callback: hiding a panel is AppKit work.
      // The key is spent here: it must not also reach a mapping or the
      // interpreter, so it is swallowed without being routed.
      DispatchQueue.main.async { [weak self] in
        self?.dismissEphemeralPopupOnEscape()
      }
      return .swallow(route: false)
    case .cancelDictation:
      guard !tapReadsSecureInput() else { return .pass }
      DispatchQueue.main.async { [weak self] in
        self?.cancelDictationOnEscape()
      }
      return .swallow(route: false)
    case .swallowIfNativeSurfaceKeyIsMapped:
      guard !tapReadsSecureInput() else { return .pass }
      let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
      // The surface's own Escape closes it, as without Flash.
      let passesToSurface = MainActor.assumeIsolated {
        guard
          NormalModeInterpreter.passesToNativeSurface(
            virtualKey: keyCode, modifierFlags: flags, mappings: overlay.normalModeMappings)
        else { return false }
        overlay.normalModePending = ""
        overlay.normalModeRepeatAnchor = nil
        return true
      }
      guard !passesToSurface else { return .pass }
      return keyboardTapHasActiveMapping(keyCode: keyCode, flags: flags)
        ? .swallow(route: true) : .pass
    }
  }

  private func dismissEphemeralPopupOnEscape() {
    resetPendingNormalSequence(reason: "escape")
    MainActor.assumeIsolated {
      overlay.dismissEphemeralStatusBarPopup(reason: "escape")
    }
  }

  private func cancelDictationOnEscape() {
    resetPendingNormalSequence(reason: "escape")
    dictationController?.cancel()
  }

  /// Unified synchronous tap transition predictor covering NORMAL->INSERT,
  /// INSERT->NORMAL, HYPER->INSERT, and NORMAL/INSERT/HYPER->COMMAND so rapid
  /// follow-up keys never drop or leak across the deferred main-queue hop.
  func predictTapTransition(
    _ event: NSEvent,
    currentSpeculative: KeyboardCaptureTap.SpeculativeTapMode?
  ) -> KeyboardCaptureTap.SpeculativeTapMode? {
    // Already transitioning into COMMAND: keep follow-up keys queued behind
    // the opener without advancing the token.
    if currentSpeculative == .command { return nil }

    let effectiveMode: Mode
    switch currentSpeculative {
    case .insert: effectiveMode = .insert
    case .normal: effectiveMode = .normal
    case .command, nil: effectiveMode = modeStore.mode
    }

    // INSERT (live or speculative): mapped chords that exit INSERT or open COMMAND.
    if effectiveMode.isInsert {
      guard let action = mappings.action(for: event, in: .insert) else { return nil }
      return Self.speculativeTransition(for: action, currentMode: .insert)
    }

    // Hint sessions own every key until commit/cancel; no speculative mode flip.
    guard !hintSession.isActive else { return nil }

    // The tap callback runs synchronously on the main run loop, so reading
    // `OverlayPanel`'s MainActor-isolated interpreter state via `assumeIsolated`
    // avoids redundant actor hops while sharing the exact lookup table.
    let action = MainActor.assumeIsolated {
      overlay.predictHyperOrNormalAction(
        for: event,
        effectiveMode: effectiveMode,
        currentSpeculative: currentSpeculative,
        hyperMatcher: config.mode.resolvedHyperMatcher,
        leaderAtom: config.mode.resolvedLeaderAtom,
        sequenceTimeoutMs: config.mode.sequenceTimeoutMs,
        whichKeyShown: whichKeyShown,
        mappingAction: { mappings.action(for: $0) })
    }
    guard let action else { return nil }
    return Self.speculativeTransition(for: action, currentMode: effectiveMode)
  }

  /// Pure classifier mapping a resolved `MappingCommand` in `currentMode` to
  /// its synchronous `SpeculativeTapMode`, or nil when capture semantics do not
  /// change.
  static func speculativeTransition(
    for action: MappingCommand, currentMode: Mode
  ) -> KeyboardCaptureTap.SpeculativeTapMode? {
    if case .flashCommand(let command) = action {
      switch command {
      case .insertMode:
        return currentMode.advancedEnabled ? .insert : nil
      case .commandMode, .enterCommand, .flashlight:
        return .command
      case .normalMode, .layerMode:
        return currentMode.isInsert ? .normal : nil
      case .leaveMode:
        switch currentMode {
        case .insert:
          return .normal
        case .layer(let layer) where layer.restoreTo == .insert:
          return .insert
        case .hold(_, let restoreTo) where restoreTo == .insert:
          return .insert
        default:
          return nil
        }
      default:
        if case .layer(let layer) = currentMode, !layer.sticky, !command.changesMode,
          layer.restoreTo == .insert
        {
          return .insert
        }
        return nil
      }
    }
    if case .layer(let layer) = currentMode, !layer.sticky, layer.restoreTo == .insert {
      return .insert
    }
    return nil
  }

  /// The swallow decision's secure-input read. Reads the cached
  /// `secureInputObserved` flag (updated by `core:secure-input` poll, launch,
  /// and hint activations) so every steady-state `keyDown` avoids a HIToolbox
  /// syscall. If secure input was observed on and a key reaches the tap again,
  /// re-check once so leaving a password field restores NORMAL immediately.
  private func tapReadsSecureInput() -> Bool {
    guard secureInputObserved else { return false }
    let enabled = IsSecureEventInputEnabled()
    if !enabled {
      DispatchQueue.main.async { [weak self] in self?.noteSecureInput(false) }
    }
    return enabled
  }

  private func keyboardTapHasActiveMapping(keyCode: UInt32, flags: CGEventFlags) -> Bool {
    mappings.hasMapping(virtualKey: keyCode, cgFlags: flags)
      || (flashMode == .normal && overlay.inputMode == .normal
        && NormalModeInterpreter.recognizesPhysicalKey(
          pending: overlay.normalModePending,
          repeatAnchor: overlay.normalModeRepeatAnchor,
          virtualKey: keyCode,
          modifierFlags: flags,
          mappings: overlay.normalModeMappings))
  }

  /// Dispatch a key the tap swallowed in NORMAL mode. Bare keys (and all hints
  /// keys) go to the overlay interpreter. Modified chords aren't in the
  /// interpreter's compiled set may live in the Carbon matcher or participate
  /// in a multi-key sequence. Try Carbon first, then fall back to the normal
  /// interpreter.
  func routeTapCapturedKey(_ event: NSEvent) {
    MainThreadActivity.note("tap_key")
    cancelPostClickInsertProbe(reason: "key")
    Trace.begin(.key, triggeredAt: event.timestamp) { routeTracedKey(event) }
  }

  private func routeTracedKey(_ event: NSEvent) {
    // HID timestamp → this main-thread turn: the tap-side latency budget.
    if FlashLog.wouldEmit(.trace) {
      FlashLog.trace(
        "[latency] tap_to_route ms="
          + String(
            format: "%.2f", (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000))
    }
    // HYPER is a hold on top of NORMAL routing. Claim the leader, and every
    // key while it is held, before a NORMAL chord or sequence can see them.
    if overlay.inputMode == .normal || modeStore.mode.isHyper {
      if handleLeaderHoldKeyDown(event) { return }
    }
    switch overlay.inputMode {
    case .passive:
      // A chord the tap swallowed in INSERT is an active mapping (see
      // `keyboardTapShouldSwallow`); fire it through the mapping matcher — the
      // same dispatch the Carbon hotkey used, minus the Carbon delivery latency.
      _ = mappings.handle(event: event)
      return
    case .normal:
      // A chord mapping fires natively, with the count typed before it,
      // unless a half-typed sequence continues with the chord
      // (`NormalModeInterpreter.pendingClaimsKey`); anything else half typed
      // the chord breaks.
      let strict = event.modifierFlags.intersection([.command, .control, .option])
      if !strict.isEmpty,
        !NormalModeInterpreter.pendingClaimsKey(
          overlay.normalModePending, event: event, mappings: overlay.normalModeMappings),
        mappings.handle(event: event)
      {
        return
      }
    case .hints, .commandLine:
      break
    }
    overlay.handleTapCapturedKey(event)
  }

  func emitRunningApplicationsChanged() {
    pluginManager.emitRunningApplicationsChanged(snapshot: Self.runningApplicationsSnapshot)
  }

  /// Thread-safe: `NSRunningApplication` properties read atomically.
  static func runningApplicationsSnapshot() -> [[String: Any]] {
    // Regular apps only, as the protocol promises: background helpers and
    // agents (Chrome's automation instances among them) share their app's
    // bundle id and would make plugins act on the same app many times over.
    NSWorkspace.shared.runningApplications.compactMap { app -> [String: Any]? in
      guard let bundleID = app.bundleIdentifier, !app.isTerminated,
        app.activationPolicy == .regular
      else { return nil }
      return [
        "bundle_id": bundleID,
        "localized_name": app.localizedName ?? "",
        "pid": Int(app.processIdentifier),
      ]
    }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  func applicationWillTerminate(_ notification: Notification) {
    // Windows parked for hidden workspaces come back before Flash goes.
    hostPromptInput.cancel()
    pluginManager.hostRPC.hostWindows.shutdown()
    secureInputFixer.stop()
    activationLifecycle.invalidate()
    clearHintSessionState()
    releaseHeldMouseButton(reason: "quit")
    ActionDispatcher.waitForPendingMouseEvents()
    activeWindowBorder.settleSeries &+= 1
    for token in workspaceTokens {
      NSWorkspace.shared.notificationCenter.removeObserver(token)
    }
    workspaceTokens.removeAll()
    for token in localNotificationTokens {
      NotificationCenter.default.removeObserver(token)
    }
    localNotificationTokens.removeAll()
    if let resignKeyToken {
      NotificationCenter.default.removeObserver(resignKeyToken)
      self.resignKeyToken = nil
    }
    pluginStateRefresh.cancel()
    clipboardMonitor?.stop()
    clipboardMonitor = nil
    powerSourceMonitor?.stop()
    powerSourceMonitor = nil
    hostEventSources.stopAll()
    // Stop any monitor or startup plugin runs before tearing down plugins.
    stopMonitorsAndStartupOnShutdown()
    statusBarController?.stopAndWait()
    statusBarController = nil
    dictationController?.shutdown()
    dictationController = nil
    widgetController?.stop()
    widgetController = nil
    terminalInputMappings?.flush()
    overlay.statusPopupController.dismiss()
    overlay.statusTerminals.shutdown()
    monitor?.stop()
    pluginManager.stop()
    telemetry.stop()
    stopDebugServer()
    stopIPCServer()
    frecencyStore?.drain()
    frecencyStore = nil
    commandHistoryStore?.drain()
    commandHistoryStore = nil
    updates.applyAtQuit()
  }

  func configureStatusItem() {
    statusItemController.stateProvider = { [weak self] refreshPermissions in
      self?.statusItemState(refreshPermissions: refreshPermissions) ?? StatusItemState()
    }
    statusItemController.actions = StatusItemActions(
      enterNormalMode: { [weak self] in
        self?.enterNormalMode()
      },
      enterInsertMode: { [weak self] in
        self?.enterInsertMode(.explicitCommand)
      },
      openFlashlight: { [weak self] in
        self?.enterCommandLineMode(
          initialText: URLCommand.flashlightInput(query: nil),
          candidateFinderScope: .all,
          restoreMode: false)
      },
      toggleDictation: { [weak self] in
        self?.performDictationCommand(.toggle)
      },
      toggleStatusBar: { [weak self] in
        self?.toggleStatusBarVisible()
      },
      openConfiguration: {
        Self.openConfigurationFile()
      },
      reloadConfiguration: { [weak self] in
        guard let self else { return }
        let message = self.reloadConfigNow()
        MainActor.assumeIsolated { self.overlay.displayBanner(message) }
      },
      openHelp: { [weak self] in
        self?.showHelp()
      },
      openPluginsInspector: { [weak self] in
        self?.openDebugDashboard(.plugins(id: nil))
      },
      runDoctor: { [weak self] in
        self?.runDoctorCommand()
      },
      openAccessibilitySettings: {
        Self.openAccessibilitySettings()
      },
      checkForUpdates: { [weak self] in
        self?.statusItemController.showAboutAndCheckForUpdates()
      },
      restartFlash: { [weak self] in
        self?.restartResident()
      },
      quit: {
        MainActor.assumeIsolated { NSApp.terminate(nil) }
      })
  }

  func statusItemState(refreshPermissions: Bool) -> StatusItemState {
    if refreshPermissions, NSClassFromString("XCTestCase") == nil {
      cachedAccessibilityGranted = AXIsProcessTrusted()
    }
    let label = MainActor.assumeIsolated { overlay?.modeSurface.label ?? "" }
    return StatusItemState(
      mode: modeStore.mode,
      modeLabel: label.isEmpty ? config.mode.labels.normal : label,
      advancedModeEnabled: modeStore.mode.advancedEnabled,
      dictationEnabled: config.dictation.enabled,
      dictationState: dictationController?.snapshot.state ?? .idle,
      statusBarVisible: statusBarVisible,
      accessibilityGranted: cachedAccessibilityGranted,
      configDiagnosticCount: config.loadingDiagnostics.count,
      failedPluginCount: pluginManager.failedPluginCount)
  }

  /// Session-scoped toggle for the Flash status bar from the native menu bar;
  /// `config reload` reconciles back to `[statusbar] enabled`.
  func toggleStatusBarVisible() {
    statusBarVisible.toggle()
    NativeMenuBarAutoHide.reconcile(hidden: statusBarVisible)
    windowLayoutManager.screenParametersDidChange(
      statusBarReservesSpace: statusBarVisible,
      statusBarMonitor: config.statusBar.monitor,
      forceRecovery: false)
    reconcileStatusSurfaceController()
    if modeStore.lifecycle == .running {
      applyModeOverlay()
    }
    statusItemController.refreshIcon()
  }

  static func openAccessibilitySettings() {
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    else { return }
    NSWorkspace.shared.open(
      url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
  }

  func restartResident() {
    let bundleURL = Bundle.main.bundleURL
    guard bundleURL.pathExtension == "app" else {
      FlashLog.warn("[resident] restart ignored: not running from an .app bundle")
      MainActor.assumeIsolated {
        overlay?.displayBanner("Restart is only available from Flash.app")
      }
      return
    }
    FlashLog.info("[resident] restarting bundle=\(bundleURL.path)")
    UpdateRelaunch.relaunch(bundleURL) { [weak self] error in
      MainActor.assumeIsolated {
        if let error {
          FlashLog.error("[resident] restart failed: \(error)")
          self?.overlay?.displayBanner("Restart failed: \(error.localizedDescription)")
          return
        }
        NSApp.terminate(nil)
      }
    }
  }

}

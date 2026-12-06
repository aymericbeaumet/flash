import AppKit
import ApplicationServices
import FlashCore

/// Accessibility-backed window operations (`window move`, state verbs, switcher
/// raise, tiling placement and parking). Pure geometry and layout planning live
/// in `WindowGeometry.swift`; orchestration and queues live in
/// `WindowLayoutManager.swift`.
enum WindowMover {
  /// Subroles of a window a person works in. Palettes, floating panels and
  /// system dialogs are left out; a window reporting no subrole is kept.
  static let userWindowSubroles: Set<String> = [kAXStandardWindowSubrole, kAXDialogSubrole]

  private static let applyCorrectionAttempts = 2
  private static let applyCorrectionBudgetMs = 120

  // MARK: - Accessibility readers

  private static func copyAttributes(_ element: AXUIElement, _ names: [String]) -> (
    status: AXError, values: [Any]?
  ) {
    var raw: CFArray?
    let status = AXUIElementCopyMultipleAttributeValues(
      element, names as CFArray, AXCopyMultipleAttributeOptions(), &raw)
    guard status == .success, let values = raw as? [Any], values.count == names.count else {
      return (status, nil)
    }
    return (status, values)
  }

  private static func decodeAXRect(
    position rawPos: Any, size rawSize: Any, primaryHeight: CGFloat
  ) -> CGRect? {
    guard CFGetTypeID(rawPos as CFTypeRef) == AXValueGetTypeID(),
      CFGetTypeID(rawSize as CFTypeRef) == AXValueGetTypeID()
    else { return nil }
    let posValue = rawPos as! AXValue
    let sizeValue = rawSize as! AXValue
    guard AXValueGetType(posValue) == .cgPoint, AXValueGetType(sizeValue) == .cgSize else {
      return nil
    }
    var pos = CGPoint.zero
    var size = CGSize.zero
    AXValueGetValue(posValue, .cgPoint, &pos)
    AXValueGetValue(sizeValue, .cgSize, &size)
    return nsRectFromAX(position: pos, size: size, primaryHeight: primaryHeight)
  }

  static func readBoolean(_ element: AXUIElement, attribute: String) -> Bool? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
      let raw, CFGetTypeID(raw) == CFBooleanGetTypeID()
    else { return nil }
    return CFBooleanGetValue((raw as! CFBoolean))
  }

  static func readString(_ element: AXUIElement, attribute: String) -> String? {
    var raw: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success
      ? raw as? String : nil
  }

  /// Read the AX position + size and convert to NSScreen coordinates (Y-up).
  static func readWindowFrameInNSCoords(window: AXUIElement, primaryHeight: CGFloat) -> CGRect? {
    guard let values = copyAttributes(window, [kAXPositionAttribute, kAXSizeAttribute]).values
    else { return nil }
    return decodeAXRect(position: values[0], size: values[1], primaryHeight: primaryHeight)
  }

  /// One window's full catalog read in a single batched AX IPC: frame,
  /// minimized state, role, subrole, title, window number, and whether its
  /// subrole is user-switchable.
  struct CatalogWindowRead: Equatable, Sendable {
    var title: String
    var minimized: Bool
    var switchable: Bool
    var frame: CGRect
    var role: String?
    var subrole: String?
    var windowNumber: CGWindowID?

    init(
      title: String,
      minimized: Bool = false,
      switchable: Bool = true,
      frame: CGRect = .zero,
      role: String? = kAXWindowRole as String,
      subrole: String? = kAXStandardWindowSubrole as String,
      windowNumber: CGWindowID? = nil
    ) {
      self.title = title
      self.minimized = minimized
      self.switchable = switchable
      self.frame = frame
      self.role = role
      self.subrole = subrole
      self.windowNumber = windowNumber
    }
  }

  /// How a window element answered a catalog read.
  enum CatalogWindowAnswer: Equatable, Sendable {
    case window(CatalogWindowRead)
    /// It is no window any more: it closed.
    case gone
    /// Its app did not answer in time.
    case unresponsive
  }

  private static let catalogWindowAttributes = [
    kAXPositionAttribute,
    kAXSizeAttribute,
    kAXMinimizedAttribute,
    kAXRoleAttribute,
    kAXSubroleAttribute,
    kAXTitleAttribute,
    "AXWindowNumber",
  ]

  /// Read one window's catalog metadata and geometry in a single batched AX IPC.
  static func readCatalogWindow(
    _ element: AXUIElement, primaryHeight: CGFloat?
  ) -> CatalogWindowAnswer {
    AXUIElementSetMessagingTimeout(element, 1)
    let batch = copyAttributes(element, catalogWindowAttributes)
    guard batch.status != .cannotComplete else { return .unresponsive }
    guard batch.status == .success, let values = batch.values, values.count == 7,
      let role = values[3] as? String, role == kAXWindowRole as String
    else { return .gone }
    let subrole = values[4] as? String
    let switchable = subrole.map { userWindowSubroles.contains($0) } ?? true
    let minimized =
      CFGetTypeID(values[2] as CFTypeRef) == CFBooleanGetTypeID()
      && CFBooleanGetValue((values[2] as! CFBoolean))
    let title = values[5] as? String ?? ""
    let windowNumber: CGWindowID? = (values[6] as? NSNumber).flatMap {
      $0.uint64Value > 0 && $0.uint64Value <= UInt32.max ? CGWindowID($0.uint32Value) : nil
    }
    let frame =
      primaryHeight.flatMap {
        decodeAXRect(position: values[0], size: values[1], primaryHeight: $0)
      } ?? .zero
    return .window(
      CatalogWindowRead(
        title: title, minimized: minimized, switchable: switchable, frame: frame,
        role: role, subrole: subrole, windowNumber: windowNumber))
  }

  /// A window's frame, minimized state and subrole in one batched AX read.
  static func readWindowGeometry(
    window: AXUIElement, primaryHeight: CGFloat, subroles: Set<String>? = userWindowSubroles
  ) -> (frame: CGRect, minimized: Bool, subrole: String?)? {
    let names = [
      kAXPositionAttribute, kAXSizeAttribute, kAXMinimizedAttribute,
      kAXRoleAttribute, kAXSubroleAttribute,
    ]
    guard let values = copyAttributes(window, names).values else { return nil }
    return parseWindowGeometry(values, primaryHeight: primaryHeight, subroles: subroles)
  }

  static func parseWindowGeometry(
    _ values: [Any], primaryHeight: CGFloat, subroles: Set<String>? = userWindowSubroles
  ) -> (frame: CGRect, minimized: Bool, subrole: String?)? {
    guard values.count == 5, values[3] as? String == kAXWindowRole as String,
      subroles.map({ allowed in (values[4] as? String).map(allowed.contains) ?? true }) ?? true,
      let frame = decodeAXRect(position: values[0], size: values[1], primaryHeight: primaryHeight)
    else { return nil }
    let minimized =
      CFGetTypeID(values[2] as CFTypeRef) == CFBooleanGetTypeID()
      && CFBooleanGetValue((values[2] as! CFBoolean))
    return (frame, minimized, values[4] as? String)
  }

  static func focusedWindowIsFullScreen(pid: pid_t) -> Bool? {
    guard let window = resolveWindow(AXApp.make(pid: pid))?.window else { return nil }
    AXUIElementSetMessagingTimeout(window, AXApp.defaultMessagingTimeout)
    return readBoolean(window, attribute: "AXFullScreen")
  }

  /// Resolve focused / main / frontmost window in one batched AX IPC, falling
  /// back lazily only when the batch failed without timing out.
  static func resolveWindow(_ axApp: AXUIElement) -> (window: AXUIElement, source: String)? {
    let startedAt = DispatchTime.now()
    let batch = copyAttributes(
      axApp, [kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXWindowsAttribute])
    if let values = batch.values {
      if let window = windowElement(values[0]) { return (window, "focused") }
      if let window = windowElement(values[1]) { return (window, "main") }
      if let windows = values[2] as? [AXUIElement], let window = windows.first {
        return (window, "windows")
      }
    }
    guard
      windowLookupFallbacksMayAnswer(
        afterBatch: batch.status, elapsedMs: elapsedMs(since: startedAt),
        timeoutMs: Double(AXApp.defaultMessagingTimeout) * 1_000)
    else {
      var pid: pid_t = 0
      AXUIElementGetPid(axApp, &pid)
      FlashLog.warn("[placement] window lookup abandoned pid=\(pid) reason=ax_timeout")
      return nil
    }
    for (attribute, source) in [
      (kAXFocusedWindowAttribute, "focused_fallback"),
      (kAXMainWindowAttribute, "main_fallback"),
    ] {
      var raw: CFTypeRef?
      if AXUIElementCopyAttributeValue(axApp, attribute as CFString, &raw) == .success,
        let raw, let window = windowElement(raw)
      {
        return (window, source)
      }
    }
    var windowsRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRaw)
      == .success, let windows = windowsRaw as? [AXUIElement], let window = windows.first
    {
      return (window, "windows_fallback")
    }
    return nil
  }

  private static func windowElement(_ value: Any) -> AXUIElement? {
    CFGetTypeID(value as CFTypeRef) == AXUIElementGetTypeID() ? (value as! AXUIElement) : nil
  }

  // MARK: - Window actions

  /// Raise `window` as its app's main and focused window, optionally activating `pid` on main.
  static func raiseWindow(_ window: AXUIElement, pid: pid_t, activate: Bool = true) {
    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
    _ = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    if activate { activateProcess(pid) }
  }

  static func activateProcess(_ pid: pid_t) {
    DispatchQueue.main.async {
      guard let app = NSRunningApplication(processIdentifier: pid) else { return }
      RunningApplicationActivation.activate(app, restoringMinimizedWindows: false)
    }
  }

  /// Validate `window` as a live window of `pid`, unminimize it and raise it.
  static func raiseSwitcherWindow(_ window: AXUIElement, pid: pid_t) -> Bool {
    var owner: pid_t = 0
    guard AXUIElementGetPid(window, &owner) == .success, owner == pid else { return false }
    AXUIElementSetMessagingTimeout(window, 1)
    guard readString(window, attribute: kAXRoleAttribute) == kAXWindowRole as String else {
      return false
    }
    if readBoolean(window, attribute: kAXMinimizedAttribute) == true,
      AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        != .success
    {
      return false
    }
    raiseWindow(window, pid: pid, activate: false)
    return true
  }

  @discardableResult
  static func setWindowState(
    _ action: WindowStateAction, targetPID: pid_t, restoreWindow: AXUIElement? = nil
  ) -> AXUIElement? {
    let axApp = AXApp.make(pid: targetPID)
    let window: AXUIElement?
    switch action {
    case .restore:
      if let restoreWindow {
        window = restoreWindow
      } else {
        var raw: CFTypeRef?
        guard
          AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &raw) == .success,
          let windows = raw as? [AXUIElement]
        else { return nil }
        window = windows.first { readBoolean($0, attribute: kAXMinimizedAttribute) == true }
      }
    case .minimize, .fullscreen:
      window = resolveWindow(axApp)?.window
    }
    guard let window else {
      FlashLog.warn("[window] no target window for pid \(targetPID)")
      return nil
    }
    AXUIElementSetMessagingTimeout(window, AXApp.defaultMessagingTimeout)

    let attribute: String
    let desired: Bool
    switch action {
    case .minimize:
      attribute = kAXMinimizedAttribute
      desired = true
      if readBoolean(window, attribute: attribute) == true { return nil }
    case .restore:
      attribute = kAXMinimizedAttribute
      desired = false
      guard readBoolean(window, attribute: attribute) == true else { return nil }
    case .fullscreen(let state):
      attribute = "AXFullScreen"
      guard let current = readBoolean(window, attribute: attribute) else {
        FlashLog.warn("[window] full screen unsupported for pid \(targetPID)")
        return nil
      }
      desired = state == .on ? true : state == .off ? false : !current
      if desired == current { return window }
    }
    guard
      AXUIElementSetAttributeValue(
        window, attribute as CFString, desired ? kCFBooleanTrue : kCFBooleanFalse) == .success
    else {
      FlashLog.warn("[window] cannot set \(attribute) for pid \(targetPID)")
      return nil
    }
    if case .restore = action {
      _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
      activateProcess(targetPID)
    }
    return window
  }

  static func move(
    _ params: MoveWindowParams, targetPID: pid_t, bundleIdentifier: String?,
    screens: [WindowScreenLayout], window explicitWindow: AXUIElement? = nil,
    existingLayout: (AXUIElement) -> WindowLayout?
  ) -> MoveResult? {
    let startedAt = DispatchTime.now()
    let axApp = AXApp.make(pid: targetPID)
    return GeckoAccessibility.withWindowManagement(
      pid: targetPID, bundleIdentifier: bundleIdentifier, app: axApp
    ) { axApp, prepareGeometry in
      let resolveStart = DispatchTime.now()
      guard
        let resolution = explicitWindow.map({ (window: $0, source: "observed") })
          ?? resolveWindow(axApp)
      else {
        FlashLog.warn("[window] no AX window for pid \(targetPID)")
        return nil
      }
      let window = resolution.window
      let resolveMs = elapsedMs(since: resolveStart)
      AXUIElementSetMessagingTimeout(window, AXApp.defaultMessagingTimeout)
      guard let primaryHeight = primaryHeight(in: screens) else { return nil }
      let frameStart = DispatchTime.now()
      guard
        let currentFrame = readWindowFrameInNSCoords(window: window, primaryHeight: primaryHeight)
      else { return nil }
      let frameMs = elapsedMs(since: frameStart)
      let currentIndex = screenIndex(forFrame: currentFrame, screens: screens)
      let targetIndex = relativeScreenIndex(
        from: currentIndex, offset: params.screen, screens: screens)
      let targetScreen = screens[targetIndex]
      guard
        let plan = framePlan(
          currentFrame: currentFrame, from: screens[currentIndex], to: targetScreen,
          currentLayout: existingLayout(window), requestedLayout: params.layout,
          requestedPartial: params.partial, screenChanged: targetIndex != currentIndex)
      else { return nil }
      prepareGeometry()
      let applyStart = DispatchTime.now()
      let placement = apply(
        rect: plan.frame, toWindow: window, axApp: axApp, primaryHeight: primaryHeight,
        bundleIdentifier: bundleIdentifier, from: currentFrame, within: targetScreen.usableFrame)
      let applyMs = elapsedMs(since: applyStart)
      let totalMs = elapsedMs(since: startedAt)
      let writes =
        placement.writes.isEmpty ? "none" : placement.writes.map(\.rawValue).joined(separator: ",")
      let timing =
        "pid=\(targetPID) bundle=\(bundleIdentifier ?? "-") source=\(resolution.source) "
        + "writes=\(writes) corrections=\(placement.corrections) outcome=\(placement.outcome) "
        + "resolve_ms=\(String(format: "%.2f", resolveMs)) frame_ms=\(String(format: "%.2f", frameMs)) "
        + "apply_ms=\(String(format: "%.2f", applyMs)) total_ms=\(String(format: "%.2f", totalMs))"
      FlashLog.debug("[window] placed \(timing)")
      if totalMs >= 100 {
        FlashLog.warn(
          "[window] slow \(timing) layout=\(plan.layout.map { description(of: $0) } ?? "arbitrary")"
        )
      }
      return MoveResult(
        window: window, layout: plan.layout, screen: targetScreen,
        previousFrame: currentFrame, appliedFrame: plan.frame)
    }
  }

  private static func shouldDisableEnhancedUI(
    engine: AppTraits.Engine?, driver: WindowGeometryDriver
  ) -> Bool {
    let previous = engine == .gecko ? nil : driver.enhancedUserInterface()
    return shouldTemporarilyDisableEnhancedUserInterface(
      currentValue: previous,
      isSettable: previous == true && driver.enhancedUserInterfaceIsSettable(),
      engine: engine)
  }

  @discardableResult
  static func apply(
    rect nsRect: CGRect, toWindow window: AXUIElement, axApp: AXUIElement,
    primaryHeight: CGFloat, bundleIdentifier: String?, from current: CGRect, within bounds: CGRect
  ) -> Placement {
    var pid: pid_t = 0
    AXUIElementGetPid(axApp, &pid)
    AXUIElementSetMessagingTimeout(window, AXApp.defaultMessagingTimeout)
    return apply(
      rect: nsRect, from: current, within: bounds,
      engine: AppTraits.of(bundleIdentifier: bundleIdentifier, pid: pid).engine,
      driver: .live(window: window, app: axApp, primaryHeight: primaryHeight),
      bundleIdentifier: bundleIdentifier)
  }

  static func apply(
    rect nsRect: CGRect, from current: CGRect, within bounds: CGRect,
    engine: AppTraits.Engine?, driver: WindowGeometryDriver, bundleIdentifier: String?
  ) -> Placement {
    let planned = frameWrites(from: current, to: nsRect, within: bounds)
    guard !planned.isEmpty else {
      return Placement(outcome: .converged, writes: [], corrections: 0)
    }
    let disableEnhanced = shouldDisableEnhancedUI(engine: engine, driver: driver)
    if disableEnhanced { driver.setEnhancedUserInterface(false) }
    var enhancedRestored = false
    defer { if disableEnhanced, !enhancedRestored { driver.setEnhancedUserInterface(true) } }

    var writes: [WindowFrameWrite] = []
    func perform(_ plan: [WindowFrameWrite]) {
      for write in plan {
        driver.write(write, nsRect)
        writes.append(write)
      }
    }
    func corrections(after actual: CGRect?) -> [WindowFrameWrite] {
      actual.map { frameWrites(from: $0, to: nsRect, within: bounds) } ?? [.position, .size]
    }

    perform(planned)
    var actual = driver.frame()
    var converged = actual.map { framesMatchPlacement($0, nsRect) } ?? false
    let budget = DispatchTime.now() + .milliseconds(Self.applyCorrectionBudgetMs)
    var attempt = 0
    while !converged, attempt < Self.applyCorrectionAttempts, DispatchTime.now() < budget {
      attempt += 1
      perform(corrections(after: actual))
      actual = driver.frame()
      converged = actual.map { framesMatchPlacement($0, nsRect) } ?? false
    }

    if disableEnhanced {
      driver.setEnhancedUserInterface(true)
      enhancedRestored = true
      actual = driver.frame()
      if actual.map({ framesMatchPlacement($0, nsRect) }) != true {
        driver.setEnhancedUserInterface(false)
        perform(corrections(after: actual))
        driver.setEnhancedUserInterface(true)
        actual = driver.frame()
      }
      converged = actual.map { framesMatchPlacement($0, nsRect) } ?? false
    }

    if !converged {
      FlashLog.warn(
        "[window] unconverged bundle=\(bundleIdentifier ?? "unknown") "
          + "target=\(NSStringFromRect(nsRect)) "
          + "actual=\(actual.map(NSStringFromRect) ?? "unreadable") corrections=\(attempt)")
    }
    return Placement(
      outcome: converged ? .converged : actual == nil ? .unreadable : .refused,
      writes: writes, corrections: attempt)
  }

  /// Park a hidden-workspace window by moving its top-left corner while
  /// suppressing Gecko accessibility and `AXEnhancedUserInterface` animations.
  static func park(
    window: AXUIElement, pid: pid_t, bundleIdentifier: String?,
    topLeft: CGPoint, primaryHeight: CGFloat
  ) {
    let axApp = AXApp.make(pid: pid)
    AXUIElementSetMessagingTimeout(window, AXApp.defaultMessagingTimeout)
    let engine = AppTraits.of(bundleIdentifier: bundleIdentifier, pid: pid).engine
    GeckoAccessibility.withWindowManagement(
      pid: pid, bundleIdentifier: bundleIdentifier, app: axApp, needsWake: false
    ) { axApp, prepareGeometry in
      prepareGeometry()
      var writeStatus: AXError = .success
      var driver = WindowGeometryDriver.live(
        window: window, app: axApp, primaryHeight: primaryHeight)
      driver.write = { _, rect in
        var point = ScreenPoint<NSSpace>(rect.origin).toAX(primaryHeight: primaryHeight).cgPoint
        guard let value = AXValueCreate(.cgPoint, &point) else {
          writeStatus = .failure
          return
        }
        writeStatus = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
      }
      park(topLeft: topLeft, engine: engine, driver: driver)
      if writeStatus != .success {
        FlashLog.debug(
          "[tiling] park_failed", fields: ["pid": String(pid), "status": "\(writeStatus.rawValue)"])
      }
    }
  }

  static func park(topLeft: CGPoint, engine: AppTraits.Engine?, driver: WindowGeometryDriver) {
    let disableEnhanced = shouldDisableEnhancedUI(engine: engine, driver: driver)
    if disableEnhanced { driver.setEnhancedUserInterface(false) }
    defer { if disableEnhanced { driver.setEnhancedUserInterface(true) } }
    driver.write(.position, CGRect(origin: topLeft, size: .zero))
  }
}

/// Accessibility calls one window placement makes, in NSScreen coordinates.
struct WindowGeometryDriver {
  var frame: () -> CGRect?
  var write: (WindowFrameWrite, CGRect) -> Void
  var enhancedUserInterface: () -> Bool?
  var enhancedUserInterfaceIsSettable: () -> Bool
  var setEnhancedUserInterface: (Bool) -> Void

  static func live(
    window: AXUIElement, app: AXUIElement, primaryHeight: CGFloat
  ) -> WindowGeometryDriver {
    WindowGeometryDriver(
      frame: {
        WindowMover.readWindowFrameInNSCoords(window: window, primaryHeight: primaryHeight)
      },
      write: { write, rect in
        switch write {
        case .size:
          var size = rect.size
          if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
          }
        case .position:
          var position = ScreenRect<NSSpace>(rect).toAX(primaryHeight: primaryHeight).origin.cgPoint
          if let value = AXValueCreate(.cgPoint, &position) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
          }
        }
      },
      enhancedUserInterface: { WindowMover.readBoolean(app, attribute: "AXEnhancedUserInterface") },
      enhancedUserInterfaceIsSettable: {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(
          app, "AXEnhancedUserInterface" as CFString, &settable) == .success && settable.boolValue
      },
      setEnhancedUserInterface: { enabled in
        AXUIElementSetAttributeValue(
          app, "AXEnhancedUserInterface" as CFString, enabled ? kCFBooleanTrue : kCFBooleanFalse)
      })
  }
}

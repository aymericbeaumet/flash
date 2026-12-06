import AppKit
import ApplicationServices
import FlashCore
import FlashProviders

/// Hints beyond app windows (`mouse target --scope=system`): the Dock, the
/// menu bar (focused app's menu titles + status items), and Notification
/// Center collected together. The Dock, focused app's menu titles, and
/// Notification Center are read through their AX trees under the existing
/// Accessibility grant, and status items come from WindowServer geometry
/// (`CGWindowListCopyWindowInfo`, layer 25, geometry only — never content).
/// Every commit is a click `ActionDispatcher` posts.
extension AppDelegate {
  /// Provider of Dock items in `--scope=system`.
  static let dockProviderID = "system_dock"
  /// Provider of menu-bar targets (app menu titles and status items) in
  /// `--scope=system`. Committing one opens a menu that owns the keyboard, so
  /// the commit path suspends NORMAL for it (the right-click context-menu rule).
  static let menuBarProviderID = "system_menubar"
  static let notificationsProviderID = "system_notifications"
  /// Role of a status-item target, which has WindowServer geometry but no AX
  /// element.
  static let statusItemHintRole = "FlashStatusItem"

  static func hintOpensMenuBarMenu(_ target: JumpTarget) -> Bool {
    target.providerID == menuBarProviderID
  }

  /// Where a committed hint aims before its target resolves.
  /// - Bigram and word text-jump hints (`mouse text`) keep exact glyph-edge
  ///   caret positions (`BigramMatcher` / `WordMatcher`).
  /// - Every other hint aims at the centre of its rendered hint chip
  ///   (`chipFrame` when supplied from `OverlayPanel.display(hints:)`, else
  ///   `HintBadgeLayout.primaryFrame` for `placement` and `fontSize`). When the
  ///   chip centre sits outside `target.effectiveAnchorRect` (`.above`/`.below`
  ///   placement, straddling a tiny control or text-input top border, or
  ///   collision-nudged outside the target), it clamps to the nearest interior
  ///   point so the click still hits the target.
  static func hintCommitPoint(
    for hint: AssignedHint,
    fontSize: CGFloat,
    placement: HintPlacement = .corner,
    chipFrame: CGRect? = nil,
    selectingThrough: Bool = false
  ) -> CGPoint {
    let target = hint.target
    let provider = target.providerID
    if provider == BigramTextCollector.providerID {
      return BigramMatcher.clickPoint(in: target.frame, selectingThrough: selectingThrough)
    }
    if provider == BigramTextCollector.wordProviderID {
      return WordMatcher.clickPoint(in: target.frame)
    }
    let resolvedChip =
      chipFrame
      ?? HintBadgeLayout.primaryFrame(
        for: target,
        size: CGSize(
          width: OverlayPanel.chipWidth(forLabelLength: hint.display.count, fontSize: fontSize),
          height: OverlayPanel.chipHeight(forFontSize: fontSize)),
        placement: placement)
    return clampPointInside(
      CGPoint(x: resolvedChip.midX, y: resolvedChip.midY), rect: target.effectiveAnchorRect)
  }

  static func clampPointInside(_ point: CGPoint, rect: CGRect) -> CGPoint {
    guard !rect.isNull, rect.width > 0, rect.height > 0 else { return point }
    let insetX = min(2, rect.width / 2)
    let insetY = min(2, rect.height / 2)
    return CGPoint(
      x: min(rect.maxX - insetX, max(rect.minX + insetX, point.x)),
      y: min(rect.maxY - insetY, max(rect.minY + insetY, point.y)))
  }

  /// Combines Dock, Menu Bar (app titles + status items), and Notification
  /// Center targets into one `--scope=system` target list.
  static func systemSurfaceTargets(
    menuTitles: [JumpTarget],
    statusItems: [JumpTarget],
    notifications: [JumpTarget],
    dock: [JumpTarget]
  ) -> [JumpTarget] {
    menuTitles + statusItems + notifications + dock
  }

  /// `mouse target --scope=system`: collect and label Dock + Menu Bar
  /// (focused app's menu titles and status items) + Notification Center
  /// together, preserving all occlusion filters for each surface.
  func activateSystemScopeHints(_ command: MouseCommand) {
    guard prepareHintActivation(.system(command)) else { return }
    let token = activationLifecycle.begin()
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let screenH = ScreenSpace.primaryHeight
    let windowEntries = WindowSnapshot.readEntries(primaryH: screenH)
    let statusWindows = WindowSnapshot.readStatusItemWindows()
    let screenSnapshot = OverlayPanel.currentScreenSnapshot()
    let screens = screenSnapshot.screens.map { (frame: $0.frame, notch: $0.notch) }
    let displayFrames = screenSnapshot.screens.map(\.frame)
    let syntheticOccluders = currentSyntheticOccluders()
    let elevatedStatusBarBands =
      statusBarVisible && !overlay.statusBarYieldsToNativeMenuBar && !frontmostAppIsFullScreen
      ? overlay.statusBarPaintedBands
      : []
    let runningApps = NSWorkspace.shared.runningApplications
    let dockPID = runningApps.first(where: { $0.bundleIdentifier == "com.apple.dock" })?
      .processIdentifier
    let notificationPID = runningApps.first(where: {
      $0.bundleIdentifier == NotificationCenterSurface.bundleIdentifier
    })?.processIdentifier
    // The flashlight or the command bar may hold activation; the menus on
    // screen belong to the app that owns the menu bar.
    let menuOwner =
      NSWorkspace.shared.menuBarOwningApplication
      .flatMap { $0.processIdentifier == ownPID ? nil : $0 }
      ?? currentNonFlashRunningApplication()
    let ownerPID = menuOwner?.processIdentifier
    let ownerBundle = menuOwner?.bundleIdentifier
    applyModeOverlay()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let rawMenus =
        ownerPID.map {
          Self.menuTitleTargets(
            pid: $0, bundleIdentifier: ownerBundle, screenH: screenH,
            screens: displayFrames)
        } ?? []
      let menus = Self.filterMenuTitleTargets(
        rawMenus, screens: screens, elevatedStatusBarBands: elevatedStatusBarBands)
      let statusItems = Self.statusItemTargets(
        statusWindows, ownPID: ownPID, screenH: screenH,
        screens: screens, elevatedStatusBarBands: elevatedStatusBarBands)

      let notifications: [JumpTarget]
      if let notificationPID {
        let rawNotifications = Self.notificationTargets(pid: notificationPID, screenH: screenH)
        if let windowEntries {
          notifications = Self.filterNotificationTargets(
            rawNotifications, notificationPID: notificationPID, entries: windowEntries,
            displayFrames: displayFrames, syntheticOccluders: syntheticOccluders,
            ownPID: ownPID)
        } else {
          notifications = rawNotifications
        }
      } else {
        notifications = []
      }

      let dock: [JumpTarget]
      if let dockPID {
        let rawDock = Self.dockTargets(pid: dockPID, screenH: screenH)
        dock = Self.filterDockTargets(
          rawDock, dockPID: dockPID, entries: windowEntries ?? [],
          displayFrames: displayFrames, syntheticOccluders: syntheticOccluders,
          ownPID: ownPID)
      } else {
        dock = []
      }

      let targets = Self.systemSurfaceTargets(
        menuTitles: menus, statusItems: statusItems, notifications: notifications, dock: dock)
      DispatchQueue.main.async {
        guard let self, self.activationLifecycle.complete(token: token) else { return }
        self.presentSystemSurfaceHints(targets, command: command)
      }
    }
  }

  /// Visible menu-bar regions across displays after removing hardware camera
  /// notches and any elevated Flash status bar bands (which sit at layer 26
  /// above both menu titles and status items when not yielding).
  static func menuBarVisibleRegions(
    screens: [(frame: CGRect, notch: CGRect?)],
    elevatedStatusBarBands: [CGRect] = []
  ) -> [CGRect] {
    var regions: [CGRect] = []
    let barOccluders = elevatedStatusBarBands.filter { !$0.isNull && !$0.isEmpty }
    for screen in screens where !screen.frame.isNull && !screen.frame.isEmpty {
      var occluders = barOccluders
      if let notch = screen.notch, !notch.isNull, !notch.isEmpty {
        occluders.append(notch)
      }
      regions.append(
        contentsOf: WindowSnapshot.visibleFragments(of: screen.frame, under: occluders))
    }
    return regions
  }

  /// Filter menu title targets against display bounds minus camera notches and
  /// elevated Flash status bar bands.
  static func filterMenuTitleTargets(
    _ targets: [JumpTarget],
    screens: [(frame: CGRect, notch: CGRect?)],
    elevatedStatusBarBands: [CGRect] = []
  ) -> [JumpTarget] {
    let regions = menuBarVisibleRegions(
      screens: screens, elevatedStatusBarBands: elevatedStatusBarBands)
    guard !regions.isEmpty else { return [] }
    return targets.compactMap { TargetFinalizer.clipToVisibleRegions($0, in: regions) }
  }

  /// Filter Dock targets against display bounds and higher-z occluding windows
  /// (plus synthetic occluders), dropping auto-hidden/off-display icons and
  /// icons covered by higher-layer overlays.
  static func filterDockTargets(
    _ targets: [JumpTarget],
    dockPID: pid_t,
    entries: [WindowSnapshot.Entry],
    displayFrames: [CGRect],
    syntheticOccluders: [CGRect] = [],
    ownPID: pid_t = getpid()
  ) -> [JumpTarget] {
    let validDisplays = displayFrames.filter { !$0.isNull && !$0.isEmpty }
    guard !validDisplays.isEmpty else { return [] }
    let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
    var occluders: [CGRect] = []
    if let dockIndex = entries.firstIndex(where: {
      $0.pid == dockPID && $0.occludes && $0.layer >= dockLayer
    }) {
      for entry in entries[..<dockIndex]
      where entry.occludes && entry.pid != dockPID && entry.pid != ownPID {
        occluders.append(entry.nsBounds)
      }
    } else {
      for entry in entries
      where entry.occludes && entry.layer >= dockLayer && entry.pid != dockPID
        && entry.pid != ownPID
      {
        occluders.append(entry.nsBounds)
      }
    }
    for rect in syntheticOccluders where !rect.isNull && !rect.isEmpty {
      occluders.append(rect)
    }
    var regions: [CGRect] = []
    for display in validDisplays {
      regions.append(contentsOf: WindowSnapshot.visibleFragments(of: display, under: occluders))
    }
    guard !regions.isEmpty else { return [] }
    return targets.compactMap { TargetFinalizer.clipToVisibleRegions($0, in: regions) }
  }

  /// Filter Notification Center targets against Notification Center's unoccluded
  /// WindowServer visible regions (clipped to displays, minus higher-z covers
  /// and synthetic occluders).
  static func filterNotificationTargets(
    _ targets: [JumpTarget],
    notificationPID: pid_t,
    entries: [WindowSnapshot.Entry],
    displayFrames: [CGRect],
    syntheticOccluders: [CGRect] = [],
    ownPID: pid_t = getpid()
  ) -> [JumpTarget] {
    let validDisplays = displayFrames.filter { !$0.isNull && !$0.isEmpty }
    var regions: [CGRect] = []
    for (index, entry) in entries.enumerated()
    where entry.pid == notificationPID && entry.occludes && !entry.nsBounds.isEmpty {
      regions.append(
        contentsOf: WindowSnapshot.visibleRegions(
          ofEntryAt: index,
          in: entries,
          ignoringPids: [ownPID],
          displayFrames: validDisplays.isEmpty ? nil : validDisplays,
          syntheticOccluders: syntheticOccluders))
    }
    guard !regions.isEmpty else { return [] }
    return targets.compactMap { TargetFinalizer.clipToVisibleRegions($0, in: regions) }
  }

  /// The menu owner's `AXMenuBarItem`s on screen, in bar order.
  private static func menuTitleTargets(
    pid: pid_t, bundleIdentifier: String?, screenH: CGFloat, screens: [CGRect]
  ) -> [JumpTarget] {
    let app = AXApp.make(pid: pid)
    return AXMenuBar.items(of: app).enumerated().compactMap { index, item in
      guard
        let target = AccessibilityProvider.captureTarget(
          element: item, id: "menu_bar_item_\(pid)_\(index)", pid: pid, screenH: screenH,
          providerID: menuBarProviderID, bundleIdentifier: bundleIdentifier),
        target.role == "AXMenuBarItem",
        screens.contains(where: { $0.intersects(target.frame) })
      else { return nil }
      return target
    }
  }

  /// Notification Center's pressable elements as targets. They carry no pid:
  /// Notification Center never becomes the frontmost app, so the commit must
  /// not wait for it to activate; the notification's own app comes forward
  /// when the click opens it.
  private static func notificationTargets(pid: pid_t, screenH: CGFloat) -> [JumpTarget] {
    let elements = NotificationCenterSurface.pressableElements(
      in: NotificationCenterSurface.readWindows(pid: pid, screenH: screenH))
    return elements.enumerated().compactMap { index, element in
      guard
        let target = AccessibilityProvider.captureTarget(
          element: element, id: "notification_\(index)", pid: pid, screenH: screenH,
          providerID: notificationsProviderID,
          bundleIdentifier: NotificationCenterSurface.bundleIdentifier)
      else { return nil }
      return JumpTarget(
        id: target.id, frame: target.frame, visibleFrame: target.visibleFrame,
        anchorRect: target.anchorRect, role: target.role,
        accessibilityLabel: target.accessibilityLabel, url: target.url,
        resolveClickPoint: target.resolveClickPoint, isTextInput: target.isTextInput,
        isWindowChrome: target.isWindowChrome, priority: target.priority,
        providerID: target.providerID)
    }
  }

  static func statusItemTargets(
    _ windows: [WindowSnapshot.StatusItemWindow], ownPID: pid_t, screenH: CGFloat,
    screens: [(frame: CGRect, notch: CGRect?)] = [],
    elevatedStatusBarBands: [CGRect] = []
  ) -> [JumpTarget] {
    // Layer 25 (`.statusBar`) windows are the menu-bar extras. Geometry only;
    // Flash's own click windows are excluded by pid. Transparent extras
    // (`alpha <= 0.05`) and items behind the camera notch or Flash's elevated
    // status bar are dropped.
    let screenRegions: [CGRect]? =
      screens.isEmpty
      ? nil
      : menuBarVisibleRegions(screens: screens, elevatedStatusBarBands: elevatedStatusBarBands)
    let barOccluders = elevatedStatusBarBands.filter { !$0.isNull && !$0.isEmpty }
    var targets: [JumpTarget] = []
    for window in windows {
      guard
        window.layer == NSWindow.Level.statusBar.rawValue,
        window.ownerPID != ownPID,
        window.alpha > 0.05,
        window.cgBounds.width >= 8, window.cgBounds.width <= 400,
        window.cgBounds.height >= 8, window.cgBounds.height <= 44
      else { continue }
      let frame = ScreenRect<AXSpace>(window.cgBounds)
        .toNS(primaryHeight: screenH).cgRect
      let ownerPID = window.ownerPID
      let windowNumber = window.windowNumber
      let layer = window.layer
      let candidate = JumpTarget(
        id: "status_item_\(ownerPID)_\(windowNumber)",
        frame: frame,
        role: Self.statusItemHintRole,
        accessibilityLabel: window.ownerName,
        pid: ownerPID,
        resolveClickPoint: { preferred in
          guard
            let current = HintWindowSnapshot.current(
              pid: ownerPID, primaryHeight: screenH, windowNumber: windowNumber),
            current.layer == layer
          else { return nil }
          return JumpTarget.relocatedClickPoint(preferred, from: frame, to: current.frame)
        },
        providerID: menuBarProviderID)
      if let screenRegions {
        guard let clipped = TargetFinalizer.clipToVisibleRegions(candidate, in: screenRegions)
        else { continue }
        targets.append(clipped)
      } else if !barOccluders.isEmpty {
        let frags = WindowSnapshot.visibleFragments(of: frame, under: barOccluders)
        guard let clipped = TargetFinalizer.clipToVisibleRegions(candidate, in: frags)
        else { continue }
        targets.append(clipped)
      } else {
        targets.append(candidate)
      }
    }
    return targets
  }

  private func presentSystemSurfaceHints(_ targets: [JumpTarget], command: MouseCommand) {
    guard !targets.isEmpty else {
      FlashLog.debug("[system] no_targets")
      endHintActivationEmpty(bundleIdentifier: nil, path: "no_targets", surface: "system")
      applyModeOverlay()
      return
    }
    hintSession.sourceAppPID = nil
    hintSession.command = command
    hintSession.surface = .targets
    hintSession.prefix = ""
    overlay.debugConfig = config.debug
    let hints = assignHints(targets)
    activationLifecycle.invalidate()
    hintSession.hints = hints
    applyModeOverlay()
    presentHints(
      hints, prepared: .miss, outcome: .miss, bundleIdentifier: nil, surface: "system")
    FlashLog.debug("[system] displayed targets=\(hints.count)")
  }

  private static func dockTargets(pid: pid_t, screenH: CGFloat) -> [JumpTarget] {
    let app = AXApp.make(pid: pid)
    var listRaw: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &listRaw)
        == .success,
      let lists = listRaw as? [AXUIElement]
    else { return [] }
    var targets: [JumpTarget] = []
    for list in lists {
      var childrenRaw: CFTypeRef?
      guard
        AXUIElementCopyAttributeValue(list, kAXChildrenAttribute as CFString, &childrenRaw)
          == .success,
        let children = childrenRaw as? [AXUIElement]
      else { continue }
      for child in children {
        var roleRaw: CFTypeRef?
        guard
          AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRaw)
            == .success,
          (roleRaw as? String) == "AXDockItem"
        else { continue }
        if let target = AccessibilityProvider.captureTarget(
          element: child, id: "dock_item_\(targets.count)", pid: pid, screenH: screenH,
          providerID: Self.dockProviderID, bundleIdentifier: "com.apple.dock")
        {
          targets.append(target)
        }
      }
    }
    return targets
  }
}

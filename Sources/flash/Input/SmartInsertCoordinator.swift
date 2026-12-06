import AppKit
import FlashCore

/// Main-thread-only weak reference wrapper allowing `FocusRegionTracker.axQueue`
/// work items to hand results back to `AppDelegate` on `DispatchQueue.main`
/// without capturing a non-`Sendable` `AppDelegate` reference off-main.
private final class WeakSmartInsertOwner: @unchecked Sendable {
  weak var value: AppDelegate?
  init(_ value: AppDelegate) { self.value = value }
}

/// Shared pre-probe state written and read exclusively on
/// `FocusRegionTracker.axQueue` (serial), pairing pre-click focus identity
/// with hit-test results without locking.
final class PreClickProbeBox: @unchecked Sendable {
  var beforeFocused: AXElementToken?
  var hitResult: AXHitTestResult?
}

/// Frontmost non-Flash window across all WindowServer layers at a pointer
/// point, paired with its owning bundle identifier.
struct TopmostSurface: Equatable, Sendable {
  let pid: pid_t
  let layer: Int
  let bundleIdentifier: String?
}

extension AppDelegate {
  /// Default settle delays for cancellable post-click / post-command focus
  /// change probes (fast local focus move at 40 ms, slower web/Electron
  /// composer mount at 130 ms).
  static let postClickInsertProbeDelaysMs = [40, 130]

  /// Cancel any in-flight post-click focus-change probe or forwarded
  /// physical-click INSERT completion. Called on every keypress, mode change,
  /// app switch, or new click.
  func cancelPostClickInsertProbe(reason: String) {
    postClickInsertProbePID = nil
    postClickInsertProbeToken &+= 1
    if FlashLog.wouldEmit(.trace) {
      FlashLog.trace("[mode] insert_probe_cancel reason=\(reason)")
    }
  }

  /// Cancel an in-flight probe only when focus moved to an app other than the
  /// one being clicked/probed (so clicking a background window does not cancel
  /// its own probe or forwarded click when macOS activates that window).
  func cancelPostClickInsertProbeIfAppChanged(to newPID: pid_t) {
    if postClickInsertProbePID == newPID { return }
    cancelPostClickInsertProbe(reason: "focused_app_changed")
  }

  /// Snapshot `pid`'s currently focused element on `FocusRegionTracker.axQueue`
  /// before a click or command lands, so post-click probes can distinguish a
  /// newly-focused editable input from one that was already focused beforehand.
  func captureBeforeFocusForProbe(pid: pid_t?) -> PreClickProbeBox? {
    guard let pid, pid > 0 else { return nil }
    let box = PreClickProbeBox()
    FocusRegionTracker.axQueue.async {
      box.beforeFocused = NormalModeDispatcher.focusedElementToken(pid: pid)
    }
    return box
  }

  /// Whether `point` falls on one of Flash's own interactive windows
  /// (`statusBarClickWindows`, a visible status popup, or the About window).
  func pointHitsFlashInteractiveWindow(_ point: CGPoint) -> Bool {
    if overlay.hitsFlashInteractiveWindow(at: point) { return true }
    if let aboutFrame = statusItemController.visibleAboutWindowFrame,
      aboutFrame.contains(point)
    {
      return true
    }
    return false
  }

  /// Read both the topmost non-Flash window across ALL layers and the top
  /// external interaction app context at `point` from a single WindowServer
  /// snapshot (or from `topmostSurfaceProvider` in tests).
  func resolvePointerTarget(at point: CGPoint) -> (
    surface: TopmostSurface?, context: AppContext?
  ) {
    let flashBundleID = Bundle.main.bundleIdentifier ?? "com.flash.app"
    if let provider = topmostSurfaceProvider {
      let surface = provider(point)
      let context: AppContext?
      if let surface,
        let bundleID = surface.bundleIdentifier, !bundleID.isEmpty,
        !SmartInsertPolicy.systemChromeBundleIdentifiers.contains(bundleID),
        bundleID != flashBundleID
      {
        context = AppContext(
          bundleIdentifier: bundleID,
          processID: surface.pid,
          runningApp: .current,
          frontWindowFrame: .zero,
          allScreensFrame: .zero)
      } else {
        context = nil
      }
      return (surface, context)
    }
    let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard
      let entries = WindowSnapshot.readEntries(opts, primaryH: ScreenSpace.primaryHeight)
    else {
      return (nil, nil)
    }
    let topmost = WindowSnapshot.topmostWindowAt(
      point: point, entries: entries, ignoringPids: [getpid()])
    let surface: TopmostSurface? = topmost.map { entry in
      let bundleID =
        monitor.cachedCoveringInteractionOwner(for: entry.pid)?.bundleIdentifier
        ?? NSRunningApplication(processIdentifier: entry.pid)?.bundleIdentifier
      return TopmostSurface(pid: entry.pid, layer: entry.layer, bundleIdentifier: bundleID)
    }
    let context = monitor.context(
      at: point, entries: entries, excludingBundleIdentifier: flashBundleID)
    return (surface, context)
  }

  /// Whether `point` on `surface` is a safe external app window eligible for
  /// direct INSERT entry.
  func isDirectInsertSurface(
    at point: CGPoint,
    surface: TopmostSurface?,
    includeYieldingStatusBar: Bool
  ) -> Bool {
    SmartInsertPolicy.isDirectInsertExternalAppSurface(
      topmostLayer: surface?.layer,
      bundleIdentifier: surface?.bundleIdentifier,
      flashBundleIdentifier: Bundle.main.bundleIdentifier,
      hitsFlashWindow: pointHitsFlashInteractiveWindow(point),
      pointIsInMenuBar: Self.pointIsInMenuBar(point),
      statusBarYieldsToNativeMenuBar: includeYieldingStatusBar
        && overlay.statusBarYieldsToNativeMenuBar)
  }

  /// Schedule a bounded, token-scoped off-main focus-change probe at `delaysMs`.
  /// Cancelled immediately on any keypress, mode change, app change, or new
  /// click. Never enters INSERT on links or when focus stays on a previously
  /// focused element without a direct editable hit-test.
  func schedulePostFocusChangeInsertProbe(
    pid: pid_t?,
    entry: InsertEntry,
    beforeBox: PreClickProbeBox?,
    hitPoint: CGPoint?,
    delaysMs: [Int] = AppDelegate.postClickInsertProbeDelaysMs,
    existingToken: UInt64? = nil
  ) {
    guard let pid, pid > 0, modeStore.mode == .normal, !nativeSurfaceSuspended else { return }
    let token: UInt64
    if let existingToken {
      token = existingToken
    } else {
      postClickInsertProbeToken &+= 1
      token = postClickInsertProbeToken
    }
    postClickInsertProbePID = pid
    let box = beforeBox ?? PreClickProbeBox()
    let owner = WeakSmartInsertOwner(self)
    for (passIndex, delayMs) in delaysMs.enumerated() {
      let runPass: @Sendable () -> Void = {
        guard let delegate = owner.value,
          delegate.postClickInsertProbeToken == token,
          delegate.modeStore.mode == .normal,
          !delegate.nativeSurfaceSuspended,
          !delegate.hintSession.isActive,
          !delegate.activationInFlight,
          delegate.probeTargetAppMatches(pid: pid)
        else { return }
        let shouldHitTest = passIndex == 0 && hitPoint != nil
        FocusRegionTracker.axQueue.async {
          var hitEditable = false
          var hitWasLink = false
          if let priorHit = box.hitResult {
            hitEditable = priorHit.isEditable
            hitWasLink = priorHit.isLink
          } else if shouldHitTest, let hitPoint {
            let hit = NormalModeDispatcher.hitTestEditable(at: hitPoint, pid: pid, maxDepth: 4)
            box.hitResult = hit
            hitEditable = hit.isEditable
            hitWasLink = hit.isLink
          }
          var afterEditable = false
          var afterPresent = false
          var isSame = false
          if !hitEditable, !hitWasLink,
            let after = NormalModeDispatcher.focusedElementToken(pid: pid)
          {
            afterPresent = true
            if let before = box.beforeFocused {
              isSame = (after == before)
            }
            if !isSame || box.beforeFocused == nil {
              afterEditable = NormalModeDispatcher.isEditableElement(after.element, maxDepth: 4)
            }
          }
          let enter = SmartInsertPolicy.shouldEnterInsertAfterProbe(
            hitEditable: hitEditable,
            hitWasLink: hitWasLink,
            beforeFocusedPresent: box.beforeFocused != nil,
            afterFocusedPresent: afterPresent,
            afterFocusedEditable: afterEditable,
            isSameElement: isSame)
          guard enter else { return }
          DispatchQueue.main.async {
            guard let delegate = owner.value,
              delegate.postClickInsertProbeToken == token,
              delegate.modeStore.mode == .normal,
              !delegate.nativeSurfaceSuspended,
              !delegate.hintSession.isActive,
              !delegate.activationInFlight,
              delegate.probeTargetAppMatches(pid: pid)
            else { return }
            delegate.enterInsertMode(entry)
          }
        }
      }
      if delayMs <= 0 {
        runPass()
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: runPass)
      }
    }
  }

  private func probeTargetAppMatches(pid: pid_t) -> Bool {
    guard let current = currentNonFlashRunningApplication()?.processIdentifier else {
      return normalModeTargetPID == nil || normalModeTargetPID == pid
    }
    return current == pid
  }
}

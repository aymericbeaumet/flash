import AppKit
import os

/// Cooperative cancellation token for background AX walks so a newer activation
/// or structural mutation aborts a doomed walk within <1 ms.
public final class WalkCancellationToken: Sendable {
  private let cancelled = OSAllocatedUnfairLock(initialState: false)

  public init() {}

  public var isCancelled: Bool {
    cancelled.withLock { $0 }
  }

  public func cancel() {
    cancelled.withLock { $0 = true }
  }
}

// @unchecked Sendable: `runningApp` is `NSRunningApplication`, which Apple has
// not annotated `Sendable`. Each `AppContext` is constructed once on the main
// thread from a focus snapshot and treated as immutable thereafter; provider
// walks and source resolvers only read its fields from background queues.
public struct AppContext: @unchecked Sendable {
  /// Where an Accessibility walk of the app starts.
  public enum WalkRoot: Sendable, Equatable {
    /// The app's focused (else main, else first) window: every app surface.
    case focusedWindow
    /// The app's top-level elements that meet `frontWindowFrame`: a surface
    /// that is not the app's focused window, such as a system dialog in front
    /// of another app, a Picture in Picture player, or the Stage Manager strip
    /// (`mouse target --scope=screen`).
    case elementsInFrame
    /// The app's open menus (a context menu and its open submenus), which
    /// are children of the application, not of any window: `f` while a
    /// context menu is up labels its items.
    case openMenus

    /// The root an activation walks: the open menus when `openMenuPID`, the
    /// app whose menu reported opening, is the target and Flash reads keys
    /// through the session tap (becoming key would close the menu); else the
    /// target's focused window.
    public static func activation(openMenuPID: pid_t?, targetPID: pid_t, tapLive: Bool) -> WalkRoot
    {
      openMenuPID == targetPID && tapLive ? .openMenus : .focusedWindow
    }
  }

  public struct Display: Sendable, Equatable {
    public let frame: CGRect
    public let scale: CGFloat

    public init(frame: CGRect, scale: CGFloat) {
      self.frame = frame
      self.scale = scale
    }
  }

  /// Screen geometry captured on main, safe to use during background discovery.
  public let displays: [Display]

  /// Match the window's largest display overlap; do not guess across an ambiguous boundary.
  public var displayScale: CGFloat? {
    guard !frontWindowFrame.isEmpty, !frontWindowFrame.isInfinite,
      [
        frontWindowFrame.minX, frontWindowFrame.minY, frontWindowFrame.width,
        frontWindowFrame.height,
      ].allSatisfy({ $0.isFinite })
    else { return nil }
    var largestArea: CGFloat = 0
    var scales: Set<CGFloat> = []
    for display in displays {
      let intersection = frontWindowFrame.intersection(display.frame)
      guard !intersection.isEmpty, !intersection.isInfinite else { continue }
      let area = intersection.width * intersection.height
      guard area.isFinite, area > 0 else { continue }
      if area > largestArea {
        largestArea = area
        scales = [display.scale]
      } else if area == largestArea {
        scales.insert(display.scale)
      }
    }
    guard scales.count == 1, let scale = scales.first, scale.isFinite, scale > 0 else {
      return nil
    }
    return scale
  }

  public let bundleIdentifier: String
  public let processID: pid_t
  public let runningApp: NSRunningApplication
  public let frontWindowFrame: CGRect
  public let allScreensFrame: CGRect
  public let walkRoot: WalkRoot
  /// The `.focusedWindow` element the frame step already resolved, so the
  /// walk starts there without asking the app for its focused window again.
  public let walkedWindow: AXUIElement?
  /// The WindowServer `CGWindowID` of the active walked window, when known, so
  /// occlusion matching and activation-only OCR hint discovery target the exact window.
  public let activeWindowNumber: CGWindowID?
  /// The `.openMenus` walk's roots: the menus the app reported opening, plus
  /// any `AXMenu` child of its application element.
  public let menus: [AXUIElement]
  /// Unoccluded visible fragments of the walked window computed by
  /// `WindowSnapshot`, when available, so providers can prune occluded targets
  /// before fetching expensive Tier-2 accessibility strings.
  public let visibleRegions: [CGRect]?
  /// True when an async-tree process (Chromium/Electron/Flutter) has already
  /// been woken and confirmed healthy, allowing walks to skip redundant wake
  /// attribute writes.
  public let accessibilityTreeWoken: Bool
  /// Cooperative cancellation token checked by background AX walks.
  public let cancellationToken: WalkCancellationToken?

  public init(
    bundleIdentifier: String,
    processID: pid_t,
    runningApp: NSRunningApplication,
    frontWindowFrame: CGRect,
    allScreensFrame: CGRect,
    displays: [Display] = [],
    walkRoot: WalkRoot = .focusedWindow,
    walkedWindow: AXUIElement? = nil,
    activeWindowNumber: CGWindowID? = nil,
    menus: [AXUIElement] = [],
    visibleRegions: [CGRect]? = nil,
    accessibilityTreeWoken: Bool = false,
    cancellationToken: WalkCancellationToken? = nil
  ) {
    self.bundleIdentifier = bundleIdentifier
    self.processID = processID
    self.runningApp = runningApp
    self.frontWindowFrame = frontWindowFrame
    self.allScreensFrame = allScreensFrame
    self.displays = displays
    self.walkRoot = walkRoot
    self.walkedWindow = walkedWindow
    self.activeWindowNumber = activeWindowNumber
    self.menus = menus
    self.visibleRegions = visibleRegions
    self.accessibilityTreeWoken = accessibilityTreeWoken
    self.cancellationToken = cancellationToken
  }
}

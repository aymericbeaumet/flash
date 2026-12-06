import AppKit
import FlashCore
import Foundation

/// Z-order snapshot of every on-screen window, with each window's
/// genuinely-visible portion already computed. Built from a single
/// `CGWindowListCopyWindowInfo` call.
///
/// The painter's algorithm: iterate windows front → back (the order
/// CGWindowList returns them in). For each window, subtract every
/// already-seen (higher-z) window's bounds from this one's. What's left
/// is the part of the window the user can actually see. Then push this
/// window's bounds onto the occluder list so the next window down gets
/// chopped by it too.
///
/// Higher-layer windows (the Dock, the menu bar, status items, the
/// notification centre) are kept as occluders. For other applications,
/// same-pid interaction layers may become the active surface when they sit
/// above the main window — this is how NSPopover/status-item/password-manager
/// popups are scoped without hinting sibling windows behind them.
struct WindowSnapshot {
  struct Entry: Equatable {
    let pid: pid_t
    let layer: Int
    /// NSScreen-coord bounds (origin bottom-left of primary).
    let nsBounds: CGRect
    /// A fully transparent window covers nothing.
    var alpha: Double = 1
    /// WindowServer window ID (`kCGWindowNumber`), 0 when absent.
    var windowNumber: CGWindowID = 0

    var occludes: Bool { alpha > 0.05 }
  }

  /// Zero-bridge status-bar extra geometry read for `mouse menubar`.
  struct StatusItemWindow: Equatable {
    let ownerPID: pid_t
    let windowNumber: CGWindowID
    let layer: Int
    let cgBounds: CGRect
    let ownerName: String?
    /// WindowServer alpha (`kCGWindowAlpha`); windows with `alpha <= 0.05` are invisible.
    var alpha: Double = 1
  }

  /// All on-screen windows in z-order (front-most first).
  let entries: [Entry]

  /// Per-pid disjoint rectangles in NSScreen coords that represent the
  /// pid's currently-visible pixels (after intersecting with `displayFrames`
  /// and subtracting every higher-z window and `syntheticOccluders`). Empty
  /// for pids that are fully occluded.
  let visibleRegions: [pid_t: [CGRect]]

  /// Front-most interaction surface for the focused pid, before occlusion
  /// subtraction. Providers that need full-surface geometry (tmux cell
  /// math, popovers, modal panels) use this frame; AppMonitor filters
  /// returned targets against `visibleRegions` afterward.
  let activeWindowFrame: CGRect?

  /// WindowServer `CGWindowID` of the matched active surface when present.
  let activeWindowNumber: CGWindowID?

  /// Display bounds used to clip windows before occluder subtraction (`nil` in
  /// offscreen unit/oracle tests).
  let displayFrames: [CGRect]?

  /// Synthetic occluders subtracted alongside higher-z windows (Flash's
  /// elevated status bar bands, visible hover popup panel, and hardware notch).
  let syntheticOccluders: [CGRect]

  init(
    entries: [Entry],
    visibleRegions: [pid_t: [CGRect]],
    activeWindowFrame: CGRect?,
    activeWindowNumber: CGWindowID? = nil,
    displayFrames: [CGRect]? = nil,
    syntheticOccluders: [CGRect] = []
  ) {
    self.entries = entries
    self.visibleRegions = visibleRegions
    self.activeWindowFrame = activeWindowFrame
    self.activeWindowNumber = activeWindowNumber
    self.displayFrames = displayFrames
    self.syntheticOccluders = syntheticOccluders
  }

  /// What covers the focused window: its WindowServer frame, window number,
  /// display topology, synthetic occluders, and the fragments of it left
  /// visible, sorted. A prepared model carries the signature its walk saw, and
  /// a lookup that recomputes a different one is a miss: whether another app's
  /// window, a Flash popup/bar, a display change, or a same-frame sibling
  /// window changed since the walk is window-list state no AX event reports, so
  /// the same window list always yields the same hints and never a stale set.
  struct OcclusionSignature: Equatable {
    let frame: CGRect
    let fragments: [CGRect]
    let windowNumber: CGWindowID?
    let displayFrames: [CGRect]
    let syntheticOccluders: [CGRect]

    private static func sortedRects(_ rects: [CGRect]) -> [CGRect] {
      rects.sorted {
        ($0.minX, $0.minY, $0.width, $0.height) < ($1.minX, $1.minY, $1.width, $1.height)
      }
    }

    init(
      frame: CGRect,
      fragments: [CGRect],
      windowNumber: CGWindowID? = nil,
      displayFrames: [CGRect] = [],
      syntheticOccluders: [CGRect] = []
    ) {
      self.frame = frame
      self.fragments = Self.sortedRects(fragments)
      self.windowNumber = windowNumber
      self.displayFrames = Self.sortedRects(displayFrames)
      self.syntheticOccluders = Self.sortedRects(syntheticOccluders)
    }

    /// Nil when the snapshot found no surface for `pid`.
    init?(snapshot: WindowSnapshot, pid: pid_t) {
      guard let frame = snapshot.activeWindowFrame else { return nil }
      self.init(
        frame: frame,
        fragments: snapshot.visibleRegions[pid] ?? [],
        windowNumber: snapshot.activeWindowNumber,
        displayFrames: snapshot.displayFrames ?? [],
        syntheticOccluders: snapshot.syntheticOccluders)
    }
  }

  /// The one door to `CGWindowListCopyWindowInfo`, and it always opens on main.
  ///
  /// The call synchronizes with this process's pending Core Animation
  /// transaction while holding the WindowServer connection lock. Issued from a
  /// background thread it deadlocks against a main-thread commit that carries
  /// WindowServer actions until SkyLight's 500 ms timeout, freezing main with
  /// it (sampled: `SLSConnectionSynchronizeSLSCATransaction` against
  /// `SLSConnectionSetLastSLSCATransaction`). On main the two can never
  /// overlap. Background callers hop with `DispatchQueue.main.sync`, so main
  /// must never wait synchronously on a queue that reads the window list.
  static func rawWindowList(
    _ options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
  ) -> CFArray? {
    guard Thread.isMainThread else { return DispatchQueue.main.sync { rawWindowList(options) } }
    return CGWindowListCopyWindowInfo(options, kCGNullWindowID)
  }

  static func readEntries(
    _ options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements],
    primaryH: CGFloat
  ) -> [Entry]? {
    rawWindowList(options).map { entries(from: $0, primaryH: primaryH) }
  }

  /// Pure lookup of an on-screen window's NSScreen bounds by `CGWindowID`.
  static func windowFrame(for windowNumber: CGWindowID, in entries: [Entry]) -> CGRect? {
    guard windowNumber != kCGNullWindowID else { return nil }
    return entries.first(where: { $0.windowNumber == windowNumber })?.nsBounds
  }

  /// Looks up the current NSScreen bounds for one on-screen window through
  /// `rawWindowList` (main-thread-safe, never calling `CGWindowListCopyWindowInfo`
  /// off main). Safe to invoke from `commitQueue` during OCR commit revalidation.
  static func windowFrame(
    for windowNumber: CGWindowID,
    primaryH: CGFloat = ScreenSpace.primaryHeight
  ) -> CGRect? {
    guard windowNumber != kCGNullWindowID else { return nil }
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let entries = readEntries(options, primaryH: primaryH) else { return nil }
    return windowFrame(for: windowNumber, in: entries)
  }

  /// Zero-bridge CoreGraphics-space bounds of main-menu-level windows (top-left
  /// origin), used for native menu bar height measurement and reveal detection.
  static func readMenuBarWindowBounds(
    _ options: CGWindowListOption,
    excludingPID: pid_t? = nil
  ) -> [CGRect]? {
    rawWindowList(options).map { menuBarWindowBounds(from: $0, excludingPID: excludingPID) }
  }

  static func menuBarWindowBounds(from rawInfo: CFArray, excludingPID: pid_t? = nil) -> [CGRect] {
    let menuLayer = CFIndex(CGWindowLevelForKey(.mainMenuWindow))
    let count = CFArrayGetCount(rawInfo)
    var out: [CGRect] = []
    let ownerPIDKey = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
    let boundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
    let layerKey = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
    let dictTypeID = CFDictionaryGetTypeID()
    let numberTypeID = CFNumberGetTypeID()
    for index in 0..<count {
      guard let rawEntry = CFArrayGetValueAtIndex(rawInfo, index) else { continue }
      let entryObj = Unmanaged<CFTypeRef>.fromOpaque(rawEntry).takeUnretainedValue()
      guard CFGetTypeID(entryObj) == dictTypeID else { continue }
      let dict = unsafeBitCast(entryObj, to: CFDictionary.self)

      guard let rawLayer = CFDictionaryGetValue(dict, layerKey) else { continue }
      let layerObj = Unmanaged<CFTypeRef>.fromOpaque(rawLayer).takeUnretainedValue()
      guard CFGetTypeID(layerObj) == numberTypeID else { continue }
      var layer: CFIndex = 0
      guard CFNumberGetValue(unsafeBitCast(layerObj, to: CFNumber.self), .cfIndexType, &layer),
        layer == menuLayer
      else { continue }

      if let excludingPID {
        guard let rawPID = CFDictionaryGetValue(dict, ownerPIDKey) else { continue }
        let pidObj = Unmanaged<CFTypeRef>.fromOpaque(rawPID).takeUnretainedValue()
        guard CFGetTypeID(pidObj) == numberTypeID else { continue }
        var wpid: Int32 = 0
        guard CFNumberGetValue(unsafeBitCast(pidObj, to: CFNumber.self), .sInt32Type, &wpid),
          pid_t(wpid) != excludingPID
        else { continue }
      }

      guard let rawBounds = CFDictionaryGetValue(dict, boundsKey) else { continue }
      let boundsObj = Unmanaged<CFTypeRef>.fromOpaque(rawBounds).takeUnretainedValue()
      guard CFGetTypeID(boundsObj) == dictTypeID else { continue }
      let boundsDict = unsafeBitCast(boundsObj, to: CFDictionary.self)
      guard let cgBounds = CGRect(dictionaryRepresentation: boundsDict) else { continue }
      out.append(cgBounds)
    }
    return out
  }

  /// Zero-bridge decode of status-bar-level windows for `mouse menubar`.
  static func readStatusItemWindows(
    _ options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
  ) -> [StatusItemWindow] {
    guard let rawInfo = rawWindowList(options) else { return [] }
    return statusItemWindows(from: rawInfo)
  }

  static func statusItemWindows(from rawInfo: CFArray) -> [StatusItemWindow] {
    let statusLayer = CFIndex(NSWindow.Level.statusBar.rawValue)
    let count = CFArrayGetCount(rawInfo)
    var out: [StatusItemWindow] = []
    let ownerPIDKey = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
    let ownerNameKey = Unmanaged.passUnretained(kCGWindowOwnerName).toOpaque()
    let numberKey = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()
    let boundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
    let layerKey = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
    let alphaKey = Unmanaged.passUnretained(kCGWindowAlpha).toOpaque()
    let dictTypeID = CFDictionaryGetTypeID()
    let numberTypeID = CFNumberGetTypeID()
    let stringTypeID = CFStringGetTypeID()
    for index in 0..<count {
      guard let rawEntry = CFArrayGetValueAtIndex(rawInfo, index) else { continue }
      let entryObj = Unmanaged<CFTypeRef>.fromOpaque(rawEntry).takeUnretainedValue()
      guard CFGetTypeID(entryObj) == dictTypeID else { continue }
      let dict = unsafeBitCast(entryObj, to: CFDictionary.self)

      guard let rawLayer = CFDictionaryGetValue(dict, layerKey) else { continue }
      let layerObj = Unmanaged<CFTypeRef>.fromOpaque(rawLayer).takeUnretainedValue()
      guard CFGetTypeID(layerObj) == numberTypeID else { continue }
      var layer: CFIndex = 0
      guard CFNumberGetValue(unsafeBitCast(layerObj, to: CFNumber.self), .cfIndexType, &layer),
        layer == statusLayer
      else { continue }

      var alpha: Double = 1
      if let rawAlpha = CFDictionaryGetValue(dict, alphaKey) {
        let alphaObj = Unmanaged<CFTypeRef>.fromOpaque(rawAlpha).takeUnretainedValue()
        if CFGetTypeID(alphaObj) == numberTypeID {
          _ = CFNumberGetValue(unsafeBitCast(alphaObj, to: CFNumber.self), .float64Type, &alpha)
        }
      }
      guard alpha > 0.05 else { continue }

      guard let rawPID = CFDictionaryGetValue(dict, ownerPIDKey) else { continue }
      let pidObj = Unmanaged<CFTypeRef>.fromOpaque(rawPID).takeUnretainedValue()
      guard CFGetTypeID(pidObj) == numberTypeID else { continue }
      var wpid: Int32 = 0
      guard CFNumberGetValue(unsafeBitCast(pidObj, to: CFNumber.self), .sInt32Type, &wpid)
      else { continue }

      guard let rawNumber = CFDictionaryGetValue(dict, numberKey) else { continue }
      let numObj = Unmanaged<CFTypeRef>.fromOpaque(rawNumber).takeUnretainedValue()
      guard CFGetTypeID(numObj) == numberTypeID else { continue }
      var rawWindowID: Int64 = 0
      guard CFNumberGetValue(unsafeBitCast(numObj, to: CFNumber.self), .sInt64Type, &rawWindowID),
        let windowNumber = CGWindowID(exactly: rawWindowID)
      else { continue }

      guard let rawBounds = CFDictionaryGetValue(dict, boundsKey) else { continue }
      let boundsObj = Unmanaged<CFTypeRef>.fromOpaque(rawBounds).takeUnretainedValue()
      guard CFGetTypeID(boundsObj) == dictTypeID else { continue }
      let boundsDict = unsafeBitCast(boundsObj, to: CFDictionary.self)
      guard let cgBounds = CGRect(dictionaryRepresentation: boundsDict) else { continue }

      var ownerName: String?
      if let rawName = CFDictionaryGetValue(dict, ownerNameKey) {
        let nameObj = Unmanaged<CFTypeRef>.fromOpaque(rawName).takeUnretainedValue()
        if CFGetTypeID(nameObj) == stringTypeID {
          ownerName = (unsafeBitCast(nameObj, to: CFString.self) as String)
        }
      }

      out.append(
        StatusItemWindow(
          ownerPID: pid_t(wpid),
          windowNumber: windowNumber,
          layer: layer,
          cgBounds: cgBounds,
          ownerName: ownerName,
          alpha: alpha))
    }
    return out
  }

  /// Maximum duration after `didActivateApplicationNotification` during which
  /// `WindowSnapshot.build` repairs WindowServer z-order lag by ignoring other
  /// apps' layer-0 windows. Beyond 300 ms, higher-z occluders are always honored.
  static let frontmostLayerLagWindowNs: UInt64 = 300_000_000

  static func isWithinFrontmostLayerLagWindow(
    focusedPid: pid_t,
    lastActivated: (pid: pid_t, at: DispatchTime)?,
    now: DispatchTime = .now()
  ) -> Bool {
    guard let lastActivated, lastActivated.pid == focusedPid,
      now.uptimeNanoseconds >= lastActivated.at.uptimeNanoseconds
    else { return false }
    return now.uptimeNanoseconds - lastActivated.at.uptimeNanoseconds <= frontmostLayerLagWindowNs
  }

  static func build(
    primaryH: CGFloat,
    onlyComputingVisibleRegionsFor focusedPid: pid_t,
    ignoringPids: Set<pid_t> = [],
    walkedWindowFrame: CGRect? = nil,
    walkedWindowNumber: CGWindowID? = nil,
    displayFrames: [CGRect]? = nil,
    syntheticOccluders: [CGRect] = [],
    allowFrontmostLayerLag: Bool = true
  )
    -> WindowSnapshot
  {
    // One main-thread hop for both: the window list and who is frontmost.
    let read = { () -> (CFArray?, pid_t?) in
      (
        WindowSnapshot.rawWindowList([.optionOnScreenOnly, .excludeDesktopElements]),
        NSWorkspace.shared.frontmostApplication?.processIdentifier
      )
    }
    let (info, frontmostPID) = Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
    guard let info else {
      return WindowSnapshot(
        entries: [], visibleRegions: [:], activeWindowFrame: nil,
        displayFrames: displayFrames, syntheticOccluders: syntheticOccluders)
    }
    return build(
      entries: entries(from: info, primaryH: primaryH), focusedPid: focusedPid,
      frontmostPID: frontmostPID, ignoringPids: ignoringPids,
      walkedWindowFrame: walkedWindowFrame, walkedWindowNumber: walkedWindowNumber,
      displayFrames: displayFrames, syntheticOccluders: syntheticOccluders,
      allowFrontmostLayerLag: allowFrontmostLayerLag)
  }

  /// The snapshot a walk and a later lookup both compute from one window
  /// list, lag repair included: the one function behind the occlusion
  /// signature, so the two can only differ when the window list did.
  static func build(
    entries: [Entry], focusedPid: pid_t, frontmostPID: pid_t?, ignoringPids: Set<pid_t>,
    walkedWindowFrame: CGRect?,
    walkedWindowNumber: CGWindowID? = nil,
    displayFrames: [CGRect]? = nil,
    syntheticOccluders: [CGRect] = [],
    allowFrontmostLayerLag: Bool = true
  ) -> WindowSnapshot {
    let entries = entries.filter { !ignoringPids.contains($0.pid) }
    let snapshot = build(
      entries: entries, focusedPid: focusedPid,
      walkedWindowFrame: walkedWindowFrame, walkedWindowNumber: walkedWindowNumber,
      displayFrames: displayFrames, syntheticOccluders: syntheticOccluders)
    guard allowFrontmostLayerLag, focusedPid == frontmostPID, snapshot.activeWindowFrame != nil,
      snapshot.visibleRegions[focusedPid]?.isEmpty ?? true
    else {
      _ = FlashLog.changed(Self.coveredConditionKey, to: "visible")
      return snapshot
    }
    // The frontmost app's window sits above every other app's normal-level
    // window, so finding it fully covered by them right after activation
    // (<= 300 ms) means the window list still has the previous app on top.
    // Recompute without those; floating, higher layers, display bounds, and
    // synthetic occluders still cover it.
    let repaired = build(
      entries: entries, focusedPid: focusedPid, frontmostLayerLag: true,
      walkedWindowFrame: walkedWindowFrame, walkedWindowNumber: walkedWindowNumber,
      displayFrames: displayFrames, syntheticOccluders: syntheticOccluders)
    let covering = entries.prefix {
      $0.nsBounds != snapshot.activeWindowFrame || $0.pid != focusedPid
    }
    .filter { $0.occludes && $0.nsBounds.intersects(snapshot.activeWindowFrame ?? .null) }
    .map { "\($0.pid):\($0.layer)" }
    // Repaired, the walk goes on as usual. Still covered, it finds nothing:
    // a warning when that starts, then debug while the same windows (an open
    // Notification Center panel, say) keep covering it walk after walk.
    let wasRepaired = !(repaired.visibleRegions[focusedPid]?.isEmpty ?? true)
    let starts =
      !wasRepaired
      && FlashLog.changed(Self.coveredConditionKey, to: "\(focusedPid) \(covering)")
    FlashLog.log(
      starts ? .warn : .debug,
      "[discover] frontmost_window_covered pid=\(focusedPid) covering=\(covering) "
        + "repaired=\(wasRepaired)")
    return repaired
  }

  static let coveredConditionKey = "discover.frontmost_window_covered"

  /// Zero-bridge decode straight from `CGWindowListCopyWindowInfo`'s `CFArray`
  /// without bridging every dictionary to Swift or re-bridging bounds back to
  /// `CFDictionary`.
  static func entries(from rawInfo: CFArray, primaryH: CGFloat) -> [Entry] {
    let count = CFArrayGetCount(rawInfo)
    var entries: [Entry] = []
    entries.reserveCapacity(count)
    let ownerPIDKey = Unmanaged.passUnretained(kCGWindowOwnerPID).toOpaque()
    let boundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
    let layerKey = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
    let alphaKey = Unmanaged.passUnretained(kCGWindowAlpha).toOpaque()
    let numberKey = Unmanaged.passUnretained(kCGWindowNumber).toOpaque()
    let dictTypeID = CFDictionaryGetTypeID()
    let numberTypeID = CFNumberGetTypeID()
    for index in 0..<count {
      guard let rawEntry = CFArrayGetValueAtIndex(rawInfo, index) else { continue }
      let entryObj = Unmanaged<CFTypeRef>.fromOpaque(rawEntry).takeUnretainedValue()
      guard CFGetTypeID(entryObj) == dictTypeID else { continue }
      let dict = unsafeBitCast(entryObj, to: CFDictionary.self)

      guard let rawPID = CFDictionaryGetValue(dict, ownerPIDKey) else { continue }
      let pidObj = Unmanaged<CFTypeRef>.fromOpaque(rawPID).takeUnretainedValue()
      guard CFGetTypeID(pidObj) == numberTypeID else { continue }
      var wpid: Int32 = 0
      guard CFNumberGetValue(unsafeBitCast(pidObj, to: CFNumber.self), .sInt32Type, &wpid)
      else { continue }

      guard let rawBounds = CFDictionaryGetValue(dict, boundsKey) else { continue }
      let boundsObj = Unmanaged<CFTypeRef>.fromOpaque(rawBounds).takeUnretainedValue()
      guard CFGetTypeID(boundsObj) == dictTypeID else { continue }
      let boundsDict = unsafeBitCast(boundsObj, to: CFDictionary.self)
      guard let cgBounds = CGRect(dictionaryRepresentation: boundsDict),
        cgBounds.width > 0, cgBounds.height > 0
      else { continue }

      var layer: CFIndex = 0
      if let rawLayer = CFDictionaryGetValue(dict, layerKey) {
        let layerObj = Unmanaged<CFTypeRef>.fromOpaque(rawLayer).takeUnretainedValue()
        if CFGetTypeID(layerObj) == numberTypeID {
          _ = CFNumberGetValue(unsafeBitCast(layerObj, to: CFNumber.self), .cfIndexType, &layer)
        }
      }

      var alpha: Double = 1
      if let rawAlpha = CFDictionaryGetValue(dict, alphaKey) {
        let alphaObj = Unmanaged<CFTypeRef>.fromOpaque(rawAlpha).takeUnretainedValue()
        if CFGetTypeID(alphaObj) == numberTypeID {
          _ = CFNumberGetValue(unsafeBitCast(alphaObj, to: CFNumber.self), .float64Type, &alpha)
        }
      }

      var windowNumber: CGWindowID = 0
      if let rawNumber = CFDictionaryGetValue(dict, numberKey) {
        let numObj = Unmanaged<CFTypeRef>.fromOpaque(rawNumber).takeUnretainedValue()
        if CFGetTypeID(numObj) == numberTypeID {
          var rawID: Int64 = 0
          if CFNumberGetValue(unsafeBitCast(numObj, to: CFNumber.self), .sInt64Type, &rawID),
            let id = CGWindowID(exactly: rawID)
          {
            windowNumber = id
          }
        }
      }

      let ns = ScreenRect<AXSpace>(cgBounds).toNS(primaryHeight: primaryH).cgRect
      entries.append(
        Entry(
          pid: pid_t(wpid), layer: layer, nsBounds: ns, alpha: alpha, windowNumber: windowNumber)
      )
    }
    return entries
  }

  /// `frontmostLayerLag` drops other apps' layer-0 windows from the occluders:
  /// only for the frontmost app, whose window can be under them only while the
  /// window list lags an activation.
  /// `walkedWindowNumber` (from `AXWindowNumber`) matches the exact surface
  /// across all interaction layers `0..<screenSaverWindow`, falling back to
  /// `walkedWindowFrame` matching only when `walkedWindowNumber == nil`.
  /// When `displayFrames` is provided, every window's `nsBounds` is intersected
  /// with `displayFrames` BEFORE occluder subtraction; `syntheticOccluders`
  /// (Flash's elevated status bar bands, visible hover popup, hardware notch)
  /// are always subtracted alongside higher-z windows.
  static func build(
    entries: [Entry], focusedPid: pid_t, frontmostLayerLag: Bool = false,
    walkedWindowFrame: CGRect? = nil,
    walkedWindowNumber: CGWindowID? = nil,
    displayFrames: [CGRect]? = nil,
    syntheticOccluders: [CGRect] = []
  ) -> WindowSnapshot {
    let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
    let layer0App = entries.filter { $0.pid == focusedPid && $0.layer == 0 }.map(\.nsBounds)
    var activeWindowIndex: Int?
    if let walkedWindowNumber, walkedWindowNumber > 0 {
      activeWindowIndex = entries.firstIndex {
        $0.pid == focusedPid && $0.windowNumber == walkedWindowNumber
          && (0..<screenSaverLayer).contains($0.layer)
      }
    } else if let walked = walkedWindowFrame {
      activeWindowIndex = entries.firstIndex {
        $0.pid == focusedPid && isInteractionSurfaceLayer($0.layer)
          && framesMatch($0.nsBounds, walked)
      }
    }
    for (idx, e) in entries.enumerated()
    where activeWindowIndex == nil && e.pid == focusedPid && isInteractionSurfaceLayer(e.layer) {
      if e.layer == 0, isAnchoredCard(e.nsBounds, amongLayer0App: layer0App) { continue }
      activeWindowIndex = idx
      break
    }

    var byPid: [pid_t: [CGRect]] = [:]
    var occluders: [CGRect] = syntheticOccluders.filter { !$0.isNull && !$0.isEmpty }
    occluders.reserveCapacity(entries.count + syntheticOccluders.count)
    for (idx, e) in entries.enumerated() {
      if idx == activeWindowIndex {
        let fragments = visibleFragments(
          of: e.nsBounds, under: occluders, displayFrames: displayFrames)
        if !fragments.isEmpty {
          byPid[e.pid, default: []].append(contentsOf: fragments)
        }
      }
      guard e.occludes else { continue }
      if frontmostLayerLag, e.pid != focusedPid, e.layer == 0 { continue }
      occluders.append(e.nsBounds)
    }

    let activeWindowFrame = activeWindowIndex.map { entries[$0].nsBounds }
    let activeWindowNumber = activeWindowIndex.flatMap { idx -> CGWindowID? in
      let id = entries[idx].windowNumber
      return id > 0 ? id : nil
    }
    return WindowSnapshot(
      entries: entries,
      visibleRegions: byPid,
      activeWindowFrame: activeWindowFrame,
      activeWindowNumber: activeWindowNumber,
      displayFrames: displayFrames,
      syntheticOccluders: syntheticOccluders)
  }

  /// Front-most interaction surface entry for `pid` skipping `excludingIndexes`
  /// and anchored layer-0 cards; shared by `discoverScreenAsync` and
  /// `buildMultiSurfaceVisibleRegions` so screen-scope selection and occlusion
  /// always target the exact same surface.
  static func activeInteractionSurfaceIndex(
    entries: [Entry],
    pid: pid_t,
    excludingIndexes: Set<Int> = []
  ) -> Int? {
    let layer0App = entries.filter { $0.pid == pid && $0.layer == 0 }.map(\.nsBounds)
    for (idx, entry) in entries.enumerated()
    where entry.pid == pid && isInteractionSurfaceLayer(entry.layer)
      && !excludingIndexes.contains(idx)
    {
      if entry.layer == 0, isAnchoredCard(entry.nsBounds, amongLayer0App: layer0App) {
        continue
      }
      return idx
    }
    return nil
  }

  /// Multi-surface variant for screen-scope hints: the front-most interaction
  /// surface of EVERY pid in `focusedPids` is hintable (clipped to
  /// `displayFrames` and occluded by all higher-z windows plus
  /// `syntheticOccluders`); everything else purely occludes. Same painter's
  /// algorithm, anchored-card promotion, and fragmentation guard as the
  /// single-pid build. `excludingIndexes` are surfaces of their own
  /// (`ScreenScopeSurfaces`, a browser's Picture in Picture player), never
  /// their app's front surface; they still occlude.
  static func buildMultiSurfaceVisibleRegions(
    entries: [Entry],
    focusedPids: Set<pid_t>,
    excludingIndexes: Set<Int> = [],
    displayFrames: [CGRect]? = nil,
    syntheticOccluders: [CGRect] = []
  ) -> [pid_t: [CGRect]] {
    var activeIndexes = Set<Int>()
    for pid in focusedPids {
      if let idx = activeInteractionSurfaceIndex(
        entries: entries, pid: pid, excludingIndexes: excludingIndexes)
      {
        activeIndexes.insert(idx)
      }
    }
    var byPid: [pid_t: [CGRect]] = [:]
    var occluders: [CGRect] = syntheticOccluders.filter { !$0.isNull && !$0.isEmpty }
    occluders.reserveCapacity(entries.count + syntheticOccluders.count)
    for (idx, entry) in entries.enumerated() {
      if activeIndexes.contains(idx) {
        let fragments = visibleFragments(
          of: entry.nsBounds, under: occluders, displayFrames: displayFrames)
        if !fragments.isEmpty {
          byPid[entry.pid, default: []].append(contentsOf: fragments)
        }
      }
      if entry.occludes { occluders.append(entry.nsBounds) }
    }
    return byPid
  }

  /// The visible part of the window at `index`: its bounds intersected with
  /// `displayFrames` (when given) minus every occluding window in front of it
  /// and `syntheticOccluders`. Empty when out of range, off-display, or fully
  /// covered.
  static func visibleRegions(
    ofEntryAt index: Int,
    in entries: [Entry],
    ignoringPids: Set<pid_t> = [],
    displayFrames: [CGRect]? = nil,
    syntheticOccluders: [CGRect] = []
  ) -> [CGRect] {
    guard entries.indices.contains(index) else { return [] }
    let occluders =
      syntheticOccluders.filter { !$0.isNull && !$0.isEmpty }
      + entries[..<index].filter { $0.occludes && !ignoringPids.contains($0.pid) }.map(\.nsBounds)
    return visibleFragments(
      of: entries[index].nsBounds, under: occluders, displayFrames: displayFrames)
  }

  /// Soft cap on visible fragments per window. If a complex multi-window layout
  /// exceeds this cap, fragments are coalesced and trimmed to the largest
  /// regions rather than stopping early — every remaining higher-z occluder is
  /// still subtracted so occluded surfaces never leak through as visible.
  static let maxVisibleFragments = 64

  /// Minimum width and height of a subtracted fragment; narrower rounding
  /// slits between adjacent windows are discarded instead of multiplying the
  /// fragment count.
  private static let minFragmentSide: CGFloat = 2

  /// Intersects `rect` with `displayFrames` when provided; returns `[rect]`
  /// when `displayFrames` is `nil` (offscreen tests).
  private static func clipToDisplays(_ rect: CGRect, displayFrames: [CGRect]?) -> [CGRect] {
    guard let displayFrames else { return [rect] }
    var clipped: [CGRect] = []
    clipped.reserveCapacity(displayFrames.count)
    for display in displayFrames where !display.isNull && !display.isEmpty {
      let inter = rect.intersection(display)
      guard !inter.isNull, inter.width >= minFragmentSide, inter.height >= minFragmentSide else {
        continue
      }
      clipped.append(inter)
    }
    return clipped
  }

  /// `rect` (intersected with `displayFrames` when provided) minus `occluders`.
  static func visibleFragments(
    of rect: CGRect, under occluders: [CGRect], displayFrames: [CGRect]? = nil
  ) -> [CGRect] {
    var fragments = clipToDisplays(rect, displayFrames: displayFrames)
    if fragments.isEmpty { return [] }
    var relevant: [CGRect] = []
    relevant.reserveCapacity(occluders.count)
    for occluder in occluders where occluder.intersects(rect) {
      if fragments.allSatisfy({ occluder.contains($0) }) { return [] }
      relevant.append(occluder)
    }
    for occluder in relevant {
      if fragments.isEmpty { break }
      var next: [CGRect] = []
      next.reserveCapacity(fragments.count * 2)
      for frag in fragments {
        subtract(frag, hole: occluder, into: &next)
      }
      if next.count > maxVisibleFragments {
        mergeAdjacent(&next)
        if next.count > maxVisibleFragments {
          next.sort { lhs, rhs in
            let la = lhs.width * lhs.height
            let ra = rhs.width * rhs.height
            if la != ra { return la > ra }
            return (lhs.minX, lhs.minY, lhs.width, lhs.height)
              < (rhs.minX, rhs.minY, rhs.width, rhs.height)
          }
          next.removeSubrange(maxVisibleFragments...)
        }
      }
      fragments = next
    }
    return fragments
  }

  private static func mergeAdjacent(_ rects: inout [CGRect]) {
    guard rects.count > 1 else { return }
    let eps: CGFloat = 0.001

    // Horizontal coalesce: identical Y span and touching X edges.
    rects.sort { ($0.minY, $0.maxY, $0.minX) < ($1.minY, $1.maxY, $1.minX) }
    var merged: [CGRect] = []
    merged.reserveCapacity(rects.count)
    for rect in rects {
      if let last = merged.last,
        abs(last.minY - rect.minY) <= eps,
        abs(last.maxY - rect.maxY) <= eps,
        abs(last.maxX - rect.minX) <= eps
      {
        merged[merged.count - 1] = CGRect(
          x: last.minX, y: last.minY,
          width: rect.maxX - last.minX, height: last.height)
      } else {
        merged.append(rect)
      }
    }

    // Vertical coalesce: identical X span and touching Y edges.
    merged.sort { ($0.minX, $0.maxX, $0.minY) < ($1.minX, $1.maxX, $1.minY) }
    var finalMerged: [CGRect] = []
    finalMerged.reserveCapacity(merged.count)
    for rect in merged {
      if let last = finalMerged.last,
        abs(last.minX - rect.minX) <= eps,
        abs(last.maxX - rect.maxX) <= eps,
        abs(last.maxY - rect.minY) <= eps
      {
        finalMerged[finalMerged.count - 1] = CGRect(
          x: last.minX, y: last.minY,
          width: last.width, height: rect.maxY - last.minY)
      } else {
        finalMerged.append(rect)
      }
    }
    rects = finalMerged
  }

  static func topApplicationWindowFrame(entries: [Entry], focusedPid: pid_t) -> CGRect? {
    let layer0App = entries.filter { $0.pid == focusedPid && $0.layer == 0 }.map(\.nsBounds)
    return entries.first {
      $0.pid == focusedPid && $0.layer == 0
        && !isAnchoredCard($0.nsBounds, amongLayer0App: layer0App)
    }?.nsBounds
  }

  /// A layer-0 window that floats over a larger layer-0 window of the same app —
  /// e.g. Firefox's tab-hover preview card drawn over the browser window. These
  /// are sub-surfaces, not real windows (the card isn't even in the app's
  /// accessibility tree), so letting one become the active surface collapses the
  /// active-window border and hint scope onto a tiny card. We merge them into the
  /// window they're anchored over instead.
  ///
  /// Restricted to layer 0 on purpose: genuine floating popovers, dialogs, and
  /// password-manager panels live above layer 0 (`.floatingWindow` &c.) and must
  /// keep their own scope (see `testFocusedHighLayerPopupBecomesActiveSurface`).
  /// A card qualifies only when it's fully contained (modulo a few px of slop)
  /// within a same-app layer-0 window whose area is ≥ `1 / anchoredCardMaxAreaFraction`×
  /// larger, so same-size sibling windows and substantial dialogs are left alone.
  /// The AX frame and the WindowServer bounds of one window agree to within a
  /// few points (shadows and rounding differ between the two).
  static func framesMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 4) -> Bool {
    abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
      && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
  }

  static func isAnchoredCard(_ frame: CGRect, amongLayer0App parents: [CGRect]) -> Bool {
    let area = frame.width * frame.height
    guard area > 0 else { return false }
    for parent in parents where parent != frame {
      guard parent.width * parent.height >= area / anchoredCardMaxAreaFraction else { continue }
      if parent.insetBy(dx: -anchoredCardContainmentSlop, dy: -anchoredCardContainmentSlop)
        .contains(frame)
      {
        return true
      }
    }
    return false
  }

  /// A card is merged only when it covers at most this fraction of its parent's
  /// area — small enough to be a hover card/dropdown, not a peer dialog.
  static let anchoredCardMaxAreaFraction: CGFloat = 0.25
  /// Px of slack allowed when testing containment, so a card that poke a hair
  /// past the parent edge (screen-edge tabs) still counts as anchored.
  static let anchoredCardContainmentSlop: CGFloat = 8

  /// The frontmost visible (non-transparent, non-desktop) window at `point`
  /// across ALL WindowServer layers, excluding `ignoringPids` (Flash's PID by
  /// default). Unlike `topInteractionEntry`, this does NOT skip menu-bar
  /// (layer 24), status-item (layer 25), or Dock/Mission Control/Notification
  /// Center/Control Center (layers 17–21) windows, so callers can recognize
  /// system chrome and revealed status items even when an app window sits
  /// behind them. Returns nil on bare desktop wallpaper.
  static func topmostWindowAt(
    point: CGPoint,
    entries: [Entry],
    ignoringPids: Set<pid_t> = [getpid()]
  ) -> Entry? {
    entries.first {
      $0.layer >= 0
        && $0.occludes
        && $0.pid > 0
        && !ignoringPids.contains($0.pid)
        && $0.nsBounds.contains(point)
    }
  }

  static func topmostWindowAt(
    point: CGPoint,
    primaryH: CGFloat = ScreenSpace.primaryHeight,
    ignoringPids: Set<pid_t> = [getpid()]
  ) -> Entry? {
    let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let entries = readEntries(opts, primaryH: primaryH) else { return nil }
    return topmostWindowAt(point: point, entries: entries, ignoringPids: ignoringPids)
  }

  /// The window a click at `point` lands on. A fully transparent window is
  /// click-through, so it is never that window.
  static func topInteractionEntry(
    at point: CGPoint,
    entries: [Entry],
    ignoringPids: Set<pid_t> = []
  ) -> Entry? {
    entries.first {
      isInteractionSurfaceLayer($0.layer) && $0.occludes
        && $0.pid > 0
        && !ignoringPids.contains($0.pid)
        && $0.nsBounds.contains(point)
    }
  }

  /// Window levels (process constants) whose windows the user interacts with.
  private static let interactionSurfaceLevels: Set<Int> = Set(
    [
      CGWindowLevelForKey(.floatingWindow),
      CGWindowLevelForKey(.modalPanelWindow),
      CGWindowLevelForKey(.utilityWindow),
      CGWindowLevelForKey(.popUpMenuWindow),
      CGWindowLevelForKey(.statusWindow),
    ].map { Int($0) })

  static func isInteractionSurfaceLayer(_ layer: Int) -> Bool {
    layer == 0 || interactionSurfaceLevels.contains(layer)
  }

  /// Rectangle subtraction in NSScreen-coord (Y-up) space. Returns up to
  /// four non-overlapping fragments: top strip, bottom strip, left
  /// strip (within the y-range of the hole), right strip. Slivers narrower
  /// than `minFragmentSide` are discarded. The math is symmetric in Y so this
  /// also works in Y-down — the strip labels are only descriptive.
  private static func subtract(_ rect: CGRect, hole: CGRect, into out: inout [CGRect]) {
    let i = rect.intersection(hole)
    if i.isNull || i.width <= 0 || i.height <= 0 {
      out.append(rect)
      return
    }
    if i.equalTo(rect) {
      // Fully consumed by the hole — nothing left to emit.
      return
    }
    // Top strip (above the hole in Y-up).
    let topH = rect.maxY - i.maxY
    if topH >= minFragmentSide, rect.width >= minFragmentSide {
      out.append(CGRect(x: rect.minX, y: i.maxY, width: rect.width, height: topH))
    }
    // Bottom strip (below the hole).
    let bottomH = i.minY - rect.minY
    if bottomH >= minFragmentSide, rect.width >= minFragmentSide {
      out.append(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: bottomH))
    }
    // Left strip (only within the y-range of the hole).
    let leftW = i.minX - rect.minX
    if leftW >= minFragmentSide, i.height >= minFragmentSide {
      out.append(CGRect(x: rect.minX, y: i.minY, width: leftW, height: i.height))
    }
    // Right strip (likewise).
    let rightW = rect.maxX - i.maxX
    if rightW >= minFragmentSide, i.height >= minFragmentSide {
      out.append(CGRect(x: i.maxX, y: i.minY, width: rightW, height: i.height))
    }
  }
}

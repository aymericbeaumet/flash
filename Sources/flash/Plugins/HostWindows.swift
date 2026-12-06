import AppKit
import CoreGraphics
import FlashCore
import Foundation
import os

/// Host-owned window handle broker and crash-safety guard backing `host.windows`.
///
/// Maps opaque `u64` window IDs to `WindowKey`s so plugins never touch raw AX
/// handles, tracks which windows a window-manager plugin (such as `tiling`)
/// actively manages or has parked off-screen, and unconditionally unparks
/// every parked window when that plugin crashes, unloads, or Flash shuts down.
final class HostWindows: @unchecked Sendable {
  typealias WindowKey = WindowLayoutManager.WindowKey

  struct ParkedWindow {
    let key: WindowKey
    let restoreFrame: CGRect
  }

  private struct State {
    var nextID: UInt64 = 1
    var keyToID: [WindowKey: UInt64] = [:]
    var idToKey: [UInt64: WindowKey] = [:]
    var parkedByPlugin: [String: [WindowKey: CGRect]] = [:]
    var managedByPlugin: [String: Set<WindowKey>] = [:]
    var activeOwners: Set<String> = []
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  /// Called when a plugin stops or crashes while still holding parked windows.
  var onUnparkWindows: (([ParkedWindow]) -> Void)?
  /// Synchronous bounded unpark used during resident shutdown so no user window
  /// is left stranded off-screen when Flash exits.
  var onUnparkWindowsSync: (([ParkedWindow]) -> Void)?

  // MARK: - Opaque window_id table

  func windowID(for key: WindowKey) -> UInt64 {
    state.withLock { state in
      if let existing = state.keyToID[key] { return existing }
      let id = state.nextID
      state.nextID &+= 1
      if state.nextID == 0 { state.nextID = 1 }
      state.keyToID[key] = id
      state.idToKey[id] = key
      return id
    }
  }

  func existingWindowID(for key: WindowKey) -> UInt64? {
    state.withLock { $0.keyToID[key] }
  }

  func windowKey(for id: UInt64) -> WindowKey? {
    state.withLock { $0.idToKey[id] }
  }

  @discardableResult
  func remove(key: WindowKey) -> UInt64? {
    state.withLock { state in
      for pluginID in state.parkedByPlugin.keys {
        state.parkedByPlugin[pluginID]?.removeValue(forKey: key)
      }
      for pluginID in state.managedByPlugin.keys {
        state.managedByPlugin[pluginID]?.remove(key)
      }
      guard let id = state.keyToID.removeValue(forKey: key) else { return nil }
      state.idToKey.removeValue(forKey: id)
      return id
    }
  }

  func removePID(_ pid: pid_t) {
    state.withLock { state in
      let removedKeys = state.keyToID.keys.filter { $0.pid == pid }
      for key in removedKeys {
        if let id = state.keyToID.removeValue(forKey: key) {
          state.idToKey.removeValue(forKey: id)
        }
        for pluginID in state.parkedByPlugin.keys {
          state.parkedByPlugin[pluginID]?.removeValue(forKey: key)
        }
        for pluginID in state.managedByPlugin.keys {
          state.managedByPlugin[pluginID]?.remove(key)
        }
      }
    }
  }

  // MARK: - Managed & parked ownership

  func setManaged(pluginID: String, active: Bool, windowIDs: [UInt64]) {
    state.withLock { state in
      if active {
        state.activeOwners.insert(pluginID)
        var keys = Set<WindowKey>()
        keys.reserveCapacity(windowIDs.count)
        for id in windowIDs {
          if let key = state.idToKey[id] { keys.insert(key) }
        }
        state.managedByPlugin[pluginID] = keys
      } else {
        state.activeOwners.remove(pluginID)
        state.managedByPlugin.removeValue(forKey: pluginID)
      }
    }
  }

  var isOwnerActive: Bool {
    state.withLock { !$0.activeOwners.isEmpty }
  }

  func isManaged(_ key: WindowKey) -> Bool {
    state.withLock { state in
      state.managedByPlugin.values.contains { $0.contains(key) }
    }
  }

  var allManagedKeys: Set<WindowKey> {
    state.withLock { state in
      var combined = Set<WindowKey>()
      for keys in state.managedByPlugin.values { combined.formUnion(keys) }
      return combined
    }
  }

  func recordParked(pluginID: String, key: WindowKey, restoreFrame: CGRect) {
    state.withLock { state in
      if state.parkedByPlugin[pluginID]?[key] == nil {
        state.parkedByPlugin[pluginID, default: [:]][key] = restoreFrame
      }
    }
  }

  func clearParked(pluginID: String, key: WindowKey) {
    state.withLock { state in
      _ = state.parkedByPlugin[pluginID]?.removeValue(forKey: key)
    }
  }

  func isParked(_ key: WindowKey) -> Bool {
    state.withLock { state in
      state.parkedByPlugin.values.contains { $0[key] != nil }
    }
  }

  func parkedCount(for pluginID: String) -> Int {
    state.withLock { $0.parkedByPlugin[pluginID]?.count ?? 0 }
  }

  /// Crash-safety net: releases managed ownership and restores every window
  /// parked by `pluginID` back onto screen.
  func pluginStopped(pluginID: String) {
    let parked: [ParkedWindow] = state.withLock { state in
      state.activeOwners.remove(pluginID)
      state.managedByPlugin.removeValue(forKey: pluginID)
      guard let entries = state.parkedByPlugin.removeValue(forKey: pluginID), !entries.isEmpty
      else { return [] }
      return entries.map { ParkedWindow(key: $0.key, restoreFrame: $0.value) }
    }
    guard !parked.isEmpty else { return }
    FlashLog.info(
      "[window] unparking windows after plugin stop",
      fields: ["plugin": pluginID, "count": "\(parked.count)"])
    onUnparkWindows?(parked)
  }

  /// Synchronous crash-safety net on resident exit: restores all parked windows
  /// across every plugin before Flash terminates.
  func shutdown() {
    let parked: [ParkedWindow] = state.withLock { state in
      state.activeOwners.removeAll()
      state.managedByPlugin.removeAll()
      var all: [ParkedWindow] = []
      for entries in state.parkedByPlugin.values {
        for (key, frame) in entries {
          all.append(ParkedWindow(key: key, restoreFrame: frame))
        }
      }
      state.parkedByPlugin.removeAll()
      return all
    }
    guard !parked.isEmpty else { return }
    FlashLog.info(
      "[window] unparking windows on shutdown",
      fields: ["count": "\(parked.count)"])
    if let sync = onUnparkWindowsSync {
      sync(parked)
    } else {
      onUnparkWindows?(parked)
    }
  }

  // MARK: - Wire & Event Encoders

  static func wireRect(_ rect: CGRect) -> ProtocolV1.Rect {
    ProtocolV1.Rect(
      x: Double(rect.origin.x), y: Double(rect.origin.y),
      width: Double(rect.size.width), height: Double(rect.size.height))
  }

  static func cgRect(_ rect: ProtocolV1.Rect) -> CGRect {
    CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
  }

  static func rectPayload(_ rect: CGRect) -> [String: Any] {
    [
      "x": Double(rect.origin.x),
      "y": Double(rect.origin.y),
      "width": Double(rect.size.width),
      "height": Double(rect.size.height),
    ]
  }

  static func wireScreen(
    _ screen: WindowScreenLayout, activeIdentity: String?
  ) -> ProtocolV1.HostWindowScreen {
    ProtocolV1.HostWindowScreen(
      identity: screen.identity,
      frame: wireRect(screen.frame),
      usableFrame: wireRect(screen.usableFrame),
      isMain: screen.frame.origin == .zero,
      isActive: screen.identity == activeIdentity)
  }

  static func screenPayload(_ screen: WindowScreenLayout, activeIdentity: String?) -> [String: Any]
  {
    [
      "identity": screen.identity,
      "frame": rectPayload(screen.frame),
      "usable_frame": rectPayload(screen.usableFrame),
      "is_main": screen.frame.origin == .zero,
      "is_active": screen.identity == activeIdentity,
    ]
  }

  func wireEntry(_ window: WindowLayoutManager.NavigationWindow) -> ProtocolV1.HostWindowEntry {
    ProtocolV1.HostWindowEntry(
      windowID: windowID(for: window.key),
      pid: window.key.pid,
      bundleID: window.bundleIdentifier,
      appName: window.appName.isEmpty ? nil : window.appName,
      title: window.title.isEmpty ? nil : window.title,
      windowNumber: window.windowNumber,
      frame: Self.wireRect(window.frame),
      role: window.role,
      subrole: window.subrole,
      minimized: window.isMinimized,
      onActiveSpace: window.onActiveSpace)
  }

  func windowPayload(_ window: WindowLayoutManager.NavigationWindow) -> [String: Any] {
    var obj: [String: Any] = [
      "window_id": windowID(for: window.key),
      "pid": Int(window.key.pid),
      "frame": Self.rectPayload(window.frame),
      "minimized": window.isMinimized,
      "on_active_space": window.onActiveSpace,
    ]
    if let bundle = window.bundleIdentifier { obj["bundle_id"] = bundle }
    if !window.appName.isEmpty { obj["app_name"] = window.appName }
    if !window.title.isEmpty { obj["title"] = window.title }
    if let num = window.windowNumber { obj["window_number"] = Int(num) }
    if let role = window.role { obj["role"] = role }
    if let subrole = window.subrole { obj["subrole"] = subrole }
    return obj
  }

  static func wireRule(_ rule: WindowRule) -> ProtocolV1.HostWindowRule {
    var movePosition: String?
    var moveX: Double?
    var moveY: Double?
    var moveWidth: Double?
    var moveHeight: Double?
    var moveScreen: Int32?
    if let move = rule.move {
      moveScreen = Int32(clamping: move.screen)
      switch move.layout {
      case .position(let pos):
        movePosition = pos.rawValue
      case .proportional(let prop):
        moveX = prop.xPercent
        moveY = prop.yPercent
        moveWidth = prop.widthPercent
        moveHeight = prop.heightPercent
      case nil:
        break
      }
    }
    return ProtocolV1.HostWindowRule(
      bundleID: rule.bundleID,
      app: rule.app,
      titleContains: rule.titleContains,
      role: rule.role,
      subrole: rule.subrole,
      floats: rule.floats,
      workspace: rule.workspace,
      layout: rule.layout?.rawValue,
      movePosition: movePosition,
      moveX: moveX,
      moveY: moveY,
      moveWidth: moveWidth,
      moveHeight: moveHeight,
      moveScreen: moveScreen)
  }

  static func rulePayload(_ rule: WindowRule) -> [String: Any] {
    let w = wireRule(rule)
    var obj: [String: Any] = [:]
    if let v = w.bundleID { obj["bundle_id"] = v }
    if let v = w.app { obj["app"] = v }
    if let v = w.titleContains { obj["title_contains"] = v }
    if let v = w.role { obj["role"] = v }
    if let v = w.subrole { obj["subrole"] = v }
    if let v = w.floats { obj["floats"] = v }
    if let v = w.workspace { obj["workspace"] = v }
    if let v = w.layout { obj["layout"] = v }
    if let v = w.movePosition { obj["move_position"] = v }
    if let v = w.moveX { obj["move_x"] = v }
    if let v = w.moveY { obj["move_y"] = v }
    if let v = w.moveWidth { obj["move_width"] = v }
    if let v = w.moveHeight { obj["move_height"] = v }
    if let v = w.moveScreen { obj["move_screen"] = Int(v) }
    return obj
  }

  /// Extract optional `tabURL` and `tmuxTarget` cached on the current movement
  /// stop for `pid`, without performing any blocking I/O or AX calls.
  static func extractMovementContext(
    from movement: MovementEntry?, pid: pid_t
  ) -> (tabURL: String?, tmuxTarget: String?) {
    guard let movement, movement.pid == pid else { return (nil, nil) }
    var tabURL: String?
    var tmuxTarget: String?
    if let navURL = movement.navigationURL {
      if navURL.scheme == "tmux" {
        tmuxTarget = navURL.absoluteString
      } else {
        tabURL = navURL.absoluteString
      }
    }
    if tabURL == nil, let candidateURL = movement.candidate?.url?.absoluteString,
      candidateURL.hasPrefix("http://") || candidateURL.hasPrefix("https://")
    {
      tabURL = candidateURL
    }
    return (tabURL, tmuxTarget)
  }

  /// Resolves a launchable `.app` bundle URL from a bundle ID or app name.
  static func resolveApplicationURL(for query: String) -> URL? {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
      return byBundle
    }
    let bareName =
      trimmed.lowercased().hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
    let fileName = "\(bareName).app"
    let fm = FileManager.default
    let homeApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
    let searchDirs = [
      URL(fileURLWithPath: "/Applications", isDirectory: true),
      URL(fileURLWithPath: "/System/Applications", isDirectory: true),
      URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
      homeApps,
    ]
    for dir in searchDirs {
      let direct = dir.appendingPathComponent(fileName)
      if fm.fileExists(atPath: direct.path) { return direct }
    }
    let lowerBare = bareName.lowercased()
    for dir in searchDirs {
      guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
      if let match = entries.first(where: {
        $0.lowercased().hasSuffix(".app")
          && String($0.dropLast(4)).lowercased() == lowerBare
      }) {
        return dir.appendingPathComponent(match)
      }
    }
    return nil
  }
}

/// One-time pre-spawn migration of legacy `~/Library/Application Support/Flash/tiling.json`
/// into the `tiling` plugin's private data directory.
enum TilingLayoutMigration {
  static func migrateIfNeeded(into pluginDataDir: URL) {
    let fm = FileManager.default
    let target = pluginDataDir.appendingPathComponent("tiling.json")
    guard !fm.fileExists(atPath: target.path) else { return }
    guard
      let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return }
    let legacy = appSupport.appendingPathComponent("Flash/tiling.json")
    guard fm.fileExists(atPath: legacy.path) else { return }
    do {
      try fm.createDirectory(at: pluginDataDir, withIntermediateDirectories: true)
      try fm.moveItem(at: legacy, to: target)
      FlashLog.info("[tiling] migrated legacy tiling.json into plugin data dir")
    } catch {
      FlashLog.warn("[tiling] migration failed: \(error)")
    }
  }
}

/// One-time pre-spawn migration of legacy `~/Library/Application Support/Flash/marks.json`
/// (or retired `Plugins/marks/share/marks.json`) into the `marks` plugin's data directory.
enum MarksMigration {
  static func migrateIfNeeded(into pluginDataDir: URL) {
    let fm = FileManager.default
    let target = pluginDataDir.appendingPathComponent("marks.json")
    guard !fm.fileExists(atPath: target.path) else { return }
    guard
      let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return }
    let flashDir = appSupport.appendingPathComponent("Flash", isDirectory: true)
    let candidates = [
      flashDir.appendingPathComponent("marks.json"),
      flashDir.appendingPathComponent("Plugins/marks/share/marks.json"),
    ]
    for legacy in candidates where fm.fileExists(atPath: legacy.path) {
      do {
        try fm.createDirectory(at: pluginDataDir, withIntermediateDirectories: true)
        try fm.moveItem(at: legacy, to: target)
        FlashLog.info("[marks] migrated legacy marks.json into plugin data dir")
        return
      } catch {
        FlashLog.warn("[marks] migration failed: \(error)")
      }
    }
  }
}

import AppKit
import Carbon.HIToolbox
import os

/// Mac Catalyst and iPad apps (Messages, WhatsApp) run on UIKit, which matches
/// key commands against the modifier state it tracks from modifier key
/// presses, not the flags a key event carries. A chord posted as one flagged
/// key reaches such an app and does nothing — WhatsApp ignored ⇧⌘] and ⌘F,
/// Messages ⌃⇥ — so `NormalModeDispatcher.sendKey` brackets the key with its
/// modifiers' own presses for these apps, as a keyboard sends it.
enum UIKitApps {
  private struct Cache: Sendable {
    var hostsUIKitByBundlePath: [String: Bool] = [:]
    var hostsUIKitByPID: [pid_t: Bool] = [:]
    var bundlePathByPID: [pid_t: String] = [:]
  }

  private static let cache = OSAllocatedUnfairLock(initialState: Cache())
  private static let probeQueue = DispatchQueue(
    label: "com.flash.uikit-probe", qos: .utility)

  /// Warm the UIKit classification for `pid` / `bundleURL` off the main thread
  /// so `hostsUIKit(pid:)` on the keyboard path never touches `Bundle` disk I/O.
  static func warm(pid: pid_t, bundleURL: URL?) {
    guard pid > 0 else { return }
    guard let bundleURL else {
      cache.withLock { state in
        state.bundlePathByPID[pid] = ""
        state.hostsUIKitByPID[pid] = false
      }
      return
    }
    let path = bundleURL.path
    let needsProbe = cache.withLock { state -> Bool in
      if state.bundlePathByPID[pid] == path, state.hostsUIKitByPID[pid] != nil {
        return false
      }
      if let cached = state.hostsUIKitByBundlePath[path] {
        state.bundlePathByPID[pid] = path
        state.hostsUIKitByPID[pid] = cached
        return false
      }
      state.bundlePathByPID[pid] = path
      return true
    }
    guard needsProbe else { return }
    probeQueue.async {
      let hosts = hostsUIKit(infoDictionary: Bundle(url: bundleURL)?.infoDictionary ?? [:])
      cache.withLock { state in
        state.hostsUIKitByBundlePath[path] = hosts
        if state.bundlePathByPID[pid] == path {
          state.hostsUIKitByPID[pid] = hosts
        }
      }
    }
  }

  static func warm(_ app: NSRunningApplication) {
    warm(pid: app.processIdentifier, bundleURL: app.bundleURL)
  }

  /// Cached per PID and bundle path. On the main thread, a cold miss returns
  /// `false` and schedules an off-main probe instead of performing `Bundle`
  /// disk I/O inline inside `sendKey`.
  static func hostsUIKit(pid: pid_t) -> Bool {
    if let cached = cache.withLock({ $0.hostsUIKitByPID[pid] }) {
      return cached
    }
    guard let bundleURL = NSRunningApplication(processIdentifier: pid)?.bundleURL else {
      cache.withLock { state in
        state.bundlePathByPID[pid] = ""
        state.hostsUIKitByPID[pid] = false
      }
      return false
    }
    let path = bundleURL.path
    if let cached = cache.withLock({ state -> Bool? in
      guard let hit = state.hostsUIKitByBundlePath[path] else { return nil }
      state.bundlePathByPID[pid] = path
      state.hostsUIKitByPID[pid] = hit
      return hit
    }) {
      return cached
    }
    if Thread.isMainThread {
      warm(pid: pid, bundleURL: bundleURL)
      return false
    }
    let hosts = hostsUIKit(infoDictionary: Bundle(url: bundleURL)?.infoDictionary ?? [:])
    cache.withLock { state in
      state.hostsUIKitByBundlePath[path] = hosts
      state.bundlePathByPID[pid] = path
      state.hostsUIKitByPID[pid] = hosts
    }
    return hosts
  }

  /// Synchronously wait for any queued off-main probes (used by unit tests).
  static func drainProbesForTesting() {
    probeQueue.sync {}
  }

  /// Clear cached classifications (used by unit tests).
  static func resetCacheForTesting() {
    probeQueue.sync {}
    cache.withLock { state in
      state.hostsUIKitByBundlePath.removeAll()
      state.hostsUIKitByPID.removeAll()
      state.bundlePathByPID.removeAll()
    }
  }

  /// A UIKit app declares the device families it targets; an AppKit app does
  /// not.
  static func hostsUIKit(infoDictionary: [String: Any]) -> Bool {
    infoDictionary["UIDeviceFamily"] != nil
  }

  /// The modifier keys `flags` holds, in the order they go down.
  static func modifierKeys(in flags: CGEventFlags) -> [(key: CGKeyCode, flag: CGEventFlags)] {
    let modifiers: [(key: CGKeyCode, flag: CGEventFlags)] = [
      (CGKeyCode(kVK_Control), .maskControl),
      (CGKeyCode(kVK_Option), .maskAlternate),
      (CGKeyCode(kVK_Shift), .maskShift),
      (CGKeyCode(kVK_Command), .maskCommand),
    ]
    return modifiers.filter { flags.contains($0.flag) }
  }
}

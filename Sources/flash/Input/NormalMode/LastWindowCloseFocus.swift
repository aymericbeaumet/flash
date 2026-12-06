import CoreGraphics
import Foundation

/// Tracks a frontmost app whose focused window just closed or minimized so
/// macOS does not leave NORMAL mode talking to an invisible windowless app
/// while another app fills the screen underneath.
///
/// - In NORMAL mode: once the bounded WindowServer settle confirms the app has
///   no visible window left, focus moves to the topmost visible regular app
///   window on the active Space.
/// - Outside NORMAL (notably INSERT): focus stays on the windowless app so
///   macOS sequences like `⌘W` followed by `⌘Q` or `⌘N` still reach it. If the
///   user then enters NORMAL while that app is still frontmost and windowless,
///   focus moves to the topmost visible window underneath.
struct LastWindowCloseFocus: Equatable {
  enum Phase: Equatable {
    case idle
    case settling(pid: pid_t, generation: UInt64)
    case pendingNormalEntry(pid: pid_t)
  }

  enum Action: Equatable {
    case none
    case focusTopmostVisibleWindow(excludingPID: pid_t)
  }

  private(set) var phase: Phase = .idle
  private var nextGeneration: UInt64 = 0

  /// The frontmost app's focused window closed or minimized. Returns the
  /// generation token the bounded settle passes must carry.
  mutating func windowLeftScreen(pid: pid_t) -> UInt64 {
    nextGeneration &+= 1
    let generation = nextGeneration
    phase = .settling(pid: pid, generation: generation)
    return generation
  }

  /// Outcome of one bounded WindowServer settle pass for `(pid, generation)`.
  /// An early pass (`isFinal == false`) that still sees a window keeps waiting
  /// because closing windows can remain in the window list briefly while
  /// animating out.
  mutating func settledWindowCheck(
    pid: pid_t,
    generation: UInt64,
    hasWindow: Bool,
    inNormalMode: Bool,
    isFinal: Bool
  ) -> Action {
    guard phase == .settling(pid: pid, generation: generation) else { return .none }
    if hasWindow {
      if isFinal { phase = .idle }
      return .none
    }
    if inNormalMode {
      phase = .idle
      return .focusTopmostVisibleWindow(excludingPID: pid)
    }
    phase = .pendingNormalEntry(pid: pid)
    return .none
  }

  /// Flash entered NORMAL while `frontmostPID` is the active non-Flash app.
  /// If a settle pass for `frontmostPID` is still in flight, keep it running so
  /// it fires immediately once WindowServer finishes dropping the closing
  /// window.
  mutating func enteredNormal(frontmostPID: pid_t?) -> Action {
    switch phase {
    case .idle:
      return .none
    case .settling(let pid, _):
      if frontmostPID != pid { phase = .idle }
      return .none
    case .pendingNormalEntry(let pid):
      phase = .idle
      guard frontmostPID == pid else { return .none }
      return .focusTopmostVisibleWindow(excludingPID: pid)
    }
  }

  mutating func windowCreated(pid: pid_t) {
    switch phase {
    case .settling(let tracked, _) where tracked == pid:
      phase = .idle
    case .pendingNormalEntry(let tracked) where tracked == pid:
      phase = .idle
    default:
      break
    }
  }

  mutating func appActivated(pid: pid_t) {
    switch phase {
    case .settling(let tracked, _) where tracked != pid:
      phase = .idle
    case .pendingNormalEntry(let tracked) where tracked != pid:
      phase = .idle
    default:
      break
    }
  }

  mutating func appTerminated(pid: pid_t) {
    switch phase {
    case .settling(let tracked, _) where tracked == pid:
      phase = .idle
    case .pendingNormalEntry(let tracked) where tracked == pid:
      phase = .idle
    default:
      break
    }
  }

  mutating func cancel() {
    phase = .idle
  }

  /// Whether `pid` still has a real user-facing window on screen: an opaque
  /// layer-0 window or modal panel. Menu-bar status items (`statusWindow`) and
  /// Finder's desktop (negative layer) do not count as open windows.
  static func hasVisibleWindow(for pid: pid_t, in entries: [WindowSnapshot.Entry]) -> Bool {
    let modalLayer = Int(CGWindowLevelForKey(.modalPanelWindow))
    return entries.contains { entry in
      entry.pid == pid && entry.occludes && (entry.layer == 0 || entry.layer == modalLayer)
    }
  }

  /// The highest-z visible regular-app window on the active Space other than
  /// `excludingPID` and Flash itself, or `nil` on an empty Space.
  static func topmostVisibleTargetPID(
    in entries: [WindowSnapshot.Entry],
    excludingPID: pid_t,
    selfPID: pid_t,
    isRegularApp: (pid_t) -> Bool
  ) -> pid_t? {
    entries.first { entry in
      entry.layer == 0
        && entry.occludes
        && entry.pid > 0
        && entry.pid != excludingPID
        && entry.pid != selfPID
        && isRegularApp(entry.pid)
    }?.pid
  }
}

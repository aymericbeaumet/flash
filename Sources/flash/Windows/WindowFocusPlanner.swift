import CoreGraphics
import Foundation

enum WindowFocusDirection: String, Hashable, CaseIterable, Sendable {
  case left, right, up, down
}

struct WindowFocusCandidate<ID: Hashable> {
  let id: ID
  let frame: CGRect
}

/// One on-screen window as WindowServer orders it, front first.
struct WindowFocusZEntry: Equatable, Sendable {
  let pid: pid_t
  let frame: CGRect
}

/// A run of `window next` / `window previous` presses in one app.
struct WindowAppCycleRun<ID: Hashable>: Equatable {
  /// The app's windows in the stacking order the run's first press read.
  let order: [ID]
  /// The window the last press raised.
  let index: Int
  /// The window focused when the last press ran, until its raise is observed.
  let anchor: ID?

  var selected: ID { order[index] }

  /// The run once focus moved to `focused`: reaching the raised window settles
  /// the last press.
  func observing(_ focused: ID) -> Self {
    focused == selected ? Self(order: order, index: index, anchor: nil) : self
  }
}

enum WindowFocusPlanner {
  /// Two frames of the same window read through Accessibility and through
  /// WindowServer agree within this many points on every edge.
  static let frameMatchTolerance: CGFloat = 2

  /// The catalog's windows in WindowServer order: each z entry claims the
  /// first unclaimed catalog window of its pid with the same frame.
  static func zOrdered<ID: Hashable>(
    _ windows: [WindowFocusCandidate<ID>], zOrder: [WindowFocusZEntry], pid: (ID) -> pid_t
  ) -> [ID] {
    var claimed = Set<ID>()
    var ordered: [ID] = []
    for entry in zOrder {
      guard
        let match = windows.first(where: { candidate in
          !claimed.contains(candidate.id) && pid(candidate.id) == entry.pid
            && framesMatch(candidate.frame, entry.frame)
        })
      else { continue }
      claimed.insert(match.id)
      ordered.append(match.id)
    }
    return ordered
  }

  /// `mouse screens --focus`: the first window in stacking order whose display
  /// is the one named `identity`.
  static func frontmost<ID: Hashable>(
    onScreen identity: String, screens: [WindowScreenLayout], ordered: [ID],
    frames: [ID: CGRect]
  ) -> ID? {
    guard let index = screens.firstIndex(where: { $0.identity == identity }) else { return nil }
    let display = screens[index].frame
    return ordered.first { id in
      guard let frame = frames[id], frame.intersects(display) else { return false }
      return WindowMover.screenIndex(forFrame: frame, screens: screens) == index
    }
  }

  static func framesMatch(_ a: CGRect, _ b: CGRect) -> Bool {
    WindowMover.framesApproximatelyEqual(a, b, tolerance: frameMatchTolerance)
  }

  /// `window focus --direction=next|previous|behind` over the z-ordered catalog.
  static func cycle<ID: Hashable>(
    _ cycle: WindowFocusCycle, from sourceID: ID, ordered: [ID],
    frames: [ID: CGRect]
  ) -> ID? {
    guard let index = ordered.firstIndex(of: sourceID), ordered.count > 1 else { return nil }
    switch cycle {
    case .next:
      return ordered[(index + 1) % ordered.count]
    case .previous:
      return ordered[(index - 1 + ordered.count) % ordered.count]
    case .behind:
      guard let source = frames[sourceID] else { return nil }
      return ordered.dropFirst(index + 1).first { frames[$0]?.intersects(source) ?? false }
    }
  }

  /// `window next` / `window previous` over the focused app's z-ordered
  /// windows, keeping the initial order across a run of presses.
  static func appCycle<ID: Hashable>(
    _ cycle: WindowAppCycle, focused: ID, ordered: [ID], run: WindowAppCycleRun<ID>?
  ) -> WindowAppCycleRun<ID>? {
    let current = ordered.contains(focused) ? ordered : [focused] + ordered
    let order: [ID]
    let index: Int
    if let run, Set(run.order) == Set(current) {
      order = run.order
      index = run.anchor == focused ? run.index : (order.firstIndex(of: focused) ?? run.index)
    } else {
      order = current
      index = current.firstIndex(of: focused) ?? 0
    }
    guard order.count > 1 else { return nil }
    let step = cycle == .next ? 1 : order.count - 1
    return WindowAppCycleRun(order: order, index: (index + step) % order.count, anchor: focused)
  }

  static func nearest<ID: Hashable>(
    _ direction: WindowFocusDirection, from sourceID: ID,
    in windows: [WindowFocusCandidate<ID>]
  ) -> ID? {
    guard let source = windows.first(where: { $0.id == sourceID }) else { return nil }
    let origin = CGPoint(x: source.frame.midX, y: source.frame.midY)
    return windows.enumerated().compactMap { index, candidate -> (ID, CGFloat, Int)? in
      guard candidate.id != sourceID else { return nil }
      let point = CGPoint(x: candidate.frame.midX, y: candidate.frame.midY)
      let primary: CGFloat
      let crossGap: CGFloat
      switch direction {
      case .left, .right:
        primary = direction == .left ? origin.x - point.x : point.x - origin.x
        crossGap = max(
          0,
          max(source.frame.minY - candidate.frame.maxY, candidate.frame.minY - source.frame.maxY))
      case .up, .down:
        primary = direction == .up ? point.y - origin.y : origin.y - point.y
        crossGap = max(
          0,
          max(source.frame.minX - candidate.frame.maxX, candidate.frame.minX - source.frame.maxX))
      }
      guard primary > 0 else { return nil }
      return (candidate.id, primary + crossGap * 4, index)
    }.min { lhs, rhs in
      lhs.1 == rhs.1 ? lhs.2 < rhs.2 : lhs.1 < rhs.1
    }?.0
  }
}

/// Container layout option authored in `[[window_rules]]` and forwarded to the
/// `tiling` plugin via `host.windows window_rules`.
enum WindowRuleTilingLayout: String, CaseIterable, Equatable, Sendable {
  case tiles
  case accordion
}

/// One unified `[[window_rules]]` entry consumed by both core window placement
/// and the `tiling` plugin. Matches by any combination of `bundle_id`, `app`,
/// `title_contains`, `role` and `subrole`, and specifies placement (`move`)
/// and/or tiling (`floats`, `workspace`, `layout`) actions. The first matching
/// rule wins in file order.
struct WindowRule: Equatable, Sendable {
  var bundleID: String?
  var app: String?
  var titleContains: String?
  var role: String?
  var subrole: String?
  var move: MoveWindowParams?
  /// nil: dialogs and palettes float, standard windows tile.
  var floats: Bool?
  var workspace: String?
  var layout: WindowRuleTilingLayout?

  /// Workspace names are a single non-empty word of at most 32 characters.
  static func isValidWorkspaceName(_ name: String) -> Bool {
    !name.isEmpty && name.count <= 32
      && name.unicodeScalars.allSatisfy { !$0.properties.isWhitespace && $0.value >= 0x20 }
  }

  init(
    bundleID: String? = nil,
    app: String? = nil,
    titleContains: String? = nil,
    role: String? = nil,
    subrole: String? = nil,
    move: MoveWindowParams? = nil,
    floats: Bool? = nil,
    workspace: String? = nil,
    layout: WindowRuleTilingLayout? = nil
  ) {
    self.bundleID = bundleID
    self.app = app
    self.titleContains = titleContains
    self.role = role
    self.subrole = subrole
    self.move = move
    self.floats = floats
    self.workspace = workspace
    self.layout = layout
  }

  var hasMatchCriteria: Bool {
    bundleID != nil || app != nil || titleContains != nil || role != nil || subrole != nil
  }

  var hasPlacementAction: Bool { move != nil }
  var hasTilingAction: Bool { floats != nil || workspace != nil || layout != nil }

  func matches(
    bundleID: String?,
    appName: String? = nil,
    title: String? = nil,
    role: String? = nil,
    subrole: String? = nil
  ) -> Bool {
    if let requiredBundleID = self.bundleID {
      guard bundleID == requiredBundleID else { return false }
    }
    if let requiredApp = self.app {
      guard let appName, appName.caseInsensitiveCompare(requiredApp) == .orderedSame else {
        return false
      }
    }
    if let requiredRole = self.role {
      guard role == requiredRole else { return false }
    }
    if let requiredSubrole = self.subrole {
      guard subrole == requiredSubrole else { return false }
    }
    if let requiredTitle = self.titleContains {
      guard title?.range(of: requiredTitle, options: .caseInsensitive) != nil else {
        return false
      }
    }
    return true
  }

  /// First rule matching a window. Lazy closures (`role`, `subrole`, `title`)
  /// avoid AX round trips unless a candidate rule that passed cheaper checks
  /// actually needs them.
  static func first(
    in rules: [WindowRule],
    bundleID: String?,
    appName: String? = nil,
    role: () -> String? = { nil },
    subrole: () -> String? = { nil },
    title: () -> String? = { nil },
    where predicate: (WindowRule) -> Bool = { _ in true }
  ) -> WindowRule? {
    var cachedRole: String??
    var cachedSubrole: String??
    var cachedTitle: String??
    for rule in rules where predicate(rule) {
      if let requiredBundleID = rule.bundleID, bundleID != requiredBundleID { continue }
      if let requiredApp = rule.app {
        guard let appName, appName.caseInsensitiveCompare(requiredApp) == .orderedSame else {
          continue
        }
      }
      if let requiredRole = rule.role {
        if cachedRole == nil { cachedRole = .some(role()) }
        guard (cachedRole ?? nil) == requiredRole else { continue }
      }
      if let requiredSubrole = rule.subrole {
        if cachedSubrole == nil { cachedSubrole = .some(subrole()) }
        guard (cachedSubrole ?? nil) == requiredSubrole else { continue }
      }
      if let requiredTitle = rule.titleContains {
        if cachedTitle == nil { cachedTitle = .some(title()) }
        guard (cachedTitle ?? nil)?.range(of: requiredTitle, options: .caseInsensitive) != nil
        else { continue }
      }
      return rule
    }
    return nil
  }
}

/// Which windows the placement rules already judged: each AX window identity
/// once per rule set. A window no rule matched stays checked even if its
/// title changes later; a matched rule whose move did not land stays due.
struct PlacementRuleChecks<Key: Hashable>: Equatable {
  private(set) var checked: Set<Key> = []

  mutating func rule(
    for key: Key,
    in rules: [WindowRule],
    bundleID: String?,
    appName: String? = nil,
    role: () -> String? = { nil },
    subrole: () -> String? = { nil },
    title: () -> String? = { nil }
  ) -> WindowRule? {
    guard !checked.contains(key) else { return nil }
    guard
      let rule = WindowRule.first(
        in: rules, bundleID: bundleID, appName: appName, role: role, subrole: subrole,
        title: title, where: \.hasPlacementAction)
    else {
      checked.insert(key)
      return nil
    }
    return rule
  }

  mutating func applied(_ key: Key) { checked.insert(key) }
  mutating func reset() { checked.removeAll() }
  mutating func forget(_ key: Key) { checked.remove(key) }
  mutating func forget(where predicate: (Key) -> Bool) {
    checked = checked.filter { !predicate($0) }
  }
}

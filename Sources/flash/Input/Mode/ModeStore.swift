import Foundation

// Owns the one `ModeState` value and is its only mutator. Every mode change in
// the app flows through `dispatch` → `ModeReducer.reduce` → `perform(effects)`.
//
// AppKit-free: it holds the pure reducer plus a `perform` closure that the
// AppKit edge (AppDelegate) installs to execute effects. The closure is set
// once during launch; events dispatched before startup are ignored by the
// reducer until `.startup` initializes the lifecycle.
final class ModeStore {
  private(set) var state: ModeState
  var mode: Mode { state.mode }
  var lifecycle: ModeLifecycle { state.lifecycle }

  private enum Delivery { case idle, performing }
  private var delivery = Delivery.idle
  private var pendingEvents: [ModeEvent] = []

  /// Installed by the executor (AppDelegate). Receives the effects plus the
  /// previous/next mode so it can run leave/enter bookkeeping.
  var perform: ((_ effects: [ModeEffect], _ previous: Mode, _ next: Mode) -> Void)?

  /// Default initializer starts `.uninitialized` (used by `AppDelegate` at
  /// launch). Passing an explicit `initial` mode starts `.running` (used by
  /// unit tests that drive transitions directly).
  init(initial: Mode? = nil) {
    if let initial {
      state = ModeState(mode: initial, lifecycle: .running)
    } else {
      state = ModeState(mode: .disabled, lifecycle: .uninitialized)
    }
  }

  @discardableResult
  func dispatch(_ event: ModeEvent) -> Mode {
    pendingEvents.append(event)
    guard delivery == .idle else { return state.mode }
    delivery = .performing
    defer { delivery = .idle }
    while !pendingEvents.isEmpty {
      let previous = state
      let (next, effects) = ModeReducer.reduce(previous, pendingEvents.removeFirst())
      state = next
      if next != previous || !effects.isEmpty {
        perform?(effects, previous.mode, next.mode)
      }
    }
    return state.mode
  }
}

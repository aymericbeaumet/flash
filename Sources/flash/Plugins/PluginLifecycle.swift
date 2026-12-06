import Foundation

/// Pure ownership model for one plugin definition. Every attempt and delayed
/// effect belongs to a generation; stopping or replacing it invalidates all
/// outstanding work, including work that has not spawned a child yet.
struct PluginLifecycle {
  enum State: Equatable {
    case initial, idle, installing, launching, running, backoff, stopped, failed
    /// A `publish_then_exit` child ran to its clean exit: its catalog is
    /// held by the host and no child exists. Only a reload leaves it.
    case published
  }

  enum Event {
    case start(resident: Bool)
    case activate
    /// The child exists only to feed status surfaces and none shows it any
    /// more: tear it down and return to `idle`, keeping the failure budget,
    /// so a crash-looping plugin cannot earn a fresh budget on each toggle.
    case deactivate
    case reload(resident: Bool)
    case installed(UInt64)
    case initialized(UInt64)
    /// The running child exited 0 and its manifest says that is the end of
    /// its run (`publish_then_exit`): not a failure, nothing to retry.
    case completed(UInt64)
    case interrupted(UInt64)
    case retry(UInt64)
    case reject(UInt64)
    case stop
  }

  enum Effect: Equatable {
    case teardown
    case start(UInt64)
    case retry(UInt64, Int)
    case park
    /// Keep the catalog and re-arm the watchers that run the plugin again.
    case rest
  }

  /// Where one `perform` goes, from the state alone.
  enum PerformRoute: Equatable {
    case unhandled
    case dispatch
    /// Queued until the child is running; the deferral deadline settles it.
    case wait
    /// Queued, and the on-demand child is spawned for it.
    case waitAndActivate
  }

  private(set) var state: State = .initial
  private(set) var generation: UInt64 = 0
  private(set) var failures: [TimeInterval] = []

  /// A definition not yet started (`initial`) only queues: `start` spawns an
  /// on-demand child for whatever waits by then. A replacement is published
  /// to dispatch before its predecessor has stopped, so a request made in
  /// that window must never spawn the replacement beside the old child.
  static func performRoute(state: State, onDemand: Bool) -> PerformRoute {
    switch state {
    case .running: return .dispatch
    // A published plugin's rows carry host effects: nothing to ask it.
    case .failed, .stopped, .published: return .unhandled
    case .initial, .installing, .launching, .backoff: return .wait
    case .idle: return onDemand ? .waitAndActivate : .wait
    }
  }

  var runtimeState: PluginRuntimeState {
    switch state {
    case .initial, .idle, .backoff, .stopped: return .stopped
    case .installing: return .installing
    case .launching: return .launching
    case .running: return .running
    case .published: return .published
    case .failed: return .failed
    }
  }

  mutating func transition(
    _ event: Event, now: TimeInterval, restartLimit: Int,
    restartWindow: TimeInterval, restartDelay: (Int) -> Int
  ) -> [Effect] {
    switch event {
    case .start(let resident):
      guard state == .initial || state == .stopped else { return [] }
      state = .idle
      return resident ? begin() : []
    case .activate:
      guard state == .idle || state == .initial else { return [] }
      return begin()
    case .deactivate:
      generation &+= 1
      state = .idle
      return [.teardown]
    case .reload(let resident):
      generation &+= 1
      failures.removeAll()
      state = .idle
      return [.teardown] + (resident ? begin() : [])
    case .installed(let token):
      guard token == generation, state == .installing else { return [] }
      state = .launching
      return []
    case .initialized(let token):
      guard token == generation, state == .launching else { return [] }
      state = .running
      // A handshake is not evidence of sustained health. Failures expire
      // from the rolling window when the next failure is observed.
      return []
    case .completed(let token):
      guard token == generation, state == .running else { return [] }
      generation &+= 1
      state = .published
      return [.teardown, .rest]
    case .interrupted(let token):
      guard token == generation,
        state == .installing || state == .launching || state == .running
      else { return [] }
      failures.removeAll { $0 < now - restartWindow }
      failures.append(now)
      if failures.count > restartLimit {
        state = .failed
        return [.teardown, .park]
      }
      state = .backoff
      return [.teardown, .retry(generation, restartDelay(failures.count - 1))]
    case .retry(let token):
      guard token == generation, state == .backoff else { return [] }
      return begin()
    case .reject(let token):
      guard token == generation, state != .stopped else { return [] }
      state = .failed
      return [.teardown, .park]
    case .stop:
      generation &+= 1
      state = .stopped
      return [.teardown]
    }
  }

  /// Atomically promotes a running plugin from `expectedGeneration` to a
  /// freshly mounted shadow generation during blue-green reload without ever
  /// leaving `.running`.
  mutating func promoteBlueGreen(from expectedGeneration: UInt64) -> UInt64? {
    guard state == .running, generation == expectedGeneration else { return nil }
    generation &+= 1
    failures.removeAll()
    return generation
  }

  /// Re-arms a manually loaded plugin even if it was `.stopped` or `.failed`.
  mutating func forceActivate() -> [Effect] {
    if state == .running || state == .launching || state == .installing {
      return []
    }
    failures.removeAll()
    return begin()
  }

  private mutating func begin() -> [Effect] {
    generation &+= 1
    state = .installing
    return [.start(generation)]
  }
}

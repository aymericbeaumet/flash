import Foundation

/// Discovery may be replaced immediately. A pending commit may be cancelled
/// before input starts; an active gesture retains ownership until its mouse-up.
/// Only the latest replacement waits behind an active gesture.
///
/// A commit that raises its target app carries that app's pid as its
/// `handoff`: the activation it then waits for is part of the commit, not a
/// reason to cancel it. `isHandoff` tells the dismissal observers apart.
struct ActivationLifecycle<Request> {
  enum Phase: Equatable {
    case idle
    case discovering(UInt64)
    case pendingCommit(UInt64, handoff: pid_t?)
    case committing(UInt64, handoff: pid_t?)
  }

  /// What a dismissal observer saw: the workspace activating `pid`, focus
  /// leaving Flash (the panel resigning key during a raise), or a Space switch.
  enum Departure: Equatable {
    case activated(pid_t)
    case focusLost
    case spaceChanged
  }

  struct Completion {
    let applyOutcome: Bool
    let replacement: Request?
  }

  private(set) var generation: UInt64 = 0
  private(set) var phase: Phase = .idle
  private var replacement: Request?
  /// Teardown for a pending commit's frontmost wait (`whenFrontmost` observer
  /// and 400 ms timer), invoked immediately if the pending commit is cancelled.
  private var pendingCancel: (() -> Void)?

  var inFlight: Bool { phase != .idle }
  var isCommitting: Bool {
    if case .committing = phase { return true }
    return false
  }

  /// Returns false when the request must wait for owned input to finish.
  mutating func requestReplacement(_ request: Request) -> Bool {
    if isCommitting {
      generation &+= 1
      replacement = request
      return false
    }
    invalidate()
    return true
  }

  mutating func begin() -> UInt64 {
    precondition(!isCommitting)
    runPendingCancel()
    generation &+= 1
    phase = .discovering(generation)
    return generation
  }

  @discardableResult
  mutating func complete(token: UInt64) -> Bool {
    guard phase == .discovering(token), isCurrent(token) else { return false }
    phase = .idle
    return true
  }

  /// `handoffTo` names the app the commit raises and waits for before it
  /// posts; nil when the target is already frontmost, never activates, or
  /// during commit-time point resolution.
  mutating func prepareCommit(handoffTo pid: pid_t? = nil) -> UInt64? {
    guard !isCommitting else { return nil }
    runPendingCancel()
    generation &+= 1
    phase = .pendingCommit(generation, handoff: pid)
    return generation
  }

  /// Complete a pre-gesture pending commit step (such as commit-time point
  /// verification) without transitioning to `.committing`.
  @discardableResult
  mutating func completePendingCommit(token: UInt64) -> Bool {
    guard case .pendingCommit(token, _) = phase, isCurrent(token) else { return false }
    pendingCancel = nil
    phase = .idle
    return true
  }

  /// Attach teardown for a pending commit's handoff wait; if `token` is
  /// already obsolete, `cancel` runs immediately.
  mutating func setPendingCancel(token: UInt64, _ cancel: @escaping () -> Void) {
    guard case .pendingCommit(token, _) = phase, isCurrent(token) else {
      cancel()
      return
    }
    pendingCancel = cancel
  }

  mutating func startCommit(token: UInt64) -> Bool {
    guard case .pendingCommit(token, let handoff) = phase, isCurrent(token) else { return false }
    pendingCancel = nil
    phase = .committing(token, handoff: handoff)
    return true
  }

  mutating func completeCommit(token: UInt64) -> Completion? {
    guard case .committing(token, _) = phase else { return nil }
    let result = Completion(applyOutcome: isCurrent(token), replacement: replacement)
    phase = .idle
    replacement = nil
    return result
  }

  /// Whether `departure` is the handoff the current commit is waiting on —
  /// its target coming forward, or the focus loss that raise causes — rather
  /// than the user leaving. True only for a current commit with a handoff:
  /// activating any other app, a Space switch, a superseded commit, and
  /// discovery all cancel.
  func isHandoff(_ departure: Departure) -> Bool {
    let (token, handoff): (UInt64, pid_t?)
    switch phase {
    case .pendingCommit(let current, let pid), .committing(let current, let pid):
      (token, handoff) = (current, pid)
    case .idle, .discovering:
      return false
    }
    guard let handoff, isCurrent(token) else { return false }
    switch departure {
    case .activated(let pid): return pid == handoff
    case .focusLost: return true
    case .spaceChanged: return false
    }
  }

  /// Cancellation suppresses outcomes immediately, cancels any pending handoff
  /// wait, and retains an active gesture until its release event completes.
  mutating func invalidate() {
    generation &+= 1
    replacement = nil
    if !isCommitting {
      phase = .idle
      runPendingCancel()
    }
  }

  private mutating func runPendingCancel() {
    let cancel = pendingCancel
    pendingCancel = nil
    cancel?()
  }

  func isCurrent(_ token: UInt64) -> Bool { generation == token }
}

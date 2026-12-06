import AppKit
import Carbon.HIToolbox
import FlashCore
import Foundation

/// Pure post-hover observation state machine for Hover-Then-Rehint (`mf`).
///
/// After hovering a target via `mf` (`mouse target --move`), Flash arms a short
/// observation window (`observationWindowMs`, ~300 ms) on `PollScheduler`
/// watching for a structural AX mutation on the hovered app. If the app reveals
/// new interactive controls near the hovered row/region (Slack message hover
/// actions, GitHub PR buttons, Linear row toolbars), Flash automatically shows
/// clickable hints over the newly revealed controls. Any user input, focus
/// change, or mode transition cancels the window immediately.
struct HoverRehintTracker {
  static let observationWindowMs: Int = 300
  static let settleDelayMs: Int = 60
  static let horizontalRadius: CGFloat = 560
  static let verticalRadius: CGFloat = 64

  struct Pending {
    var generation: UInt64
    var pid: pid_t
    var hoveredPoint: CGPoint
    var hoveredFrame: CGRect
    var baselineDirtyToken: UInt64
    var baselineTargets: [JumpTarget]
    var mutationObserved: Bool = false
  }

  private(set) var pending: Pending?
  private var nextGeneration: UInt64 = 0

  @discardableResult
  mutating func arm(
    pid: pid_t,
    hoveredPoint: CGPoint,
    hoveredFrame: CGRect,
    baselineDirtyToken: UInt64,
    baselineTargets: [JumpTarget]
  ) -> UInt64 {
    nextGeneration &+= 1
    pending = Pending(
      generation: nextGeneration,
      pid: pid,
      hoveredPoint: hoveredPoint,
      hoveredFrame: hoveredFrame,
      baselineDirtyToken: baselineDirtyToken,
      baselineTargets: baselineTargets)
    return nextGeneration
  }

  /// Notes a structural AX mutation on `pid`. Returns the active generation
  /// the first time the dirty token advances past `baselineDirtyToken`.
  mutating func noteMutation(pid: pid_t, currentDirtyToken: UInt64) -> UInt64? {
    guard var current = pending,
      current.pid == pid,
      currentDirtyToken != current.baselineDirtyToken,
      !current.mutationObserved
    else { return nil }
    current.mutationObserved = true
    pending = current
    return current.generation
  }

  mutating func cancel() {
    pending = nil
  }

  /// Filters `after` down to newly revealed non-chrome interactive targets
  /// intersecting the hovered row/region that were absent from `baseline`.
  static func newlyRevealedTargets(
    baseline: [JumpTarget],
    after: [JumpTarget],
    hoveredPoint: CGPoint,
    hoveredFrame: CGRect
  ) -> [JumpTarget] {
    let region = hoverSearchRegion(hoveredPoint: hoveredPoint, hoveredFrame: hoveredFrame)
    return after.filter { candidate in
      guard !candidate.isWindowChrome else { return false }
      let frame = candidate.effectiveVisibleFrame
      guard frame.width > 0, frame.height > 0, region.intersects(frame) else { return false }
      return !baseline.contains { existing in
        targetsMatch(existing, candidate)
      }
    }
  }

  static func hoverSearchRegion(hoveredPoint: CGPoint, hoveredFrame: CGRect) -> CGRect {
    let base =
      hoveredFrame.isNull || hoveredFrame.isEmpty
      ? CGRect(x: hoveredPoint.x, y: hoveredPoint.y, width: 1, height: 1)
      : hoveredFrame
    return base.insetBy(dx: -horizontalRadius, dy: -verticalRadius)
  }

  private static func targetsMatch(_ lhs: JumpTarget, _ rhs: JumpTarget) -> Bool {
    if lhs.role == rhs.role,
      let lLabel = lhs.accessibilityLabel, !lLabel.isEmpty,
      let rLabel = rhs.accessibilityLabel, lLabel == rLabel,
      centerDistanceSq(lhs.effectiveVisibleFrame, rhs.effectiveVisibleFrame) <= 24 * 24
    {
      return true
    }
    let inter = lhs.effectiveVisibleFrame.intersection(rhs.effectiveVisibleFrame)
    if !inter.isNull, !inter.isEmpty {
      let interArea = inter.width * inter.height
      let unionArea =
        lhs.effectiveVisibleFrame.width * lhs.effectiveVisibleFrame.height
        + rhs.effectiveVisibleFrame.width * rhs.effectiveVisibleFrame.height
        - interArea
      if unionArea > 0, interArea / unionArea >= 0.75 {
        return true
      }
    }
    return false
  }

  private static func centerDistanceSq(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let dx = a.midX - b.midX
    let dy = a.midY - b.midY
    return dx * dx + dy * dy
  }
}

extension AppDelegate {
  func cancelHoverRehint() {
    hoverRehint.cancel()
    hoverRehintWindowDeadline.cancel()
    hoverRehintSettleDeadline.cancel()
  }

  func armHoverRehint(
    pid: pid_t,
    hoveredPoint: CGPoint,
    hoveredFrame: CGRect,
    baselineTargets: [JumpTarget]
  ) {
    guard modeStore.mode == .normal, !nativeSurfaceSuspended else {
      cancelHoverRehint()
      return
    }
    let baselineToken = monitor.structuralDirtyTokens[pid, default: 0]
    let generation = hoverRehint.arm(
      pid: pid,
      hoveredPoint: hoveredPoint,
      hoveredFrame: hoveredFrame,
      baselineDirtyToken: baselineToken,
      baselineTargets: baselineTargets)
    hoverRehintSettleDeadline.cancel()
    hoverRehintWindowDeadline.arm(afterMs: HoverRehintTracker.observationWindowMs) { [weak self] in
      guard let self, self.hoverRehint.pending?.generation == generation else { return }
      self.cancelHoverRehint()
    }
  }

  func hoverRehintUIDidChange(pid: pid_t) {
    let currentToken = monitor.structuralDirtyTokens[pid, default: 0]
    guard let generation = hoverRehint.noteMutation(pid: pid, currentDirtyToken: currentToken)
    else { return }
    hoverRehintSettleDeadline.arm(afterMs: HoverRehintTracker.settleDelayMs) { [weak self] in
      self?.runHoverRehintDiscovery(generation: generation)
    }
  }

  private func runHoverRehintDiscovery(generation: UInt64) {
    guard let pending = hoverRehint.pending,
      pending.generation == generation,
      modeStore.mode == .normal,
      !hintSession.isActive,
      !activationInFlight,
      !nativeSurfaceSuspended,
      let context = monitor.context(for: pending.pid)
    else {
      cancelHoverRehint()
      return
    }
    let baseline = pending.baselineTargets
    let hoveredPoint = pending.hoveredPoint
    let hoveredFrame = pending.hoveredFrame
    let pid = pending.pid
    monitor.discoverAsync(
      context: context,
      isCurrent: { [weak self] in
        self?.hoverRehint.pending?.generation == generation
      },
      completion: { [weak self] hints, _ in
        guard let self,
          self.hoverRehint.pending?.generation == generation,
          self.modeStore.mode == .normal,
          !self.hintSession.isActive,
          !self.activationInFlight,
          !self.nativeSurfaceSuspended
        else { return }
        self.cancelHoverRehint()
        let revealed = HoverRehintTracker.newlyRevealedTargets(
          baseline: baseline,
          after: hints.map(\.target),
          hoveredPoint: hoveredPoint,
          hoveredFrame: hoveredFrame)
        guard !revealed.isEmpty else { return }
        let assigned = self.assignHints(revealed, region: context.frontWindowFrame)
        guard !assigned.isEmpty else { return }
        let command: MouseCommand = .click(.leftClick, modifiers: [])
        self.hintSession = HintSession()
        self.hintSession.sourceAppPID = pid
        self.hintSession.command = command
        self.hintSession.surface = .targets
        self.hintSession.request = .target(command, nil)
        self.hintSession.capture = KeyboardCaptureTap.sessionCapture(
          tapInstalled: self.keyboardCaptureTap != nil && !self.frontmostAppIsFullScreen,
          secureInputEnabled: IsSecureEventInputEnabled())
        self.hintSession.hints = assigned
        self.hintSession.prefix = ""
        self.applyModeOverlay()
        self.presentHints(
          assigned,
          prepared: .miss,
          outcome: .miss,
          bundleIdentifier: context.bundleIdentifier,
          surface: "targets")
        FlashLog.debug("[activation] hover_rehint pid=\(pid) revealed=\(assigned.count)")
      })
  }
}

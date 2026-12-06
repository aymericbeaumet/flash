import AppKit
import ApplicationServices
import FlashCore
import FlashProviders

/// A hint provider whose discovery answers later, off the queue that asked:
/// a plugin, whose `hints` reply crosses a pipe. An activation asks it
/// without holding `axQueue`, so a plugin that is slow to answer delays its
/// own hints and no other walk. `completion` runs once, on any queue.
protocol DeferredHintProvider: FlashSource {
  func discover(in context: AppContext, completion: @escaping ([JumpTarget]) -> Void)
}

/// Activation discovery pipeline. Activation-time providers run first; when a
/// dynamically scoped provider explicitly declines with an empty result, Flash
/// falls through to the prepared continuous-provider model.
extension AppMonitor {
  // MARK: Discovery

  /// Synchronous prepared-model fast path. Returns the ready hints and outcome
  /// immediately on main when no uncached provider applies and a valid,
  /// non-degenerate prepared model matches the current window-list snapshot,
  /// letting `Activation.swift` present hints in one pass without painting an
  /// intermediate empty mode surface.
  func tryPreparedDiscovery(
    context: AppContext,
    windowEntries: [WindowSnapshot.Entry]? = nil,
    targetFilter: ((JumpTarget) -> Bool)? = nil
  ) -> (hints: [AssignedHint], outcome: DiscoveryOutcome)? {
    let pid = context.processID
    guard pid != getpid(), context.walkRoot == .focusedWindow else { return nil }
    let plan = registry.hintProviderPlan(for: context)
    guard plan.uncachedProviders.isEmpty, !plan.preparedProviders.isEmpty else { return nil }
    if observers[pid] == nil {
      installObserver(for: pid)
    }
    let startedAt = DispatchTime.now()
    let displayFrames = context.displays.isEmpty ? nil : context.displays.map(\.frame)
    let resolution = resolvePreparedModel(
      for: pid,
      bundleIdentifier: context.bundleIdentifier,
      windowEntries: windowEntries,
      displayFrames: displayFrames)
    guard case .model(let model) = resolution,
      !Self.discoveryLooksDegenerate(
        targets: model.targets.count, lastHealthy: healthyTargetCounts[pid])
    else { return nil }
    let cfg = snapshotConfig()
    if shouldDeferPreparedModelToOCRFallback(context: context, model: model, cfg: cfg) {
      return nil
    }
    noteHealthyTargets(model.targets.count, pid: pid, bundleIdentifier: context.bundleIdentifier)
    noteActivationFoundTargets(pid: pid, bundleIdentifier: context.bundleIdentifier)
    let path: String
    let hints: [AssignedHint]
    var extra: [String: String]
    if let targetFilter {
      let targets = model.targets.filter(targetFilter)
      path = "prepared_model_filter"
      hints = assignTargets(targets, cfg: cfg, region: context.frontWindowFrame)
      extra = ["model_targets": "\(model.targets.count)", "targets": "\(targets.count)"]
    } else {
      path = "prepared_model"
      hints = model.hints
      extra = ["targets": "\(model.targets.count)"]
    }
    if FlashLog.wouldEmit(.debug) {
      extra["path"] = path
      extra["pid"] = "\(pid)"
      extra["bundle"] = context.bundleIdentifier
      extra["hints"] = "\(hints.count)"
      extra["retried"] = "false"
      extra["target_filter"] = "\(targetFilter != nil)"
      extra["elapsed_ms"] = Self.elapsedMilliseconds(since: startedAt)
      FlashLog.debug("[discover] complete", fields: extra)
    }
    return (hints, DiscoveryOutcome(path: path, retried: false, miss: nil, missContext: nil))
  }

  /// Activation hot path. Dynamically scoped uncached providers (tmux) get the
  /// first chance to claim the context. Their explicit empty-result fallback
  /// can then use the prepared AX model without merging provider results.
  /// `completion` receives the hints and how they were obtained
  /// (`DiscoveryOutcome`). `isCurrent` tells a repair that is still waiting
  /// on the app whether the activation it serves is still wanted; once it is
  /// not, the repair stops and completes with what it has.
  /// `windowEntries` is the window list the activation already read, so the
  /// prepared-model lookup can recompute the window's visible region without
  /// a second WindowServer round trip; nil reads one here, on main.
  func discoverAsync(
    context: AppContext,
    windowEntries: [WindowSnapshot.Entry]? = nil,
    extraIgnoringPids: Set<pid_t> = [],
    targetFilter: ((JumpTarget) -> Bool)? = nil,
    forceOCR: Bool = false,
    isCurrent: @escaping () -> Bool = { true },
    completion: @escaping (_ hints: [AssignedHint], _ outcome: DiscoveryOutcome) -> Void
  ) {
    let pid = context.processID
    let startedAt = DispatchTime.now()
    let hasTargetFilter = targetFilter != nil
    func complete(
      path: String,
      hints: [AssignedHint],
      retried: Bool = false,
      miss: PreparedModelMiss? = nil,
      missContext: PreparedModelMissContext? = nil,
      extra: [String: String] = [:]
    ) {
      if FlashLog.wouldEmit(.debug) {
        var fields: [String: String] = [
          "path": path,
          "pid": "\(pid)",
          "bundle": context.bundleIdentifier,
          "hints": "\(hints.count)",
          "retried": "\(retried)",
          "target_filter": "\(hasTargetFilter)",
          "elapsed_ms": Self.elapsedMilliseconds(since: startedAt),
        ]
        if let miss { fields["miss"] = miss.rawValue }
        for (key, value) in extra {
          fields[key] = value
        }
        FlashLog.debug("[discover] complete", fields: fields)
      }
      completion(
        hints,
        DiscoveryOutcome(path: path, retried: retried, miss: miss, missContext: missContext))
    }

    let plan = registry.hintProviderPlan(for: context)

    // Flash is normally excluded from hint discovery because its overlays are
    // implementation UI, not user targets. The active About window is the one
    // exception: its exact frame is supplied by AppDelegate, and a fresh walk
    // avoids storing Flash's transient windows in the prepared-model cache.
    if pid == getpid() {
      let providers =
        forceOCR ? plan.preparedProviders : (plan.uncachedProviders + plan.preparedProviders)
      runActivationDiscovery(
        context: context,
        providers: providers,
        targetFilter: targetFilter,
        allowOCRFallback: true,
        forceOCR: forceOCR
      ) { result in
        complete(path: forceOCR ? "activation_ocr_forced" : "activation_self", hints: result.hints)
      }
      return
    }

    // An open context or dropdown menu is walked from its own frames, above
    // every window; the window's prepared model is neither served nor replaced.
    // If zero menus are still on screen (e.g. an app closed its menu without
    // posting `AXMenuClosed`), clear stale ownership and fall back to walking
    // the focused window (which also scopes any visible `AXPopover`).
    if context.walkRoot == .openMenus {
      discoverOpenMenus(context: context) { [weak self] hints, hadVisibleMenus in
        guard hadVisibleMenus else {
          self?.staleOpenMenusDetected?(context.processID)
          let fallbackContext = AppContext(
            bundleIdentifier: context.bundleIdentifier, processID: context.processID,
            runningApp: context.runningApp, frontWindowFrame: context.frontWindowFrame,
            allScreensFrame: context.allScreensFrame, displays: context.displays,
            walkRoot: .focusedWindow,
            accessibilityTreeWoken: context.accessibilityTreeWoken)
          self?.discoverAsync(
            context: fallbackContext, targetFilter: targetFilter, forceOCR: forceOCR,
            isCurrent: isCurrent, completion: completion)
          return
        }
        complete(path: hints.isEmpty ? "open_menu_empty" : "open_menu", hints: hints)
      }
      return
    }

    if observers[pid] == nil {
      installObserver(for: pid)
    }

    // Explicit `mouse target --ocr`: bypass cached prepared models and
    // uncached providers, run AX + forced OCR directly off-main, and never
    // pollute `preparedModels` with OCR targets.
    if forceOCR {
      runActivationDiscovery(
        context: context,
        windowEntries: windowEntries,
        extraIgnoringPids: extraIgnoringPids,
        providers: plan.preparedProviders,
        targetFilter: targetFilter,
        allowOCRFallback: true,
        forceOCR: true
      ) { [weak self] result in
        if result.collectedTargets > 0 {
          self?.noteActivationFoundTargets(
            pid: pid, bundleIdentifier: context.bundleIdentifier)
        }
        complete(path: "activation_ocr_forced", hints: result.hints)
      }
      return
    }

    func discoverPreparedFallback(afterVolatileDecline: Bool) {
      if plan.preparedProviders.isEmpty {
        guard !plan.fallbackProviders.isEmpty else {
          complete(path: "activation_no_fallback", hints: [])
          return
        }
        runActivationDiscovery(
          context: context,
          windowEntries: windowEntries,
          extraIgnoringPids: extraIgnoringPids,
          providers: [],
          targetFilter: targetFilter,
          allowOCRFallback: true,
          forceOCR: false
        ) { [weak self] result in
          if result.collectedTargets > 0 {
            self?.noteActivationFoundTargets(
              pid: pid, bundleIdentifier: context.bundleIdentifier)
          }
          complete(path: "activation_ocr_fallback", hints: result.hints)
        }
        return
      }

      // Non-focused-window walks (covering dialogs, overlays, `.elementsInFrame`)
      // never consult or overwrite the focused-window prepared model.
      if context.walkRoot != .focusedWindow {
        self.walkForActivation(
          context: context, windowEntries: windowEntries, extraIgnoringPids: extraIgnoringPids,
          providers: plan.preparedProviders, targetFilter: targetFilter,
          afterVolatileDecline: afterVolatileDecline, repaired: false, isCurrent: isCurrent
        ) { [weak self] result, retried in
          if result.collectedTargets > 0 {
            self?.noteActivationFoundTargets(
              pid: pid, bundleIdentifier: context.bundleIdentifier)
          }
          complete(path: "activation_surface", hints: result.hints, retried: retried)
        }
        return
      }

      // An empty prepared model is not an answer, it is a stale miss: it is
      // what a refresh that ran before the app had an AX tree leaves behind,
      // and serving it means the user presses `f` and gets no hints at all
      // while the status bar's own hints still appear. Measured on Slack: 5 of
      // 39 activations returned zero targets in 0.13 ms from this cache, while
      // a refresh on the same window finds about 92. Fall through and refresh.
      // A degenerate one is the same kind of miss: a Chromium or Firefox tree
      // caught mid-build once gave 1 target for a view that had 98.
      let displayFrames = context.displays.isEmpty ? nil : context.displays.map(\.frame)
      let resolution = resolvePreparedModel(
        for: pid,
        bundleIdentifier: context.bundleIdentifier,
        windowEntries: windowEntries,
        displayFrames: displayFrames,
        extraIgnoringPids: extraIgnoringPids)
      let miss: PreparedModelMiss
      switch resolution {
      case .miss(let reason): miss = reason
      case .model(let model):
        guard
          Self.discoveryLooksDegenerate(
            targets: model.targets.count, lastHealthy: healthyTargetCounts[pid])
        else {
          let cfg = snapshotConfig()
          if shouldDeferPreparedModelToOCRFallback(context: context, model: model, cfg: cfg) {
            supplementPreparedModelWithOCR(
              context: context, model: model, cfg: cfg, targetFilter: targetFilter
            ) { [weak self] hints, totalTargets in
              guard let self else { return }
              if totalTargets > 0 {
                self.noteActivationFoundTargets(
                  pid: pid, bundleIdentifier: context.bundleIdentifier)
              }
              complete(
                path: "activation_ocr_fallback",
                hints: hints,
                extra: ["targets": "\(totalTargets)"])
            }
            return
          }
          serve(model)
          return
        }
        miss = .degenerate
      }
      // Before the activation's walk cancels the pending work it describes.
      let missContext = preparedModelMissContext(
        for: pid, bundleIdentifier: context.bundleIdentifier)

      func serve(_ model: PreparedModel) {
        noteHealthyTargets(
          model.targets.count, pid: pid, bundleIdentifier: context.bundleIdentifier)
        noteActivationFoundTargets(pid: pid, bundleIdentifier: context.bundleIdentifier)
        if let targetFilter {
          let cfg = snapshotConfig()
          let targets = model.targets.filter(targetFilter)
          complete(
            path: "prepared_model_filter",
            hints: assignTargets(targets, cfg: cfg, region: context.frontWindowFrame),
            extra: [
              "model_targets": "\(model.targets.count)",
              "targets": "\(targets.count)",
            ])
        } else {
          complete(
            path: "prepared_model",
            hints: model.hints,
            extra: ["targets": "\(model.targets.count)"])
        }
      }

      refreshForActivation(
        context: context, windowEntries: windowEntries, extraIgnoringPids: extraIgnoringPids,
        afterVolatileDecline: afterVolatileDecline, isCurrent: isCurrent
      ) { [weak self] model, retried in
        guard let self else { return }
        if let model {
          let cfg = self.snapshotConfig()
          if self.shouldDeferPreparedModelToOCRFallback(context: context, model: model, cfg: cfg) {
            self.supplementPreparedModelWithOCR(
              context: context, model: model, cfg: cfg, targetFilter: targetFilter
            ) { [weak self] hints, totalTargets in
              guard let self else { return }
              if totalTargets > 0 {
                self.noteActivationFoundTargets(
                  pid: pid, bundleIdentifier: context.bundleIdentifier)
              }
              complete(
                path: "activation_ocr_fallback",
                hints: hints,
                retried: retried,
                miss: miss,
                missContext: missContext,
                extra: ["targets": "\(totalTargets)"])
            }
            return
          }
          if !model.targets.isEmpty {
            self.noteActivationFoundTargets(pid: pid, bundleIdentifier: context.bundleIdentifier)
          }
          if let targetFilter {
            let targets = model.targets.filter(targetFilter)
            complete(
              path: "prepared_model_refresh_filter",
              hints: self.assignTargets(targets, cfg: cfg, region: context.frontWindowFrame),
              retried: retried,
              miss: miss,
              missContext: missContext,
              extra: [
                "model_targets": "\(model.targets.count)",
                "targets": "\(targets.count)",
              ])
          } else {
            complete(
              path: "prepared_model_refresh",
              hints: model.hints,
              retried: retried,
              miss: miss,
              missContext: missContext,
              extra: ["targets": "\(model.targets.count)"])
          }
        } else {
          // A nil model also reaches a waiter that a newer activation of the
          // same app displaced; its walk would only queue ahead of that
          // activation's own, so it ends here instead.
          guard isCurrent() else {
            return complete(
              path: "activation_superseded", hints: [], retried: retried, miss: miss,
              missContext: missContext)
          }
          self.walkForActivation(
            context: context, windowEntries: windowEntries, extraIgnoringPids: extraIgnoringPids,
            providers: plan.preparedProviders, targetFilter: targetFilter,
            afterVolatileDecline: afterVolatileDecline, repaired: retried, isCurrent: isCurrent
          ) { [weak self] result, retried in
            if result.collectedTargets > 0 {
              self?.noteActivationFoundTargets(
                pid: pid, bundleIdentifier: context.bundleIdentifier)
            }
            complete(
              path: "activation_refresh_miss", hints: result.hints, retried: retried, miss: miss,
              missContext: missContext)
          }
        }
      }
    }

    guard !plan.uncachedProviders.isEmpty else {
      discoverPreparedFallback(afterVolatileDecline: false)
      return
    }
    runActivationDiscovery(
      context: context,
      windowEntries: windowEntries,
      extraIgnoringPids: extraIgnoringPids,
      providers: plan.uncachedProviders,
      targetFilter: targetFilter,
      allowOCRFallback: false,
      forceOCR: false
    ) { result in
      if result.allowsFallback {
        discoverPreparedFallback(
          afterVolatileDecline: plan.uncachedProviders.contains { $0.resultsAreVolatile })
      } else {
        complete(path: "activation_uncached", hints: result.hints, miss: .provider)
      }
    }
  }

  /// A walk to distrust: empty, or collapsed below a tenth of the last trusted
  /// result for the same app — a Chromium or Firefox tree caught mid-build, or
  /// a window read during an activation. Small apps (under 20 targets) are
  /// never judged by ratio.
  static func discoveryLooksDegenerate(targets: Int, lastHealthy: Int?) -> Bool {
    if targets == 0 { return true }
    guard let lastHealthy, lastHealthy >= 20 else { return false }
    return targets * 10 < lastHealthy
  }

  func noteHealthyTargets(_ count: Int, pid: pid_t, bundleIdentifier: String? = nil) {
    guard count > 0 else { return }
    healthyTargetCounts[pid] = count
    if let bundleIdentifier,
      AppTraits.cached(bundleIdentifier: bundleIdentifier)?.needsAccessibilityWake == true
    {
      wokenAsyncTreePIDs.insert(pid)
    }
  }

  /// An activation found targets in the app's own tree: whatever gated its
  /// background walks no longer holds.
  private func noteActivationFoundTargets(pid: pid_t, bundleIdentifier: String) {
    guard backgroundWalkGate.noteActivationTargets(pid: pid) else { return }
    FlashLog.debug(
      "[ax] model_refresh_ungated pid=\(pid) bundle=\(bundleIdentifier) reason=activation_targets")
  }

  /// The activation refresh, with one repair (`DegenerateRepair`): a
  /// degenerate result is walked once more — after a short settle, or once a
  /// runtime that builds its tree asynchronously reports it ready — and the
  /// fuller of the two is served. Never more than one extra walk, so an app
  /// that is genuinely empty ends silently. `completion` gets a nil model when
  /// no valid one came back (the caller then walks directly), and whether a
  /// repair walk ran.
  private func refreshForActivation(
    context: AppContext,
    windowEntries: [WindowSnapshot.Entry]? = nil,
    extraIgnoringPids: Set<pid_t> = [],
    afterVolatileDecline: Bool,
    isCurrent: @escaping () -> Bool,
    completion: @escaping (_ model: PreparedModel?, _ retried: Bool) -> Void
  ) {
    let pid = context.processID
    runModelRefresh(
      pid: pid, reason: .activation, windowEntries: windowEntries,
      extraIgnoringPids: extraIgnoringPids
    ) { [weak self] first in
      guard let self else { return }
      guard let first else { return completion(nil, false) }
      let lastHealthy = self.healthyTargetCounts[pid]
      guard Self.discoveryLooksDegenerate(targets: first.targets.count, lastHealthy: lastHealthy)
      else {
        self.noteHealthyTargets(
          first.targets.count, pid: pid, bundleIdentifier: context.bundleIdentifier)
        return completion(first, false)
      }
      self.repairDegenerateActivationWalk(
        context: context, targets: first.targets.count, afterVolatileDecline: afterVolatileDecline,
        isCurrent: isCurrent, keep: { completion(first, false) }
      ) { [weak self] detail in
        self?.runModelRefresh(
          pid: pid, reason: .activationRetry, extraIgnoringPids: extraIgnoringPids
        ) { [weak self] retried in
          guard let self else { return }
          Self.logRepairResult(
            pid: pid, first: first.targets.count, retried: retried?.targets.count, detail: detail)
          // A repair walk whose model came back invalid — the tree changed
          // while it was read, which is what a tree being built does, or the
          // app lost the front — hands the activation a direct walk instead
          // of the degenerate first result.
          guard let retried else { return completion(nil, true) }
          let best = retried.targets.count >= first.targets.count ? retried : first
          self.noteRepairedTargets(
            best.targets.count, pid: pid, lastHealthy: lastHealthy,
            bundleIdentifier: context.bundleIdentifier)
          completion(best, true)
        }
      }
    }
  }

  /// A walk served straight to the activation, without a prepared model:
  /// the fallback when the refresh's model came back invalid. It gets the
  /// same repair, unless it already follows one (`repaired`).
  private func walkForActivation(
    context: AppContext,
    windowEntries: [WindowSnapshot.Entry]? = nil,
    extraIgnoringPids: Set<pid_t> = [],
    providers: [FlashSource],
    targetFilter: ((JumpTarget) -> Bool)?,
    afterVolatileDecline: Bool,
    repaired: Bool,
    isCurrent: @escaping () -> Bool,
    completion: @escaping (_ result: DiscoveryResult, _ retried: Bool) -> Void
  ) {
    let pid = context.processID
    runActivationDiscovery(
      context: context, windowEntries: windowEntries, extraIgnoringPids: extraIgnoringPids,
      providers: providers, targetFilter: targetFilter, allowOCRFallback: true, forceOCR: false
    ) { [weak self] first in
      guard let self else { return }
      let lastHealthy = self.healthyTargetCounts[pid]
      guard !repaired,
        Self.discoveryLooksDegenerate(targets: first.collectedTargets, lastHealthy: lastHealthy)
      else {
        self.noteRepairedTargets(
          first.collectedTargets, pid: pid, lastHealthy: lastHealthy,
          bundleIdentifier: context.bundleIdentifier)
        return completion(first, repaired)
      }
      self.repairDegenerateActivationWalk(
        context: context, targets: first.collectedTargets,
        afterVolatileDecline: afterVolatileDecline, isCurrent: isCurrent,
        keep: { completion(first, false) }
      ) { [weak self] detail in
        self?.runActivationDiscovery(
          context: context, extraIgnoringPids: extraIgnoringPids, providers: providers,
          targetFilter: targetFilter, allowOCRFallback: true, forceOCR: false
        ) { [weak self] retried in
          Self.logRepairResult(
            pid: pid, first: first.collectedTargets, retried: retried.collectedTargets,
            detail: detail)
          let best = retried.collectedTargets >= first.collectedTargets ? retried : first
          self?.noteRepairedTargets(
            best.collectedTargets, pid: pid, lastHealthy: lastHealthy,
            bundleIdentifier: context.bundleIdentifier)
          completion(best, true)
        }
      }
    }
  }

  /// Decide how a degenerate activation walk is repaired and run the wait:
  /// `keep` serves the first result as it is (nothing to repair, or the
  /// activation went away), `rewalk` performs the one extra walk.
  private func repairDegenerateActivationWalk(
    context: AppContext, targets: Int, afterVolatileDecline: Bool,
    isCurrent: @escaping () -> Bool, keep: @escaping () -> Void,
    rewalk: @escaping (_ detail: String) -> Void
  ) {
    let pid = context.processID
    let lastHealthy = healthyTargetCounts[pid]
    // The first walk's `AppTraits.of` has cached the app's traits.
    let repair = Self.degenerateRepair(
      engine: AppTraits.cached(bundleIdentifier: context.bundleIdentifier)?.engine,
      afterVolatileDecline: afterVolatileDecline, lastHealthy: lastHealthy,
      knownEmpty: backgroundWalkGate.hasEmptyEvidence(pid))
    let repairName: String
    switch repair {
    case .none: return keep()
    case .retry: repairName = "retry"
    case .readinessLadder: repairName = "readiness"
    }
    FlashLog.info(
      "[discover] retry pid=\(pid) targets=\(targets) "
        + "last_healthy=\(lastHealthy.map(String.init) ?? "none") repair=\(repairName)")
    let startedAt = DispatchTime.now()
    let walk: (Int) -> Void = { steps in
      rewalk(
        "repair=\(repairName) steps=\(steps) "
          + "waited_ms=\(Self.elapsedMilliseconds(since: startedAt))")
    }
    activationRepairSerial &+= 1
    let clientID = "core:activation_repair:\(activationRepairSerial)"
    switch repair {
    case .none: break
    case .retry(let afterMs):
      armActivationRepairWake(clientID, afterMs: afterMs) {
        guard isCurrent() else { return keep() }
        walk(1)
      }
    case .readinessLadder(let delaysMs):
      climbActivationLadder(
        context: context, delaysMs: delaysMs, step: 0, clientID: clientID,
        isCurrent: isCurrent, abandon: keep, walk: walk)
    }
  }

  /// The repair waits for a tree the app is still building while the user
  /// waits on the hints, so each probe is an input-adjacent wake: `.system`,
  /// on the shared clock rather than a timer of its own.
  private func armActivationRepairWake(
    _ clientID: String, afterMs: Int, _ body: @escaping () -> Void
  ) {
    pollScheduler.scheduleOnce(
      clientID, afterMs: afterMs, priority: .system, on: .main, handler: body)
  }

  private static func logRepairResult(pid: pid_t, first: Int, retried: Int?, detail: String) {
    FlashLog.info(
      "[discover] retry_result pid=\(pid) first=\(first) "
        + "retried=\(retried.map(String.init) ?? "none") \(detail)")
  }

  /// A served result that no longer looks degenerate becomes the app's
  /// healthy count.
  private func noteRepairedTargets(
    _ count: Int, pid: pid_t, lastHealthy: Int?, bundleIdentifier: String? = nil
  ) {
    guard !Self.discoveryLooksDegenerate(targets: count, lastHealthy: lastHealthy) else { return }
    noteHealthyTargets(count, pid: pid, bundleIdentifier: bundleIdentifier)
  }

  /// One step of the activation's readiness ladder: wait on the shared clock
  /// (never sleep), then probe the tree on the AX queue — walk when it is
  /// ready, climb otherwise, and walk regardless at the last step. The activation going away (a
  /// replacement, Escape, focus leaving the app) ends the climb.
  private func climbActivationLadder(
    context: AppContext, delaysMs: [Int], step: Int, clientID: String,
    isCurrent: @escaping () -> Bool, abandon: @escaping () -> Void,
    walk: @escaping (_ steps: Int) -> Void
  ) {
    armActivationRepairWake(clientID, afterMs: delaysMs[step]) { [weak self] in
      guard let self else { return }
      guard isCurrent() else { return abandon() }
      guard step < delaysMs.count - 1 else { return walk(step + 1) }
      self.axQueue.async { [weak self] in
        let ready = AccessibilityReadiness.probe(
          pid: context.processID, bundleIdentifier: context.bundleIdentifier)
        DispatchQueue.main.async {
          guard let self else { return }
          guard isCurrent() else { return abandon() }
          if ready {
            walk(step + 1)
          } else {
            self.climbActivationLadder(
              context: context, delaysMs: delaysMs, step: step + 1, clientID: clientID,
              isCurrent: isCurrent, abandon: abandon, walk: walk)
          }
        }
      }
    }
  }

  /// `--scope=screen`: the explicit slower path. Walks the front-most
  /// interaction surface of every app on the focused window's screen —
  /// front-to-back z-order, capped at `maxApps` — through the same provider
  /// chains, the multi-surface visible-region finalizer, and one shared
  /// prefix-free assignment. Never deadline-truncated: each app's walk either
  /// completes or that app is dropped whole, so the complete-or-discard
  /// determinism contract holds per surface. The prepared model stays
  /// focused-app-only; this path always walks fresh. Picture in Picture
  /// players and the Stage Manager strip (`ScreenScopeSurfaces`) are walked
  /// too, each by its frame with the Accessibility provider alone.
  func discoverScreenAsync(
    focusedContext: AppContext,
    maxApps: Int = 6,
    isCurrent: @escaping () -> Bool = { true },
    completion: @escaping ([AssignedHint]) -> Void
  ) {
    let cfg = snapshotConfig()
    let primaryH = ScreenSpace.primaryHeight
    let screenSnapshot = OverlayPanel.currentScreenSnapshot()
    let displayFrames = screenSnapshot.screens.map(\.frame)
    let syntheticOccluders = currentSyntheticOccluders()
    // Screen + per-app contexts resolve on the calling (main) thread —
    // NSScreen and NSRunningApplication are main-affine.
    let screenFrame =
      NSScreen.screens.first { $0.frame.intersects(focusedContext.frontWindowFrame) }?.frame
      ?? NSScreen.main?.frame ?? .zero
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    let entries = (WindowSnapshot.readEntries(options, primaryH: primaryH) ?? [])
      .filter { $0.pid != getpid() }
    var owners: [pid_t: (app: NSRunningApplication, owner: ScreenScopeSurfaces.Owner)] = [:]
    let auxiliary = ScreenScopeSurfaces.auxiliary(entries: entries, screen: screenFrame) { pid in
      if let known = owners[pid] { return known.owner }
      guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
        let bundleIdentifier = app.bundleIdentifier
      else { return nil }
      let owner = ScreenScopeSurfaces.Owner(
        bundleIdentifier: bundleIdentifier, isRegularApp: app.activationPolicy == .regular)
      owners[pid] = (app, owner)
      return owner
    }
    let excludedIndexes = Set(auxiliary.map(\.entryIndex))
    let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
    var orderedPids: [pid_t] = []
    for (idx, entry) in entries.enumerated()
    where !excludedIndexes.contains(idx)
      && entry.occludes
      && WindowSnapshot.isInteractionSurfaceLayer(entry.layer)
      && !(entry.layer == statusLayer && entry.nsBounds.height <= Self.statusStripMaximumHeight)
      && entry.nsBounds.intersects(screenFrame)
      && !orderedPids.contains(entry.pid)
    {
      orderedPids.append(entry.pid)
      if orderedPids.count >= maxApps { break }
    }
    let auxiliaryContexts = auxiliary.compactMap {
      surface -> (surface: ScreenScopeSurfaces.Surface, keepsPID: Bool, context: AppContext)? in
      guard let (app, owner) = owners[surface.pid] else { return nil }
      let winNum = entries[surface.entryIndex].windowNumber
      return (
        surface, ScreenScopeSurfaces.keepsPID(owner),
        AppContext(
          bundleIdentifier: owner.bundleIdentifier, processID: surface.pid, runningApp: app,
          frontWindowFrame: surface.frame, allScreensFrame: focusedContext.allScreensFrame,
          displays: focusedContext.displays,
          walkRoot: .elementsInFrame,
          activeWindowNumber: winNum > 0 ? winNum : nil)
      )
    }
    var contexts: [AppContext] = []
    for pid in orderedPids {
      guard let app = NSRunningApplication(processIdentifier: pid),
        app.activationPolicy == .regular || pid == focusedContext.processID,
        let surfaceIdx = WindowSnapshot.activeInteractionSurfaceIndex(
          entries: entries, pid: pid, excludingIndexes: excludedIndexes)
      else { continue }
      let surfaceEntry = entries[surfaceIdx]
      guard surfaceEntry.nsBounds.intersects(screenFrame) else { continue }
      contexts.append(
        AppContext(
          bundleIdentifier: app.bundleIdentifier ?? "",
          processID: pid,
          runningApp: app,
          frontWindowFrame: surfaceEntry.nsBounds,
          allScreensFrame: focusedContext.allScreensFrame, displays: focusedContext.displays,
          activeWindowNumber: surfaceEntry.windowNumber > 0 ? surfaceEntry.windowNumber : nil))
    }
    guard !contexts.isEmpty || !auxiliaryContexts.isEmpty else {
      completion([])
      return
    }
    let visibleByPid = WindowSnapshot.buildMultiSurfaceVisibleRegions(
      entries: entries, focusedPids: Set(contexts.map(\.processID)),
      excludingIndexes: excludedIndexes,
      displayFrames: displayFrames.isEmpty ? nil : displayFrames,
      syntheticOccluders: syntheticOccluders)
    // One app per `axQueue` turn, with a main-thread currency check between
    // apps: a newer activation's walk runs between them, and a cancelled
    // screen scope stops after the app in progress. `merged` and `walked`
    // are touched only on `axQueue`, one step at a time.
    let walkable = contexts.filter { !(visibleByPid[$0.processID] ?? []).isEmpty }
    var merged: [JumpTarget] = []
    var walked = 0
    SteppedWalk.run(
      count: walkable.count, on: axQueue, isCurrent: isCurrent,
      step: { [weak self] index in
        guard let self else { return }
        self.configureRuntime(for: cfg)
        let baseContext = walkable[index]
        guard let regions = visibleByPid[baseContext.processID] else { return }
        let context = self.clip(
          baseContext, to: baseContext.frontWindowFrame, visibleRegions: regions)
        let plan = self.registry.hintProviderPlan(for: context)
        let providers = plan.uncachedProviders + plan.preparedProviders
        guard !providers.isEmpty || !plan.fallbackProviders.isEmpty else { return }
        let collection = Self.collectFocusedTargets(context: context, providers: providers)
        var finalized = TargetFinalizer.finalizeWithStats(
          collection.targets, visibleRegions: regions)
        let uncachedIDs = Set(plan.uncachedProviders.map(\.identifier))
        let ownedByUncached =
          !finalized.targets.isEmpty
          && finalized.targets.allSatisfy { uncachedIDs.contains($0.providerID) }
        if !ownedByUncached {
          finalized =
            self.applyOCRFallbackIfNeeded(
              reason: "screen_scope",
              providerContext: context,
              visibleRegions: regions,
              cfg: cfg,
              finalized: finalized,
              forceOCR: false
            ).finalized
        }
        merged.append(contentsOf: finalized.targets)
        walked += 1
      },
      done: { [weak self] completed in
        guard completed else {
          FlashLog.debug("[discover] screen_scope superseded apps=\(walked)")
          completion([])
          return
        }
        self?.finishScreenScope(
          merged: merged, walked: walked, contexts: contexts, auxiliaryContexts: auxiliaryContexts,
          entries: entries, screenFrame: screenFrame,
          displayFrames: displayFrames.isEmpty ? nil : displayFrames,
          syntheticOccluders: syntheticOccluders, cfg: cfg, completion: completion)
      })
  }

  /// `f` over an open context menu: the app's open menus are walked by the
  /// Accessibility provider alone and finalized against their own frames,
  /// on `axQueue`. Completes on main, with no hints when no menu is open
  /// any more.
  private func discoverOpenMenus(
    context: AppContext, completion: @escaping ([AssignedHint], Bool) -> Void
  ) {
    let cfg = snapshotConfig()
    let primaryH = ScreenSpace.primaryHeight
    axQueue.async { [weak self] in
      guard let self else { return }
      self.configureRuntime(for: cfg)
      let result: (hints: [AssignedHint], hadVisibleMenus: Bool) = GeckoAccessibility.withTree(
        pid: context.processID, bundleIdentifier: context.bundleIdentifier
      ) { app in
        let menus = AccessibilityProvider.openMenus(
          in: app, recorded: context.menus, screenH: primaryH)
        let frames = menus.map(\.frame)
        let region = self.union(of: frames)
        let providers = self.registry.hintProviderPlan(for: context).activationProviders.filter {
          $0.identifier == Self.accessibilityProviderID
        }
        var out: [AssignedHint] = []
        if !frames.isEmpty, !providers.isEmpty {
          let menuContext = AppContext(
            bundleIdentifier: context.bundleIdentifier, processID: context.processID,
            runningApp: context.runningApp, frontWindowFrame: region,
            allScreensFrame: context.allScreensFrame, displays: context.displays,
            walkRoot: .openMenus,
            menus: menus.map(\.element),
            visibleRegions: frames,
            accessibilityTreeWoken: context.accessibilityTreeWoken)
          let collection = Self.collectFocusedTargets(context: menuContext, providers: providers)
          let finalized = TargetFinalizer.finalizeWithStats(
            collection.targets, visibleRegions: frames)
          out = self.assignTargets(finalized.targets, cfg: cfg, region: region)
        }
        FlashLog.debug("[discover] open_menu menus=\(frames.count) hints=\(out.count)")
        return (out, !frames.isEmpty)
      }
      DispatchQueue.main.async { completion(result.hints, result.hadVisibleMenus) }
    }
  }

  /// The auxiliary surfaces, assignment and completion of a screen-scope
  /// walk whose apps all walked; on `axQueue`.
  private func finishScreenScope(
    merged: [JumpTarget], walked: Int, contexts: [AppContext],
    auxiliaryContexts: [(
      surface: ScreenScopeSurfaces.Surface, keepsPID: Bool, context: AppContext
    )],
    entries: [WindowSnapshot.Entry], screenFrame: CGRect,
    displayFrames: [CGRect]?,
    syntheticOccluders: [CGRect],
    cfg: Config,
    completion: @escaping ([AssignedHint]) -> Void
  ) {
    axQueue.async { [weak self] in
      guard let self else { return }
      self.configureRuntime(for: cfg)
      var merged = merged
      var auxiliaryTargets = 0
      for (ordinal, entry) in auxiliaryContexts.enumerated() {
        let regions = WindowSnapshot.visibleRegions(
          ofEntryAt: entry.surface.entryIndex, in: entries,
          displayFrames: displayFrames, syntheticOccluders: syntheticOccluders)
        guard !regions.isEmpty else { continue }
        // Only the generic walk knows how to start from a frame; plugin
        // providers describe their app's own windows.
        let context = self.clip(
          entry.context, to: entry.context.frontWindowFrame, visibleRegions: regions)
        let plan = self.registry.hintProviderPlan(for: context)
        let providers = (plan.uncachedProviders + plan.preparedProviders).filter {
          $0.identifier == Self.accessibilityProviderID
        }
        guard !providers.isEmpty else { continue }
        let collection = Self.collectFocusedTargets(context: context, providers: providers)
        let finalized = TargetFinalizer.finalizeWithStats(
          collection.targets, visibleRegions: regions)
        merged.append(
          contentsOf: finalized.targets.map {
            ScreenScopeSurfaces.retarget(
              $0, surface: entry.surface, ordinal: ordinal, keepsPID: entry.keepsPID)
          })
        auxiliaryTargets += finalized.targets.count
      }
      let hints = self.assignTargets(merged, cfg: cfg, region: screenFrame)
      FlashLog.debug(
        "[discover] screen_scope complete",
        fields: [
          "apps": "\(walked)",
          "candidate_apps": "\(contexts.count)",
          "auxiliary_surfaces": auxiliaryContexts.map { $0.surface.kind.rawValue }
            .joined(separator: ","),
          "auxiliary_targets": "\(auxiliaryTargets)",
          "targets": "\(merged.count)",
          "hints": "\(hints.count)",
        ])
      DispatchQueue.main.async { completion(hints) }
    }
  }

  /// `AccessibilityProvider.identifier`, the provider that walks a surface
  /// from its frame.
  static let accessibilityProviderID = "accessibility"

  private struct DiscoveryResult {
    let targets: [JumpTarget]
    let hints: [AssignedHint]
    let allowsFallback: Bool
    /// Targets the walk found before any activation filter, which is what a
    /// degenerate walk is judged by.
    var collectedTargets: Int = 0
    /// The focused window had no visible region, so nothing was walked.
    var occluded = false
    /// What covered the window as it was walked; see `PreparedModel`.
    var occlusion: WindowSnapshot.OcclusionSignature? = nil
  }

  struct DiscoveryFrame {
    let providerContext: AppContext
    let visibleRegions: [CGRect]
    let occlusion: WindowSnapshot.OcclusionSignature?
  }

  func buildPreparedModel(
    context: AppContext,
    providers: [FlashSource],
    cfg: Config,
    primaryH: CGFloat,
    dirtyToken: UInt64,
    churnToken: UInt64 = 0,
    configRevision: UInt64,
    windowEntries: [WindowSnapshot.Entry]? = nil,
    frontmostPID: pid_t? = nil,
    syntheticOccluders: [CGRect]? = nil,
    extraIgnoringPids: Set<pid_t> = []
  ) -> PreparedModel {
    let result = runAndAssign(
      reason: "prepared_model",
      context: context,
      cfg: cfg,
      primaryH: primaryH,
      windowEntries: windowEntries,
      frontmostPID: frontmostPID,
      syntheticOccluders: syntheticOccluders,
      extraIgnoringPids: extraIgnoringPids,
      providers: providers)
    return PreparedModel(
      pid: context.processID,
      targets: result.targets,
      hints: result.hints,
      computedAt: DispatchTime.now(),
      dirtyToken: dirtyToken,
      churnToken: churnToken,
      configRevision: configRevision,
      fingerprint: Self.targetsFingerprint(result.targets),
      freshnessMs: Self.modelFreshnessMs,
      occluded: result.occluded,
      occlusion: result.occlusion)
  }

  static func targetsFingerprint(_ targets: [JumpTarget]) -> Int {
    var hasher = Hasher()
    hasher.combine(targets.count)
    for target in targets {
      hasher.combine(Int(target.frame.minX.rounded()))
      hasher.combine(Int(target.frame.minY.rounded()))
      hasher.combine(Int(target.frame.width.rounded()))
      hasher.combine(Int(target.frame.height.rounded()))
      hasher.combine(target.role ?? "")
    }
    return hasher.finalize()
  }

  private func runActivationDiscovery(
    context: AppContext,
    windowEntries: [WindowSnapshot.Entry]? = nil,
    extraIgnoringPids: Set<pid_t> = [],
    providers: [FlashSource],
    targetFilter: ((JumpTarget) -> Bool)? = nil,
    allowOCRFallback: Bool = false,
    forceOCR: Bool = false,
    completion: @escaping (DiscoveryResult) -> Void
  ) {
    let cfg = snapshotConfig()
    let primaryH = ScreenSpace.primaryHeight
    let frontmostPID =
      windowEntries != nil ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
    let syntheticOccluders = currentSyntheticOccluders()
    // Called on `axQueue` alone; it hands the result to main.
    nonisolated(unsafe) let deliver: (DiscoveryResult) -> Void = { result in
      DispatchQueue.main.async {
        completion(result)
      }
    }
    axQueue.async { [weak self] in
      guard let self else { return }
      self.runAndAssign(
        reason: "activation",
        context: context,
        cfg: cfg,
        primaryH: primaryH,
        windowEntries: windowEntries,
        frontmostPID: frontmostPID,
        syntheticOccluders: syntheticOccluders,
        extraIgnoringPids: extraIgnoringPids,
        providers: providers,
        targetFilter: targetFilter,
        allowOCRFallback: allowOCRFallback,
        forceOCR: forceOCR,
        completion: deliver)
    }
  }

  /// What a discovery knows before it asks its providers: when it started
  /// and the frame they are asked about.
  private struct DiscoveryStart {
    let startedAt: DispatchTime
    let frameStartedAt: DispatchTime
    let frameEndedAt: DispatchTime
    let frame: DiscoveryFrame
  }

  /// Runs on `axQueue`; `primaryH` is read on main beforehand because
  /// `NSScreen` is main-affine. Every provider is asked in turn on this
  /// queue, a plugin included: the form for a walk that has to return its
  /// result (a prepared model).
  private func runAndAssign(
    reason: String,
    context: AppContext,
    cfg: Config,
    primaryH: CGFloat,
    windowEntries: [WindowSnapshot.Entry]? = nil,
    frontmostPID: pid_t? = nil,
    syntheticOccluders: [CGRect]? = nil,
    extraIgnoringPids: Set<pid_t> = [],
    providers: [FlashSource],
    targetFilter: ((JumpTarget) -> Bool)? = nil,
    allowOCRFallback: Bool = false,
    forceOCR: Bool = false
  ) -> DiscoveryResult {
    GeckoAccessibility.withTree(
      pid: context.processID, bundleIdentifier: context.bundleIdentifier
    ) { app in
      if context.cancellationToken?.isCancelled == true {
        return DiscoveryResult(targets: [], hints: [], allowsFallback: false)
      }
      let start = beginDiscovery(
        context: context, cfg: cfg, primaryH: primaryH, windowEntries: windowEntries,
        frontmostPID: frontmostPID, syntheticOccluders: syntheticOccluders,
        extraIgnoringPids: extraIgnoringPids, app: app)
      if context.cancellationToken?.isCancelled == true {
        return DiscoveryResult(targets: [], hints: [], allowsFallback: false)
      }
      guard !start.frame.visibleRegions.isEmpty else {
        return occludedDiscovery(
          reason: reason, context: context, providers: providers,
          targetFilterApplied: targetFilter != nil, start: start)
      }
      let collectStartedAt = DispatchTime.now()
      let collection = Self.collectFocusedTargets(
        context: start.frame.providerContext,
        providers: providers)
      if context.cancellationToken?.isCancelled == true {
        return DiscoveryResult(targets: [], hints: [], allowsFallback: false)
      }
      return finishDiscovery(
        reason: reason, context: context, cfg: cfg, targetFilter: targetFilter,
        allowOCRFallback: allowOCRFallback, forceOCR: forceOCR, start: start,
        collectStartedAt: collectStartedAt, collection: collection)
    }
  }

  /// The same discovery for an activation, started on `axQueue` and
  /// completed there. A provider that answers later (`DeferredHintProvider`)
  /// is asked without holding the queue, so other walks run while it
  /// answers; the frame is the one read before it was asked, as when the
  /// queue waited.
  private func runAndAssign(
    reason: String,
    context: AppContext,
    cfg: Config,
    primaryH: CGFloat,
    windowEntries: [WindowSnapshot.Entry]? = nil,
    frontmostPID: pid_t? = nil,
    syntheticOccluders: [CGRect]? = nil,
    extraIgnoringPids: Set<pid_t> = [],
    providers: [FlashSource],
    targetFilter: ((JumpTarget) -> Bool)? = nil,
    allowOCRFallback: Bool = false,
    forceOCR: Bool = false,
    completion: @escaping (DiscoveryResult) -> Void
  ) {
    if !providers.contains(where: { $0 is DeferredHintProvider }) {
      completion(
        runAndAssign(
          reason: reason, context: context, cfg: cfg, primaryH: primaryH,
          windowEntries: windowEntries, frontmostPID: frontmostPID,
          syntheticOccluders: syntheticOccluders, extraIgnoringPids: extraIgnoringPids,
          providers: providers, targetFilter: targetFilter,
          allowOCRFallback: allowOCRFallback, forceOCR: forceOCR))
      return
    }
    let start = beginDiscovery(
      context: context, cfg: cfg, primaryH: primaryH, windowEntries: windowEntries,
      frontmostPID: frontmostPID, syntheticOccluders: syntheticOccluders,
      extraIgnoringPids: extraIgnoringPids)
    guard !start.frame.visibleRegions.isEmpty else {
      completion(
        occludedDiscovery(
          reason: reason, context: context, providers: providers,
          targetFilterApplied: targetFilter != nil, start: start))
      return
    }
    let collectStartedAt = DispatchTime.now()
    Self.collectFocusedTargets(
      context: start.frame.providerContext, providers: providers, on: axQueue
    ) { [weak self] collection in
      guard let self else { return }
      // Another walk may have run on the queue since the providers were asked.
      self.configureRuntime(for: cfg)
      completion(
        self.finishDiscovery(
          reason: reason, context: context, cfg: cfg, targetFilter: targetFilter,
          allowOCRFallback: allowOCRFallback, forceOCR: forceOCR, start: start,
          collectStartedAt: collectStartedAt, collection: collection))
    }
  }

  private func beginDiscovery(
    context: AppContext, cfg: Config, primaryH: CGFloat,
    windowEntries: [WindowSnapshot.Entry]? = nil, frontmostPID: pid_t? = nil,
    syntheticOccluders: [CGRect]? = nil,
    extraIgnoringPids: Set<pid_t> = [],
    app: AXUIElement? = nil
  )
    -> DiscoveryStart
  {
    let startedAt = DispatchTime.now()
    configureRuntime(for: cfg)
    let frameStartedAt = DispatchTime.now()
    let frame = resolveDiscoveryFrame(
      for: context, primaryH: primaryH, windowEntries: windowEntries, frontmostPID: frontmostPID,
      syntheticOccluders: syntheticOccluders, extraIgnoringPids: extraIgnoringPids, app: app)
    return DiscoveryStart(
      startedAt: startedAt, frameStartedAt: frameStartedAt, frameEndedAt: DispatchTime.now(),
      frame: frame)
  }

  /// The result of a discovery whose window shows nothing: no provider is
  /// asked.
  private func occludedDiscovery(
    reason: String, context: AppContext, providers: [FlashSource], targetFilterApplied: Bool,
    start: DiscoveryStart
  ) -> DiscoveryResult {
    logDiscoveryPipeline(
      reason: reason,
      context: context,
      providers: providers,
      visibleRegionCount: 0,
      targetFilterApplied: targetFilterApplied,
      rawCount: 0,
      visibleCount: 0,
      dedupedCount: 0,
      targetCount: 0,
      hintCount: 0,
      startedAt: start.startedAt,
      frameStartedAt: start.frameStartedAt,
      frameEndedAt: start.frameEndedAt,
      collectStartedAt: start.frameEndedAt,
      collectEndedAt: start.frameEndedAt,
      finalizeStartedAt: start.frameEndedAt,
      finalizeEndedAt: start.frameEndedAt,
      assignStartedAt: start.frameEndedAt,
      assignEndedAt: start.frameEndedAt)
    return DiscoveryResult(targets: [], hints: [], allowsFallback: false, occluded: true)
  }

  /// Finalize, filter and label what the providers answered; on `axQueue`.
  private func finishDiscovery(
    reason: String, context: AppContext, cfg: Config,
    targetFilter: ((JumpTarget) -> Bool)?,
    allowOCRFallback: Bool,
    forceOCR: Bool,
    start: DiscoveryStart,
    collectStartedAt: DispatchTime, collection: FocusedTargetCollection
  ) -> DiscoveryResult {
    let frame = start.frame
    let collectEndedAt = DispatchTime.now()
    let finalizeStartedAt = DispatchTime.now()
    var finalized = TargetFinalizer.finalizeWithStats(
      collection.targets,
      visibleRegions: frame.visibleRegions)
    var attemptedProviders = collection.attemptedProviders
    if allowOCRFallback {
      let augmented = applyOCRFallbackIfNeeded(
        reason: reason,
        providerContext: frame.providerContext,
        visibleRegions: frame.visibleRegions,
        cfg: cfg,
        finalized: finalized,
        forceOCR: forceOCR)
      finalized = augmented.finalized
      if let ocrSource = augmented.ocrSource {
        attemptedProviders.append(ocrSource)
      }
    }
    let finalizeEndedAt = DispatchTime.now()
    let targets = targetFilter.map { finalized.targets.filter($0) } ?? finalized.targets
    let assignStartedAt = DispatchTime.now()
    let hints = assignTargets(
      targets, cfg: cfg, region: frame.providerContext.frontWindowFrame)
    let assignEndedAt = DispatchTime.now()
    logDiscoveryPipeline(
      reason: reason,
      context: context,
      providers: attemptedProviders,
      visibleRegionCount: frame.visibleRegions.count,
      targetFilterApplied: targetFilter != nil,
      rawCount: finalized.rawCount,
      visibleCount: finalized.visibleCount,
      dedupedCount: finalized.dedupedCount,
      targetCount: targets.count,
      hintCount: hints.count,
      startedAt: start.startedAt,
      frameStartedAt: start.frameStartedAt,
      frameEndedAt: start.frameEndedAt,
      collectStartedAt: collectStartedAt,
      collectEndedAt: collectEndedAt,
      finalizeStartedAt: finalizeStartedAt,
      finalizeEndedAt: finalizeEndedAt,
      assignStartedAt: assignStartedAt,
      assignEndedAt: assignEndedAt)
    return DiscoveryResult(
      targets: targets,
      hints: hints,
      allowsFallback: collection.allowsFallback,
      collectedTargets: finalized.targets.count,
      occlusion: frame.occlusion)
  }

  // MARK: Activation-only OCR fallback

  /// Returns true when a prepared AX model contains only chrome / low-coverage
  /// targets on a window eligible for activation-time OCR fallback, so
  /// activation does not short-circuit to chrome-only hints.
  func shouldDeferPreparedModelToOCRFallback(
    context: AppContext,
    model: PreparedModel,
    cfg: Config
  ) -> Bool {
    guard cfg.hints.ocrFallback else { return false }
    guard let ocrContext = enrichedOCRContext(for: context, occlusion: model.occlusion),
      let visibleRegions = ocrContext.visibleRegions, !visibleRegions.isEmpty,
      let ocrSource = activeOCRFallbackSource(for: ocrContext, forceOCR: false)
    else {
      return false
    }
    return OCRFallbackPolicy.shouldTriggerFallback(
      context: ocrContext,
      existingTargets: model.targets,
      visibleRegions: visibleRegions,
      secureInputActive: ocrSource.secureInputCheck(),
      enabled: cfg.hints.ocrFallback && ocrSource.isEnabled,
      hasPermission: ocrSource.hasScreenRecordingPermission)
  }

  private func enrichedOCRContext(
    for context: AppContext,
    occlusion: WindowSnapshot.OcclusionSignature?
  ) -> AppContext? {
    let windowFrame = occlusion?.frame ?? context.frontWindowFrame
    let windowNumber = occlusion?.windowNumber ?? context.activeWindowNumber
    let regions: [CGRect]
    if let fragments = occlusion?.fragments, !fragments.isEmpty {
      regions = fragments
    } else if let contextRegions = context.visibleRegions, !contextRegions.isEmpty {
      regions = contextRegions
    } else if !windowFrame.isNull, !windowFrame.isEmpty {
      regions = [windowFrame]
    } else {
      return nil
    }
    return clip(
      context,
      to: windowFrame,
      activeWindowNumber: windowNumber,
      visibleRegions: regions)
  }

  private func activeOCRFallbackSource(
    for context: AppContext,
    forceOCR: Bool
  ) -> OCRHintSource? {
    if forceOCR {
      return registry.ocrSource
    }
    return registry.hintProviderPlan(for: context).fallbackProviders
      .compactMap { $0 as? OCRHintSource }
      .first
  }

  private func supplementPreparedModelWithOCR(
    context: AppContext,
    model: PreparedModel,
    cfg: Config,
    targetFilter: ((JumpTarget) -> Bool)?,
    completion: @escaping ([AssignedHint], Int) -> Void
  ) {
    guard let ocrContext = enrichedOCRContext(for: context, occlusion: model.occlusion),
      let visibleRegions = ocrContext.visibleRegions
    else {
      let baseTargets = targetFilter.map { model.targets.filter($0) } ?? model.targets
      let hints =
        targetFilter != nil
        ? assignTargets(baseTargets, cfg: cfg, region: context.frontWindowFrame) : model.hints
      completion(hints, model.targets.count)
      return
    }
    axQueue.async { [weak self] in
      guard let self else { return }
      self.configureRuntime(for: cfg)
      let baseFinalized = TargetFinalizerResult(
        targets: model.targets,
        rawCount: model.targets.count,
        visibleCount: model.targets.count,
        dedupedCount: model.targets.count)
      let augmented = self.applyOCRFallbackIfNeeded(
        reason: "activation",
        providerContext: ocrContext,
        visibleRegions: visibleRegions,
        cfg: cfg,
        finalized: baseFinalized,
        forceOCR: false)
      let targets =
        targetFilter.map { augmented.finalized.targets.filter($0) } ?? augmented.finalized.targets
      let hints = self.assignTargets(targets, cfg: cfg, region: ocrContext.frontWindowFrame)
      DispatchQueue.main.async {
        completion(hints, augmented.finalized.targets.count)
      }
    }
  }

  private func applyOCRFallbackIfNeeded(
    reason: String,
    providerContext: AppContext,
    visibleRegions: [CGRect],
    cfg: Config,
    finalized: TargetFinalizerResult,
    forceOCR: Bool
  ) -> (finalized: TargetFinalizerResult, ocrSource: OCRHintSource?) {
    // Hard invariant: OCR never runs during background prepared/preload walks.
    guard reason == "activation" || reason == "screen_scope" else {
      return (finalized, nil)
    }
    guard !visibleRegions.isEmpty else {
      return (finalized, nil)
    }
    guard let ocrSource = activeOCRFallbackSource(for: providerContext, forceOCR: forceOCR)
    else {
      return (finalized, nil)
    }
    if !forceOCR {
      guard
        OCRFallbackPolicy.shouldTriggerFallback(
          context: providerContext,
          existingTargets: finalized.targets,
          visibleRegions: visibleRegions,
          secureInputActive: ocrSource.secureInputCheck(),
          enabled: cfg.hints.ocrFallback && ocrSource.isEnabled,
          hasPermission: ocrSource.hasScreenRecordingPermission)
      else {
        return (finalized, nil)
      }
    }
    let ocrTargets: [JumpTarget]
    do {
      ocrTargets = try ocrSource.recognizeTargets(
        context: providerContext,
        existingTargets: finalized.targets,
        visibleRegions: visibleRegions,
        force: forceOCR)
    } catch {
      FlashLog.warn(
        "[discover] provider=\(ocrSource.identifier) failed: \(error)",
        fields: ["provider": ocrSource.identifier, "error": String(describing: error)])
      return (finalized, ocrSource)
    }
    guard !ocrTargets.isEmpty else {
      return (finalized, ocrSource)
    }
    let existingCandidates = finalized.targets.enumerated().map { ordinal, target in
      TargetCandidate(target: target, priority: 10, providerOrder: 0, ordinal: ordinal)
    }
    let ocrPriority = ocrSource.priority(in: providerContext)
    let ocrCandidates = ocrTargets.enumerated().map { ordinal, target in
      TargetCandidate(
        target: target, priority: ocrPriority, providerOrder: 1, ordinal: ordinal)
    }
    let merged = TargetFinalizer.finalizeWithStats(
      existingCandidates + ocrCandidates,
      visibleRegions: visibleRegions)
    return (merged, ocrSource)
  }

  private func logDiscoveryPipeline(
    reason: String,
    context: AppContext,
    providers: [FlashSource],
    visibleRegionCount: Int,
    targetFilterApplied: Bool,
    rawCount: Int,
    visibleCount: Int,
    dedupedCount: Int,
    targetCount: Int,
    hintCount: Int,
    startedAt: DispatchTime,
    frameStartedAt: DispatchTime,
    frameEndedAt: DispatchTime,
    collectStartedAt: DispatchTime,
    collectEndedAt: DispatchTime,
    finalizeStartedAt: DispatchTime,
    finalizeEndedAt: DispatchTime,
    assignStartedAt: DispatchTime,
    assignEndedAt: DispatchTime
  ) {
    guard FlashLog.wouldEmit(.debug) else { return }
    FlashLog.debug(
      "[discover] pipeline",
      fields: [
        "reason": reason,
        "pid": "\(context.processID)",
        "bundle": context.bundleIdentifier,
        "providers": providers.map(\.identifier).joined(separator: ","),
        "visible_regions": "\(visibleRegionCount)",
        "target_filter": "\(targetFilterApplied)",
        "raw_targets": "\(rawCount)",
        "visible_targets": "\(visibleCount)",
        "deduped_targets": "\(dedupedCount)",
        "targets": "\(targetCount)",
        "hints": "\(hintCount)",
        "elapsed_ms": Self.elapsedMilliseconds(since: startedAt),
        "frame_ms": Self.elapsedMilliseconds(from: frameStartedAt, to: frameEndedAt),
        "collect_ms": Self.elapsedMilliseconds(from: collectStartedAt, to: collectEndedAt),
        "finalize_ms": Self.elapsedMilliseconds(from: finalizeStartedAt, to: finalizeEndedAt),
        "assign_ms": Self.elapsedMilliseconds(from: assignStartedAt, to: assignEndedAt),
      ])
  }

  /// `region` is the window or screen the targets were found in, which
  /// `[hints] label_order` measures against.
  private func assignTargets(
    _ targets: [JumpTarget],
    cfg: Config,
    region: CGRect?
  ) -> [AssignedHint] {
    return HintAssigner.assign(
      targets: targets,
      alphabet: HintAlphabet(cfg.resolvedAlphabet),
      minLength: cfg.hints.minLength,
      order: cfg.hints.labelOrder,
      region: region
    )
  }

  /// The window rectangle hint providers measure, shared by `f` / `cf`
  /// and by EasyMotion so a terminal cell lands on the same point for each.
  func providerFrame(for context: AppContext, primaryH: CGFloat) -> CGRect {
    resolveDiscoveryFrame(for: context, primaryH: primaryH).providerContext.frontWindowFrame
  }

  /// The focused app's text grid for a letter search, from the plugins `f`
  /// would ask for its hints, in that order (tmux for a terminal). Selection
  /// reads the registry only and the requests never block the caller:
  /// `completion` runs once, at once when no provider is running, else on
  /// the deciding plugin's queue.
  func requestTextGrid(
    for context: AppContext, completion: @escaping (PluginTextGrid?) -> Void
  ) {
    let providers = registry.hintProviderPlan(for: context).activationProviders
      .compactMap { $0 as? PluginFlashSource }
    TerminalTextGrid.firstGrid(
      from: providers[...],
      request: { provider, reply in provider.textGrid(in: context, completion: reply) },
      completion: completion)
  }

  func resolveDiscoveryFrame(
    for context: AppContext,
    primaryH: CGFloat,
    windowEntries: [WindowSnapshot.Entry]? = nil,
    frontmostPID: pid_t? = nil,
    syntheticOccluders: [CGRect]? = nil,
    extraIgnoringPids: Set<pid_t> = [],
    app: AXUIElement? = nil
  ) -> DiscoveryFrame {
    if context.processID == getpid() {
      let frame = context.frontWindowFrame
      return DiscoveryFrame(
        providerContext: context,
        visibleRegions: frame.isNull ? [] : [frame],
        occlusion: nil)
    }
    // Scope to the window the walk covers, not merely the app's frontmost one.
    // A frame-scoped walk (a system dialog, a Picture in Picture player)
    // already named its window. The process's focused window is a different
    // surface, and swapping to it would hint the app behind the dialog.
    // The resolved window element and `AXWindowNumber` ride along so the walk
    // starts at that element and `WindowSnapshot` matches its exact CGWindowID.
    let walked: CGRect?
    var walkedWindow: AXUIElement?
    let walkedWindowNumber: CGWindowID?
    switch context.walkRoot {
    case .elementsInFrame, .openMenus:
      walked = context.frontWindowFrame.isNull ? nil : context.frontWindowFrame
      walkedWindowNumber = context.activeWindowNumber
    case .focusedWindow:
      let window: AccessibilityProvider.WalkedWindow?
      if let app {
        window = AccessibilityProvider.walkedWindow(in: app, screenH: primaryH)
      } else {
        window = AccessibilityProvider.walkedWindow(
          pid: context.processID, bundleIdentifier: context.bundleIdentifier, screenH: primaryH)
      }
      walked = window?.frame
      walkedWindow = window?.element
      walkedWindowNumber = window?.windowNumber ?? context.activeWindowNumber
    }
    let displayFrames = context.displays.isEmpty ? nil : context.displays.map(\.frame)
    let occluders = syntheticOccluders ?? currentSyntheticOccluders()
    let ignoringPids = extraIgnoringPids.union([getpid()])
    let allowLag = allowFrontmostLayerLag(for: context.processID)
    let snapshot: WindowSnapshot
    if let windowEntries {
      snapshot = WindowSnapshot.build(
        entries: windowEntries,
        focusedPid: context.processID,
        frontmostPID: frontmostPID,
        ignoringPids: ignoringPids,
        walkedWindowFrame: walked,
        walkedWindowNumber: walkedWindowNumber,
        displayFrames: displayFrames,
        syntheticOccluders: occluders,
        allowFrontmostLayerLag: allowLag)
    } else {
      snapshot = WindowSnapshot.build(
        primaryH: primaryH,
        onlyComputingVisibleRegionsFor: context.processID,
        ignoringPids: ignoringPids,
        walkedWindowFrame: walked,
        walkedWindowNumber: walkedWindowNumber,
        displayFrames: displayFrames,
        syntheticOccluders: occluders,
        allowFrontmostLayerLag: allowLag)
    }
    let visible = Self.discoveryVisibleRegions(
      of: context.processID, in: snapshot, whenWindowListUnavailable: context.frontWindowFrame)
    let providerFrame = snapshot.activeWindowFrame ?? union(of: visible)
    return DiscoveryFrame(
      providerContext: clip(
        context,
        to: providerFrame,
        walkedWindow: walkedWindow,
        activeWindowNumber: snapshot.activeWindowNumber ?? walkedWindowNumber,
        visibleRegions: visible),
      visibleRegions: visible,
      occlusion: WindowSnapshot.OcclusionSignature(snapshot: snapshot, pid: context.processID))
  }

  /// The part of `pid`'s active window the walk may hint. Empty when it is
  /// fully covered or not on screen: the walk is then `occluded`.
  static func discoveryVisibleRegions(
    of pid: pid_t, in snapshot: WindowSnapshot, whenWindowListUnavailable fallback: CGRect
  ) -> [CGRect] {
    if let regions = snapshot.visibleRegions[pid] { return regions }
    // CGWindowList can fail transiently. Fall back to the activation-time
    // screen union so the user still gets hints instead of a silent empty
    // overlay; normal runs use the precise active-window visible regions.
    return snapshot.entries.isEmpty ? [fallback] : []
  }

  struct FocusedTargetCollection {
    let targets: [TargetCandidate]
    let attemptedProviders: [FlashSource]
    let allowsFallback: Bool
  }

  /// Run an exclusive provider chain. Results never merge: the first provider
  /// returning any targets owns the context. Only an explicit empty-result
  /// fallback advances to the next provider. Every provider is asked on the
  /// calling queue, which waits for each answer.
  static func collectFocusedTargets(
    context focused: AppContext,
    providers: [FlashSource]
  ) -> FocusedTargetCollection {
    var attempted: [FlashSource] = []
    for (order, provider) in providers.enumerated() {
      attempted.append(provider)
      if let collection = chainResult(
        of: discoverLogged(provider, in: focused), from: provider, order: order,
        attempted: attempted, context: focused)
      {
        return collection
      }
    }
    return exhaustedChain(attempted)
  }

  /// The same chain, with the same result, for a caller that does not wait:
  /// a `DeferredHintProvider` is asked and `queue` released until it
  /// answers; every other provider is asked on `queue`. Call it on `queue`;
  /// `completion` runs once, on `queue`.
  static func collectFocusedTargets(
    context focused: AppContext,
    providers: [FlashSource],
    on queue: DispatchQueue,
    completion: @escaping (FocusedTargetCollection) -> Void
  ) {
    collectFocusedTargets(
      context: focused, providers: providers, from: 0, attempted: [], on: queue,
      completion: completion)
  }

  private static func collectFocusedTargets(
    context focused: AppContext,
    providers: [FlashSource],
    from order: Int,
    attempted: [FlashSource],
    on queue: DispatchQueue,
    completion: @escaping (FocusedTargetCollection) -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(queue))
    guard order < providers.count else {
      completion(exhaustedChain(attempted))
      return
    }
    let provider = providers[order]
    let attempted = attempted + [provider]
    let settle: ([JumpTarget]) -> Void = { results in
      if let collection = chainResult(
        of: results, from: provider, order: order, attempted: attempted, context: focused)
      {
        completion(collection)
      } else {
        collectFocusedTargets(
          context: focused, providers: providers, from: order + 1, attempted: attempted,
          on: queue, completion: completion)
      }
    }
    if let deferred = provider as? DeferredHintProvider {
      // The answer arrives on the provider's queue and is settled on `queue`
      // alone: the hop is what confines it.
      nonisolated(unsafe) let settle = settle
      deferred.discover(in: focused) { results in queue.async { settle(results) } }
    } else {
      settle(discoverLogged(provider, in: focused))
    }
  }

  private static func discoverLogged(_ provider: FlashSource, in focused: AppContext)
    -> [JumpTarget]
  {
    do {
      return try provider.discover(in: focused)
    } catch {
      // Rule 8 keeps the UI silent on no-targets, but a throwing provider
      // is the one breadcrumb that explains "pressed f, nothing happened"
      // — log it instead of swallowing.
      FlashLog.warn(
        "[discover] provider=\(provider.identifier) failed: \(error)",
        fields: ["provider": provider.identifier, "error": String(describing: error)])
      return []
    }
  }

  /// What one provider's answer decides: the collection when it ends the
  /// chain, nil when the next provider is asked.
  private static func chainResult(
    of results: [JumpTarget], from provider: FlashSource, order: Int,
    attempted: [FlashSource], context focused: AppContext
  ) -> FocusedTargetCollection? {
    if !results.isEmpty {
      let priority = provider.priority(in: focused)
      let targets = results.enumerated().map { ordinal, target in
        TargetCandidate(
          target: target,
          priority: priority,
          providerOrder: order,
          ordinal: ordinal)
      }
      return FocusedTargetCollection(
        targets: targets,
        attemptedProviders: attempted,
        allowsFallback: false)
    }
    if !provider.fallsBackOnEmptyDiscovery {
      return FocusedTargetCollection(
        targets: [],
        attemptedProviders: attempted,
        allowsFallback: false)
    }
    return nil
  }

  /// Every provider declined with an explicit empty result.
  private static func exhaustedChain(_ attempted: [FlashSource]) -> FocusedTargetCollection {
    FocusedTargetCollection(
      targets: [],
      attemptedProviders: attempted,
      allowsFallback: attempted.last?.fallsBackOnEmptyDiscovery == true)
  }

  private static func elapsedMilliseconds(since start: DispatchTime) -> String {
    elapsedMilliseconds(from: start, to: DispatchTime.now())
  }

  private static func elapsedMilliseconds(from start: DispatchTime, to end: DispatchTime) -> String
  {
    let nanos = end.uptimeNanoseconds - start.uptimeNanoseconds
    return String(format: "%.2f", Double(nanos) / 1_000_000)
  }
}

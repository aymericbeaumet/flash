import AppKit
import CoreGraphics
import FlashCore
import XCTest

@testable import flash

final class PreparedModelStoreTests: XCTestCase {
  func testLookupRequiresMatchingTokenRevisionAndFreshness() {
    let now = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    var store = PreparedModelStore()
    store.store(
      model(
        pid: 42,
        token: 7,
        revision: 3,
        computedAt: now,
        targets: [target(id: "one")]))

    XCTAssertNotNil(
      store.lookup(
        pid: 42,
        dirtyToken: 7,
        configRevision: 3,
        now: now,
        occlusion: Self.walkedOcclusion))
    XCTAssertNil(
      store.lookup(
        pid: 42,
        dirtyToken: 8,
        configRevision: 3,
        now: now,
        occlusion: Self.walkedOcclusion))
    XCTAssertNil(
      store.lookup(
        pid: 42,
        dirtyToken: 7,
        configRevision: 4,
        now: now,
        occlusion: Self.walkedOcclusion))
    XCTAssertNil(
      store.lookup(
        pid: 42,
        dirtyToken: 7,
        configRevision: 3,
        now: DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 1_600_000_000),
        occlusion: Self.walkedOcclusion))
  }

  /// A model is served only under the cover its walk saw. Another app's
  /// window moving over or off the window since is a miss, and a model whose
  /// walk had no window list is never served.
  func testLookupRequiresTheWalksVisibleRegion() {
    let now = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    var store = PreparedModelStore()
    store.store(model(pid: 42, token: 7, revision: 3, computedAt: now, targets: [target(id: "a")]))
    XCTAssertNotNil(
      store.lookup(
        pid: 42, dirtyToken: 7, configRevision: 3, now: now, occlusion: Self.walkedOcclusion))
    let covered = WindowSnapshot.OcclusionSignature(
      frame: CGRect(x: 0, y: 0, width: 100, height: 100),
      fragments: [CGRect(x: 0, y: 0, width: 100, height: 50)])
    XCTAssertNil(
      store.lookup(pid: 42, dirtyToken: 7, configRevision: 3, now: now, occlusion: covered),
      "a window partly covered since the walk is walked again")
    XCTAssertNil(
      store.lookup(pid: 42, dirtyToken: 7, configRevision: 3, now: now, occlusion: nil),
      "no window list now is a miss")
    store.store(
      model(
        pid: 42, token: 7, revision: 3, computedAt: now, targets: [target(id: "a")],
        occlusion: nil))
    XCTAssertNil(
      store.lookup(
        pid: 42, dirtyToken: 7, configRevision: 3, now: now, occlusion: Self.walkedOcclusion),
      "a walk that had no window list is never served")
  }

  func testLookupHonoursTheModelsOwnFreshnessCeiling() {
    let now = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    var store = PreparedModelStore()
    var extended = model(pid: 42, token: 7, revision: 3, computedAt: now, targets: [])
    extended.freshnessMs = 6_000
    store.store(extended)
    let later = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 5_000_000_000)
    XCTAssertNotNil(
      store.lookup(
        pid: 42, dirtyToken: 7, configRevision: 3, now: later,
        occlusion: Self.walkedOcclusion))
    let tooLate = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 6_100_000_000)
    XCTAssertNil(
      store.lookup(
        pid: 42, dirtyToken: 7, configRevision: 3, now: tooLate,
        occlusion: Self.walkedOcclusion))
  }

  /// Only a maintenance walk that reproduces the model unchanged — same
  /// dirty token, configuration revision and target digest — counts as a
  /// static app; the interval it grows is `nextModelIntervalMs`'s.
  func testFreshnessDoublesOnlyForUnchangedMaintenanceWalks() {
    let now = DispatchTime(uptimeNanoseconds: 1_000)
    let previous = model(
      pid: 42, token: 7, revision: 3, computedAt: now, targets: [target(id: "one")])
    let same = model(pid: 42, token: 7, revision: 3, computedAt: now, targets: [target(id: "one")])
    XCTAssertTrue(AppMonitor.modelReproducedUnchanged(previous: previous, built: same))
    let moved = model(
      pid: 42, token: 7, revision: 3, computedAt: now,
      targets: [target(id: "one", frame: CGRect(x: 5, y: 5, width: 10, height: 10))])
    XCTAssertFalse(AppMonitor.modelReproducedUnchanged(previous: previous, built: moved))
    XCTAssertFalse(
      AppMonitor.modelReproducedUnchanged(
        previous: previous,
        built: model(pid: 42, token: 8, revision: 3, computedAt: now, targets: [target(id: "one")])
      ))
    XCTAssertFalse(AppMonitor.modelReproducedUnchanged(previous: nil, built: same))

    let floor = AppMonitor.modelFreshnessMs
    XCTAssertEqual(
      AppMonitor.nextModelIntervalMs(
        current: floor, elapsedMs: 10, unchanged: true, degenerate: false),
      floor * 2)
    XCTAssertEqual(
      AppMonitor.nextModelIntervalMs(
        current: AppMonitor.modelFreshnessMaxMs, elapsedMs: 10, unchanged: true,
        degenerate: false),
      AppMonitor.modelFreshnessMaxMs)
    XCTAssertEqual(
      AppMonitor.nextModelIntervalMs(
        current: floor, elapsedMs: 10, unchanged: false, degenerate: false),
      floor)
    // A changed model walked cheaply shrinks a grown interval; a slow walk
    // grows it even when the model changed.
    XCTAssertEqual(
      AppMonitor.nextModelIntervalMs(
        current: 6000, elapsedMs: 10, unchanged: false, degenerate: false),
      floor)
    XCTAssertEqual(
      AppMonitor.nextModelIntervalMs(
        current: floor, elapsedMs: 200, unchanged: false, degenerate: false),
      floor * 2)
  }

  /// The store says why it has nothing to serve, so a miss can be told apart
  /// in `[latency] hints_visible`: never walked, discarded by a focus change
  /// or an AX event, a configuration change, a window-list change, or age.
  func testTheStoreRemembersWhyItHasNoModel() {
    let now = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    var store = PreparedModelStore()
    func miss(
      token: UInt64 = 7, revision: UInt64 = 3, at: DispatchTime = now,
      occlusion: WindowSnapshot.OcclusionSignature? = PreparedModelStoreTests.walkedOcclusion
    ) -> PreparedModelMiss? {
      store.resolve(
        pid: 42, dirtyToken: token, configRevision: revision, now: at, occlusion: occlusion
      ).miss
    }
    XCTAssertEqual(miss(), .absent, "never walked")
    store.store(model(pid: 42, token: 7, revision: 3, computedAt: now, targets: [target(id: "a")]))
    XCTAssertNil(miss())
    XCTAssertEqual(miss(token: 8), .invalidated)
    XCTAssertEqual(miss(revision: 4), .config)
    XCTAssertEqual(miss(occlusion: nil), .occluded)
    XCTAssertEqual(
      miss(at: DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 1_600_000_000)), .expired)
    store.discardModel(pid: 42, because: .focus)
    XCTAssertEqual(miss(), .focus)
    store.discardModel(pid: 42, because: .invalidated)
    XCTAssertEqual(miss(), .invalidated)
    store.store(
      model(pid: 42, token: 7, revision: 3, computedAt: now, targets: [], occluded: true))
    XCTAssertEqual(miss(), .occluded, "an occluded walk evicts the model and says so")
    store.store(model(pid: 42, token: 7, revision: 3, computedAt: now, targets: [target(id: "a")]))
    XCTAssertNil(miss())
    store.remove(pid: 42)
    XCTAssertEqual(miss(), .absent)
  }

  /// An absence dates from the discard that took the model and names the
  /// latest thing that asked, so a miss can say how long the app went
  /// without a model and what kept invalidating it.
  func testAnAbsenceDatesFromTheDiscardThatTookTheModel() {
    let at = { (ms: UInt64) in DispatchTime(uptimeNanoseconds: ms * 1_000_000) }
    var store = PreparedModelStore()
    XCTAssertNil(store.absence(pid: 42), "never walked")
    store.store(
      model(pid: 42, token: 7, revision: 3, computedAt: at(1_000), targets: [target(id: "a")]))
    XCTAssertNil(store.absence(pid: 42))

    store.discardModel(pid: 42, because: .invalidated, cause: "AXValueChanged", now: at(2_000))
    XCTAssertEqual(
      store.absence(pid: 42),
      PreparedModelStore.Absence(miss: .invalidated, since: at(2_000), cause: "AXValueChanged"))
    store.discardModel(pid: 42, because: .invalidated, cause: "AXTitleChanged", now: at(5_000))
    XCTAssertEqual(
      store.absence(pid: 42),
      PreparedModelStore.Absence(miss: .invalidated, since: at(2_000), cause: "AXTitleChanged"),
      "the latest cause, the first time")
    store.discardModel(pid: 42, because: .focus, now: at(6_000))
    XCTAssertEqual(
      store.absence(pid: 42), PreparedModelStore.Absence(miss: .focus, since: at(2_000)))

    // A stored model ends the absence; the next discard starts a new one.
    store.store(
      model(pid: 42, token: 7, revision: 3, computedAt: at(7_000), targets: [target(id: "a")]))
    XCTAssertNil(store.absence(pid: 42))
    store.discardModel(pid: 42, because: .config, now: at(9_000))
    XCTAssertEqual(store.absence(pid: 42)?.since, at(9_000))

    // An occluded walk evicts the model as of the walk, and keeps an
    // absence that had already begun.
    store.store(
      model(pid: 42, token: 7, revision: 3, computedAt: at(9_500), targets: [], occluded: true))
    XCTAssertEqual(
      store.absence(pid: 42), PreparedModelStore.Absence(miss: .occluded, since: at(9_000)))
    store.store(
      model(pid: 42, token: 7, revision: 3, computedAt: at(10_000), targets: [target(id: "a")]))
    store.store(
      model(pid: 42, token: 7, revision: 3, computedAt: at(11_000), targets: [], occluded: true))
    XCTAssertEqual(store.absence(pid: 42)?.since, at(11_000))
    store.remove(pid: 42)
    XCTAssertNil(store.absence(pid: 42))
  }

  func testEmptyReadyModelIsDistinctFromMissingModel() {
    let now = DispatchTime(uptimeNanoseconds: 1_000)
    var store = PreparedModelStore()
    store.store(model(pid: 7, token: 1, revision: 1, computedAt: now, targets: []))

    let found = store.lookup(
      pid: 7,
      dirtyToken: 1,
      configRevision: 1,
      now: now,
      occlusion: Self.walkedOcclusion)
    XCTAssertNotNil(found)
    XCTAssertTrue(found?.isEmptyReady ?? false)
    XCTAssertNil(
      store.lookup(
        pid: 8,
        dirtyToken: 1,
        configRevision: 1,
        now: now,
        occlusion: Self.walkedOcclusion))
  }

  /// The logged Firefox case: a test run's floating window covered the
  /// focused window, the walk found no visible region and stored an empty
  /// model that no AX event would ever invalidate once the window left. An
  /// occluded walk is never cached, and the model it found is not served
  /// either: what was walked before the window was covered no longer
  /// describes the screen.
  func testAWalkOfAFullyCoveredWindowIsNeverCachedAndEvictsTheCurrentModel() {
    let now = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    var store = PreparedModelStore()
    XCTAssertTrue(
      store.store(
        model(pid: 42, token: 7, revision: 3, computedAt: now, targets: [target(id: "one")])))

    XCTAssertFalse(
      store.store(
        model(pid: 42, token: 7, revision: 3, computedAt: now, targets: [], occluded: true)))
    XCTAssertNil(store.current(pid: 42))
    XCTAssertNil(
      store.lookup(
        pid: 42, dirtyToken: 7, configRevision: 3, now: now,
        occlusion: Self.walkedOcclusion))
  }

  /// The snapshot side of the same case: a floating window of another
  /// process over the whole focused window leaves it no visible region, so
  /// the walk is occluded. A fully transparent window covers nothing.
  func testAFloatingWindowOverTheFocusedWindowLeavesItNoVisibleRegion() {
    let window = CGRect(x: 0, y: 0, width: 2_048, height: 1_122)
    let screen = CGRect(x: 0, y: 0, width: 2_048, height: 1_152)
    func regions(coverAlpha: Double) -> [CGRect] {
      let snapshot = WindowSnapshot.build(
        entries: [
          WindowSnapshot.Entry(pid: 64_238, layer: 3, nsBounds: screen, alpha: coverAlpha),
          WindowSnapshot.Entry(pid: 42, layer: 0, nsBounds: window),
        ],
        focusedPid: 42)
      return AppMonitor.discoveryVisibleRegions(
        of: 42, in: snapshot, whenWindowListUnavailable: window)
    }
    XCTAssertEqual(regions(coverAlpha: 1), [])
    XCTAssertEqual(regions(coverAlpha: 0), [window])
  }

  func testDiscardModelKeepsRebuildGuard() throws {
    var store = PreparedModelStore()
    let ticket = try XCTUnwrap(store.beginRebuild(pid: 3))
    store.discardModel(pid: 3, because: .invalidated)
    XCTAssertNil(store.beginRebuild(pid: 3))
    XCTAssertEqual(store.finishRebuild(ticket), true)
  }

  func testRebuildQueueCollapsesConcurrentRequests() throws {
    var store = PreparedModelStore()
    let ticket = try XCTUnwrap(store.beginRebuild(pid: 11))
    XCTAssertNil(store.beginRebuild(pid: 11))
    XCTAssertNil(store.beginRebuild(pid: 11))
    XCTAssertTrue(store.isRebuilding(pid: 11))
    XCTAssertEqual(store.finishRebuild(ticket), true)
    XCTAssertFalse(store.isRebuilding(pid: 11))
    let next = try XCTUnwrap(store.beginRebuild(pid: 11))
    XCTAssertEqual(store.finishRebuild(next), false)
  }

  func testCancelledRebuildCannotFinishItsReplacement() throws {
    var store = PreparedModelStore()
    let cancelled = try XCTUnwrap(store.beginRebuild(pid: 11))
    store.removeAll()
    let replacement = try XCTUnwrap(store.beginRebuild(pid: 11))
    XCTAssertNil(store.beginRebuild(pid: 11))

    XCTAssertNil(store.finishRebuild(cancelled), "the cancelled completion owns no queued work")
    XCTAssertTrue(store.isRebuilding(pid: 11), "the replacement must keep its rebuild guard")
    XCTAssertEqual(
      store.finishRebuild(replacement), true, "the replacement owns its queued refresh")
  }

  func testRemovedAppRevokesItsWalkWithoutRevokingOtherApps() throws {
    var store = PreparedModelStore()
    let removed = try XCTUnwrap(store.beginRebuild(pid: 11))
    let other = try XCTUnwrap(store.beginRebuild(pid: 12))
    store.remove(pid: 11)
    let replacement = try XCTUnwrap(store.beginRebuild(pid: 11))

    XCTAssertNil(store.finishRebuild(removed))
    XCTAssertTrue(store.isRebuilding(pid: 11))
    XCTAssertEqual(store.finishRebuild(other), false)
    XCTAssertEqual(store.finishRebuild(replacement), false)
    XCTAssertNil(store.finishRebuild(replacement), "a completion may consume its ticket only once")
  }

  private func model(
    pid: pid_t,
    token: UInt64,
    churnToken: UInt64 = 0,
    revision: UInt64,
    computedAt: DispatchTime,
    targets: [JumpTarget],
    occluded: Bool = false,
    occlusion: WindowSnapshot.OcclusionSignature? = PreparedModelStoreTests.walkedOcclusion
  ) -> PreparedModel {
    let hints = targets.map { AssignedHint(target: $0, label: "a") }
    return PreparedModel(
      pid: pid,
      targets: targets,
      hints: hints,
      computedAt: computedAt,
      dirtyToken: token,
      churnToken: churnToken,
      configRevision: revision,
      fingerprint: AppMonitor.targetsFingerprint(targets),
      freshnessMs: AppMonitor.modelFreshnessMs,
      occluded: occluded,
      occlusion: occlusion)
  }

  /// The cover a walk saw: the whole window visible.
  static let walkedOcclusion = WindowSnapshot.OcclusionSignature(
    frame: CGRect(x: 0, y: 0, width: 100, height: 100),
    fragments: [CGRect(x: 0, y: 0, width: 100, height: 100)])

  private func target(
    id: String, frame: CGRect = CGRect(x: 0, y: 0, width: 10, height: 10)
  ) -> JumpTarget {
    JumpTarget(id: id, frame: frame, pid: 42, providerID: "test")
  }

  func testDegenerateDiscoveryIsEmptyOrACollapseOfALargeApp() {
    XCTAssertTrue(AppMonitor.discoveryLooksDegenerate(targets: 0, lastHealthy: nil))
    XCTAssertTrue(AppMonitor.discoveryLooksDegenerate(targets: 0, lastHealthy: 3))
    // The logged Firefox collapse: 1 target where the same view had 98.
    XCTAssertTrue(AppMonitor.discoveryLooksDegenerate(targets: 1, lastHealthy: 98))
    XCTAssertFalse(AppMonitor.discoveryLooksDegenerate(targets: 12, lastHealthy: 98))
    // A small app is never judged by ratio, and a first walk has nothing to compare.
    XCTAssertFalse(AppMonitor.discoveryLooksDegenerate(targets: 1, lastHealthy: 12))
    XCTAssertFalse(AppMonitor.discoveryLooksDegenerate(targets: 1, lastHealthy: nil))
  }

  /// Up to four recent apps stay cached across focus switches; touching a
  /// returning app keeps it hot while the least-recently-used fifth app is
  /// evicted.
  func testLRURetainsFourAppsAndEvictsLeastRecentlyUsed() {
    let now = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    var store = PreparedModelStore()
    for pid: pid_t in [1, 2, 3, 4] {
      store.store(
        model(pid: pid, token: 1, revision: 1, computedAt: now, targets: [target(id: "t\(pid)")]))
    }
    XCTAssertEqual(store.cachedPIDs, [1, 2, 3, 4])

    // Touch pid 1 so pid 2 becomes the least-recently-used entry.
    store.touch(pid: 1)
    store.store(model(pid: 5, token: 1, revision: 1, computedAt: now, targets: [target(id: "t5")]))
    XCTAssertEqual(store.cachedPIDs, [3, 4, 1, 5])
    XCTAssertNotNil(
      store.lookup(
        pid: 1, dirtyToken: 1, configRevision: 1, now: now, occlusion: Self.walkedOcclusion))
    XCTAssertNil(
      store.lookup(
        pid: 2, dirtyToken: 1, configRevision: 1, now: now, occlusion: Self.walkedOcclusion))
    XCTAssertEqual(
      store.resolve(
        pid: 2, dirtyToken: 1, configRevision: 1, now: now, occlusion: Self.walkedOcclusion
      ).miss, .focus)
  }

  /// Stale-while-revalidate serves the warm model ONLY across bumped churn
  /// tokens (e.g. value/selection churn) while ALWAYS rejecting structural
  /// `dirtyToken` mutations, config revisions, and occlusion changes.
  func testStaleWhileRevalidatingServesChurnOnlyAndRejectsStructuralDirtyToken() {
    let now = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    var store = PreparedModelStore()
    let warm = model(
      pid: 42, token: 7, churnToken: 2, revision: 3, computedAt: now, targets: [target(id: "a")])
    store.store(warm)

    let later = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 5_000_000_000)
    // Structural dirtyToken bump ALWAYS misses, even with allowStaleWhileRevalidating: true.
    XCTAssertEqual(
      store.resolve(
        pid: 42, dirtyToken: 8, churnToken: 2, configRevision: 3, now: later,
        occlusion: Self.walkedOcclusion,
        allowStaleWhileRevalidating: true, staleFreshnessMs: 10_000
      ).miss, .invalidated)

    // Strict lookup misses on bumped churnToken, while SWR serves the warm model.
    XCTAssertNil(
      store.lookup(
        pid: 42, dirtyToken: 7, churnToken: 3, configRevision: 3, now: later,
        occlusion: Self.walkedOcclusion))
    XCTAssertNotNil(
      store.lookup(
        pid: 42, dirtyToken: 7, churnToken: 3, configRevision: 3, now: later,
        occlusion: Self.walkedOcclusion,
        allowStaleWhileRevalidating: true, staleFreshnessMs: 10_000))

    // Exceeding the stale ceiling still misses.
    let wayLater = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 15_000_000_000)
    XCTAssertEqual(
      store.resolve(
        pid: 42, dirtyToken: 7, churnToken: 3, configRevision: 3, now: wayLater,
        occlusion: Self.walkedOcclusion,
        allowStaleWhileRevalidating: true, staleFreshnessMs: 10_000
      ).miss, .expired)

    // Config and occlusion mismatches are never bypassed.
    XCTAssertEqual(
      store.resolve(
        pid: 42, dirtyToken: 7, churnToken: 3, configRevision: 4, now: later,
        occlusion: Self.walkedOcclusion,
        allowStaleWhileRevalidating: true, staleFreshnessMs: 10_000
      ).miss, .config)
    XCTAssertEqual(
      store.resolve(
        pid: 42, dirtyToken: 7, churnToken: 3, configRevision: 3, now: later, occlusion: nil,
        allowStaleWhileRevalidating: true, staleFreshnessMs: 10_000
      ).miss, .occluded)
  }

  func testChurnTokenStaleWhileRevalidatingIsCappedByStaleFreshnessMsNotCleanFreshness() {
    let now = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    var store = PreparedModelStore()
    var longLived = model(
      pid: 42, token: 7, churnToken: 5, revision: 3, computedAt: now, targets: [target(id: "a")])
    longLived.freshnessMs = 300_000
    store.store(longLived)

    let at1s = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 1_000_000_000)
    let at2s = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 2_000_000_000)
    let at10s = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 10_000_000_000)

    // Clean tokens still honor the model's 5-minute freshness ceiling.
    XCTAssertNotNil(
      store.lookup(
        pid: 42, dirtyToken: 7, churnToken: 5, configRevision: 3, now: at10s,
        occlusion: Self.walkedOcclusion,
        allowStaleWhileRevalidating: true, staleFreshnessMs: 1_500))

    // Bumped churnToken is capped strictly at staleFreshnessMs (1.5 s), never 300 s.
    XCTAssertNotNil(
      store.lookup(
        pid: 42, dirtyToken: 7, churnToken: 6, configRevision: 3, now: at1s,
        occlusion: Self.walkedOcclusion,
        allowStaleWhileRevalidating: true, staleFreshnessMs: 1_500))
    XCTAssertEqual(
      store.resolve(
        pid: 42, dirtyToken: 7, churnToken: 6, configRevision: 3, now: at2s,
        occlusion: Self.walkedOcclusion,
        allowStaleWhileRevalidating: true, staleFreshnessMs: 1_500
      ).miss, .expired)
  }

  func testUnfocusedAndLightObservedModelsCapFreshnessAtTwoSeconds() {
    let now = DispatchTime(uptimeNanoseconds: 10_000_000_000)
    var store = PreparedModelStore()
    var warm = model(pid: 42, token: 1, revision: 1, computedAt: now, targets: [target(id: "a")])
    warm.freshnessMs = 300_000
    store.store(warm)

    // Switching focus away marks PID 42 as unfocused, capping its LRU age to 2_000 ms.
    store.noteFocusChanged(to: 99)
    let at1500ms = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 1_500_000_000)
    let at2500ms = DispatchTime(uptimeNanoseconds: now.uptimeNanoseconds + 2_500_000_000)
    XCTAssertNotNil(
      store.lookup(
        pid: 42, dirtyToken: 1, configRevision: 1, now: at1500ms, occlusion: Self.walkedOcclusion))
    XCTAssertEqual(
      store.resolve(
        pid: 42, dirtyToken: 1, configRevision: 1, now: at2500ms, occlusion: Self.walkedOcclusion
      ).miss, .expired)

    // Fresh model for a light-observed app caps freshness via maxFreshnessMs: 2_000.
    store.store(warm)
    XCTAssertNotNil(
      store.lookup(
        pid: 42, dirtyToken: 1, configRevision: 1, now: at1500ms, occlusion: Self.walkedOcclusion,
        maxFreshnessMs: PreparedModelStore.unfocusedOrLightObservedMaxAgeMs))
    XCTAssertEqual(
      store.resolve(
        pid: 42, dirtyToken: 1, configRevision: 1, now: at2500ms, occlusion: Self.walkedOcclusion,
        maxFreshnessMs: PreparedModelStore.unfocusedOrLightObservedMaxAgeMs
      ).miss, .expired)
  }

  func testScrollGestureInvalidatesOnceOnStartAndSkipsChangedTicksUntilSettle() throws {
    // Trackpad gesture: first .active invalidates once, subsequent 125 Hz .active
    // ticks do 0 invalidation work, .ended finishes and resets for the next gesture.
    var invalidated = false
    let s1 = try XCTUnwrap(
      OverlayPanel.advanceScrollGesture(signal: .active, alreadyInvalidated: &invalidated))
    XCTAssertTrue(s1.invalidateStart)
    XCTAssertFalse(s1.finishNow)
    XCTAssertTrue(invalidated)

    let s2 = try XCTUnwrap(
      OverlayPanel.advanceScrollGesture(signal: .active, alreadyInvalidated: &invalidated))
    XCTAssertFalse(s2.invalidateStart)
    XCTAssertFalse(s2.finishNow)
    XCTAssertTrue(invalidated)

    let s3 = try XCTUnwrap(
      OverlayPanel.advanceScrollGesture(signal: .ended, alreadyInvalidated: &invalidated))
    XCTAssertFalse(s3.invalidateStart)
    XCTAssertTrue(s3.finishNow)
    XCTAssertFalse(invalidated)

    // Discrete scroll wheel (.settleDebounced): first tick invalidates once and arms
    // settle timer; subsequent ticks during the same spin do not re-invalidate.
    let w1 = try XCTUnwrap(
      OverlayPanel.advanceScrollGesture(signal: .settleDebounced, alreadyInvalidated: &invalidated))
    XCTAssertTrue(w1.invalidateStart)
    XCTAssertTrue(w1.armSettle)
    XCTAssertTrue(invalidated)

    let w2 = try XCTUnwrap(
      OverlayPanel.advanceScrollGesture(signal: .settleDebounced, alreadyInvalidated: &invalidated))
    XCTAssertFalse(w2.invalidateStart)
    XCTAssertTrue(w2.armSettle)
  }

  func testTryPreparedDiscoveryRejectsNonFocusedWindowAndInvalidateAllClearsLRU() {
    let now = DispatchTime.now()
    let registry = SourceRegistry(flashlight: Config().flashlight, runningApplications: [])
    let monitor = AppMonitor(registry: registry, config: Config())
    for pid: pid_t in [10, 20, 30, 40] {
      monitor.preparedModels.store(
        model(pid: pid, token: 0, revision: 0, computedAt: now, targets: [target(id: "t-\(pid)")]))
    }

    // Non-focused-window walk roots must never serve a prepared focused-window model.
    let windowEntry = WindowSnapshot.Entry(
      pid: 10, layer: 0, nsBounds: CGRect(x: 0, y: 0, width: 800, height: 600))
    let frameCtx = AppContext(
      bundleIdentifier: "com.example.App", processID: 10,
      runningApp: NSRunningApplication.current,
      frontWindowFrame: windowEntry.nsBounds, allScreensFrame: windowEntry.nsBounds,
      walkRoot: .elementsInFrame)
    XCTAssertNil(
      monitor.tryPreparedDiscovery(context: frameCtx, windowEntries: [windowEntry]))
    let menuCtx = AppContext(
      bundleIdentifier: "com.example.App", processID: 10,
      runningApp: NSRunningApplication.current,
      frontWindowFrame: windowEntry.nsBounds, allScreensFrame: windowEntry.nsBounds,
      walkRoot: .openMenus)
    XCTAssertNil(
      monitor.tryPreparedDiscovery(context: menuCtx, windowEntries: [windowEntry]))

    // Display/Space change invalidates ALL 4 LRU entries, not just the frontmost app.
    monitor.invalidateAllPreparedModels(because: .focus, cause: "space")
    for pid: pid_t in [10, 20, 30, 40] {
      XCTAssertNil(
        monitor.preparedModels.lookup(
          pid: pid, dirtyToken: 0, configRevision: 0, now: now, occlusion: Self.walkedOcclusion),
        "LRU entry for pid \(pid) must be invalidated on display/Space change")
    }
  }
}

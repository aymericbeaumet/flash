import CoreGraphics
import FlashCore
import XCTest

@testable import flash

final class HintSearchAndHoverRehintTests: XCTestCase {
  private func makeHint(
    id: String,
    label: String,
    title: String,
    frame: CGRect = CGRect(x: 100, y: 100, width: 80, height: 24),
    url: String? = nil
  ) -> AssignedHint {
    AssignedHint(
      target: JumpTarget(
        id: id, frame: frame, role: "AXButton", accessibilityLabel: title, url: url,
        providerID: "test"),
      label: label)
  }

  func testFuzzySearchRankingOrdersStrongMatchesAheadOfLooseSubsequences() {
    let hints = [
      makeHint(id: "loose", label: "a", title: "Save user bio"),
      makeHint(id: "prefix", label: "s", title: "Submit form"),
      makeHint(id: "exact", label: "d", title: "Sub"),
    ]
    let ranked = HintSearchInterpreter.filter(hints, query: "sub")
    XCTAssertEqual(ranked.map(\.target.id), ["exact", "prefix", "loose"])
  }

  func testSearchHUDTextFormatsQueryAndSelectionCounts() {
    XCTAssertEqual(
      OverlayPanel.searchHUDText(query: "", selectedIndex: 0, matchCount: 42, totalCount: 42),
      "/ · 1/42")
    XCTAssertEqual(
      OverlayPanel.searchHUDText(query: "merge", selectedIndex: 1, matchCount: 3, totalCount: 42),
      "merge · 2/3")
    XCTAssertEqual(
      OverlayPanel.searchHUDText(query: "zzz", selectedIndex: 0, matchCount: 0, totalCount: 42),
      "zzz · 0/42")
  }

  func testSearchLabelPickHandlesSingleAndTwoCharLabels() {
    let hints = [
      makeHint(id: "one", label: "a", title: "Alpha"),
      makeHint(id: "two", label: "fs", title: "Beta"),
      makeHint(id: "three", label: "fd", title: "Gamma"),
    ]
    if case .commit(let picked) = AppDelegate.resolveSearchLabelPick(
      prefix: "a", fallbackChar: "a", in: hints)
    {
      XCTAssertEqual(picked.target.id, "one")
    } else {
      XCTFail("expected single-char commit")
    }

    if case .narrow(let next) = AppDelegate.resolveSearchLabelPick(
      prefix: "f", fallbackChar: "f", in: hints)
    {
      XCTAssertEqual(next, "f")
    } else {
      XCTFail("expected prefix narrow")
    }

    if case .commit(let picked) = AppDelegate.resolveSearchLabelPick(
      prefix: "fd", fallbackChar: "d", in: hints)
    {
      XCTAssertEqual(picked.target.id, "three")
    } else {
      XCTFail("expected two-char commit")
    }

    XCTAssertTrue(
      AppDelegate.resolveSearchLabelPick(prefix: "z", fallbackChar: "z", in: hints).isNone)
  }

  func testHoverRehintTrackerArmsDetectsMutationsAndFiltersNearbyNewTargets() {
    var tracker = HoverRehintTracker()
    let hovered = CGRect(x: 200, y: 300, width: 240, height: 32)
    let hoveredPoint = CGPoint(x: hovered.midX, y: hovered.midY)
    let existing = [
      JumpTarget(
        id: "row", frame: hovered, role: "AXGroup", accessibilityLabel: "Message",
        providerID: "ax"),
      JumpTarget(
        id: "far", frame: CGRect(x: 900, y: 700, width: 60, height: 24), role: "AXButton",
        accessibilityLabel: "Settings", providerID: "ax"),
    ]

    let gen = tracker.arm(
      pid: 55,
      hoveredPoint: hoveredPoint,
      hoveredFrame: hovered,
      baselineDirtyToken: 10,
      baselineTargets: existing)
    XCTAssertEqual(tracker.pending?.generation, gen)

    // Unchanged dirty token or wrong pid does not trigger a settle walk.
    XCTAssertNil(tracker.noteMutation(pid: 99, currentDirtyToken: 11))
    XCTAssertNil(tracker.noteMutation(pid: 55, currentDirtyToken: 10))
    // Structural dirty token advance triggers re-hinting once.
    XCTAssertEqual(tracker.noteMutation(pid: 55, currentDirtyToken: 11), gen)
    XCTAssertNil(tracker.noteMutation(pid: 55, currentDirtyToken: 12))

    // Newly revealed hover buttons near the hovered row pass; far & existing ones do not.
    let reactBtn = JumpTarget(
      id: "react", frame: CGRect(x: 410, y: 304, width: 28, height: 24), role: "AXButton",
      accessibilityLabel: "Add reaction", providerID: "ax")
    let replyBtn = JumpTarget(
      id: "reply", frame: CGRect(x: 444, y: 304, width: 28, height: 24), role: "AXButton",
      accessibilityLabel: "Reply in thread", providerID: "ax")
    let distantNew = JumpTarget(
      id: "distant", frame: CGRect(x: 1100, y: 50, width: 60, height: 24), role: "AXButton",
      accessibilityLabel: "Distant toast", providerID: "ax")

    let revealed = HoverRehintTracker.newlyRevealedTargets(
      baseline: existing,
      after: existing + [reactBtn, replyBtn, distantNew],
      hoveredPoint: hoveredPoint,
      hoveredFrame: hovered)
    XCTAssertEqual(revealed.map(\.id), ["react", "reply"])

    tracker.cancel()
    XCTAssertNil(tracker.pending)
  }

  func testFlashlightIconCacheReturnsNilForUnknownAndCachesBundleIcon() {
    let cache = FlashlightIconCache()
    XCTAssertNil(cache.icon(for: Candidate(title: "No app info")))
    let finderCandidate = Candidate(
      kind: .app,
      sourceID: "core.apps",
      source: "apps",
      pid: nil,
      title: "Finder",
      subtitle: "Application",
      bundleIdentifier: "com.apple.finder",
      url: nil)
    let first = cache.icon(for: finderCandidate)
    let second = cache.icon(for: finderCandidate)
    XCTAssertNotNil(first)
    XCTAssertTrue(first === second, "repeated lookups hit the bounded NSCache")
  }
}

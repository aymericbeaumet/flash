import AppKit
import FlashCore
import XCTest

@testable import flash

/// A plugin's `changed` notification against the flashlight: the rows of a
/// live source are pulled again only while a query shows them, a burst is
/// bounded, and the query and the selection stay as they are.
final class FlashlightLiveChangeTests: XCTestCase {
  // MARK: - The bound

  private let notes = LiveSourceChange(sourceID: "plugin:notes", source: "notes.notes")
  private let contacts = LiveSourceChange(sourceID: "plugin:contacts", source: "contacts.cards")

  func testTheFirstChangePullsAtOnceAndABurstOnceMoreAtTheEndOfItsInterval() {
    var gate = LiveSourceChangeGate(minIntervalMs: 500)
    XCTAssertEqual(gate.admit(notes, nowMs: 10_000), .pull)
    XCTAssertEqual(gate.admit(notes, nowMs: 10_100), .wait(ms: 400))
    for nowMs in stride(from: 10_101, to: 10_500, by: 7) {
      XCTAssertEqual(gate.admit(notes, nowMs: nowMs), .coalesced, "\(nowMs)")
    }
    XCTAssertEqual(gate.admit(contacts, nowMs: 10_499), .coalesced)
    XCTAssertEqual(gate.takeWaiting(), [notes, contacts])
    gate.pulled(nowMs: 10_500)
    XCTAssertEqual(gate.waiting, [])
    XCTAssertEqual(gate.admit(notes, nowMs: 10_700), .wait(ms: 300), "counted from that pull")
    XCTAssertEqual(gate.takeWaiting(), [notes])
    XCTAssertEqual(gate.admit(notes, nowMs: 11_000), .pull, "a quiet interval later")
  }

  /// A plugin that announces a change with every reply costs two searches a
  /// second, however fast it answers.
  func testAPluginThatAlwaysSaysChangedIsPulledTwiceASecond() {
    var gate = LiveSourceChangeGate(minIntervalMs: PluginProtocol.changedMinIntervalMs)
    var pulls = 0
    var deadline: Int?
    for nowMs in 0..<10_000 {
      if nowMs == deadline {
        deadline = nil
        XCTAssertFalse(gate.takeWaiting().isEmpty)
        gate.pulled(nowMs: nowMs)
        pulls += 1
      }
      switch gate.admit(notes, nowMs: nowMs) {
      case .pull: pulls += 1
      case .wait(let ms): deadline = nowMs + ms
      case .coalesced: break
      }
    }
    XCTAssertEqual(pulls, 20, "ten seconds of a change every millisecond")
  }

  func testAClosedSessionDropsWhatWaitedAndKeepsTheBound() {
    var gate = LiveSourceChangeGate(minIntervalMs: 500)
    XCTAssertEqual(gate.admit(notes, nowMs: 0), .pull)
    XCTAssertEqual(gate.admit(notes, nowMs: 100), .wait(ms: 400))
    gate.cancelWaiting()
    XCTAssertEqual(gate.waiting, [])
    XCTAssertEqual(gate.admit(notes, nowMs: 200), .wait(ms: 300), "the next session waits too")
  }

  func testAChangeIsShownOnlyByAQueryShowingItsSource() {
    typealias Query = CandidateLiveQuery<Candidate>.Query
    let descriptors = [
      CandidateSourceDescriptor(name: "notes.notes", type: "notes", live: .perScope),
      CandidateSourceDescriptor(name: "notes.folders", type: "folders", live: .perScope),
    ]
    func shown(_ change: LiveSourceChange, _ query: Query?) -> Bool {
      change.isShown(by: query, descriptors: descriptors)
    }
    let byType = Query(
      filter: SourceScope.type("notes").signature, text: "",
      sourceIDs: [
        "plugin:notes"
      ])
    XCTAssertTrue(shown(notes, byType))
    XCTAssertTrue(
      shown(
        notes,
        Query(
          filter: SourceScope.source("Notes.Notes").signature, text: "",
          sourceIDs: ["plugin:notes"])), "a bang bound to the source")
    let bare = Query(filter: "", text: "", sourceIDs: ["plugin:notes"])
    XCTAssertFalse(
      shown(notes, bare), "bare flashlight stays frozen and never repulls asynchronously")
    XCTAssertFalse(shown(notes, nil), "no active query")
    XCTAssertFalse(
      shown(LiveSourceChange(sourceID: "plugin:notes", source: "notes.folders"), byType),
      "the plugin's other source is pulled with it and filtered out")
    XCTAssertFalse(
      shown(LiveSourceChange(sourceID: "plugin:notes", source: "notes.gone"), byType),
      "not a source it declares")
    XCTAssertFalse(shown(contacts, byType), "another plugin")
    XCTAssertFalse(
      shown(
        notes,
        Query(
          filter: SourceScope.type("notes").signature, text: "", sourceIDs: ["plugin:other"])),
      "the query does not pull this plugin")
  }

  // MARK: - The flashlight

  /// One plugin's live source (`per_scope` or `per_query`), answering from
  /// `titles` and counting its pulls, texts and whether each pull was
  /// explicitly scoped.
  private final class LiveStub: FlashSource {
    let identifier: String
    let priority = 0
    let capabilities: FlashSourceCapabilities = [.candidates]
    let candidateSourceDescriptors: [CandidateSourceDescriptor]
    let servesLiveCandidates = true
    let liveCandidatesDependOnText: Bool
    private let sourceName: String
    private let rowKind: String
    var titles: [String] = []
    private(set) var pulls = 0
    private(set) var texts: [String] = []
    private(set) var scopedPulls: [Bool] = []

    init(
      id: String = "notes", sourceName: String = "notes.notes", type: String = "notes",
      rowKind: String = "note", live: CandidateSourceLive = .perScope
    ) {
      self.identifier = "plugin:\(id)"
      self.sourceName = sourceName
      self.rowKind = rowKind
      self.liveCandidatesDependOnText = live == .perQuery
      self.candidateSourceDescriptors = [
        CandidateSourceDescriptor(name: sourceName, type: type, live: live)
      ]
    }

    func supports(_ context: AppContext) -> Bool { false }
    func discover(in context: AppContext) throws -> [JumpTarget] { [] }
    func liveCandidates(
      matching text: String, in environment: FlashSourceEnvironment, scope: CandidateScope,
      completion: @escaping ([Candidate]) -> Void
    ) {
      liveCandidates(
        matching: text, in: environment, scope: scope, explicitlyScoped: true,
        completion: completion)
    }

    func liveCandidates(
      matching text: String, in environment: FlashSourceEnvironment, scope: CandidateScope,
      explicitlyScoped: Bool, completion: @escaping ([Candidate]) -> Void
    ) {
      pulls += 1
      texts.append(text)
      scopedPulls.append(explicitlyScoped)
      let rows = titles.map { title in
        Candidate(
          title: title,
          metadata: [
            CandidateMetadataKey.source: sourceName,
            CandidateMetadataKey.sourceID: identifier, CandidateMetadataKey.kind: rowKind,
          ])
      }
      // Runs on main alone: the hop is what confines it.
      nonisolated(unsafe) let completion = completion
      DispatchQueue.main.async { completion(rows) }
    }
  }

  private func flashlight(_ sources: [FlashSource]) -> AppDelegate {
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.registry = SourceRegistry(
      descriptors: [], runningApplications: [], pluginSourcesProvider: { sources })
    delegate.finder.precedenceTable = delegate.buildCandidateFinderPrecedenceTable()
    // The command line is open and its catalogs already landed: typing
    // evaluates at once.
    delegate.overlay.inputMode = .commandLine
    delegate.finder.publishInitialSnapshot()
    return delegate
  }

  private func flashlight(_ source: LiveStub) -> AppDelegate {
    flashlight([source])
  }

  private func titles(_ delegate: AppDelegate) -> [String] {
    delegate.finder.matches.map(\.candidate.title)
  }

  /// The three cases a listing can land in: after the query answered empty,
  /// after the user answered a prompt, and while rows are on screen. Each
  /// redraws without the scope being typed again.
  func testAChangeRedrawsTheRowsOfTheScopeOnScreen() {
    let source = LiveStub()
    let delegate = flashlight(source)
    defer { delegate.overlay.orderOut(nil) }

    delegate.refreshCommandLine(text: "flashlight @notes ")
    waitUntilTrue("the scope pulled its source") { source.pulls == 1 }
    settleRunLoop(0.1)
    XCTAssertEqual(titles(delegate), [], "the listing has not landed")

    source.titles = ["Groceries", "Taxes", "Travel"]
    delegate.pluginLiveSourceChanged(pluginID: "notes", source: "notes.notes")
    XCTAssertEqual(source.pulls, 2, "pulled again at once")
    waitUntilTrue("the rows appear") { self.titles(delegate).count == 3 }
    XCTAssertEqual(delegate.overlay.commandLineText, ":flashlight @notes ")

    // A relist that lands while rows are on screen replaces them where the
    // user is: the query and the selected position stay.
    delegate.finder.selectedIndex = 1
    source.titles = ["Groceries", "Taxes", "Travel", "Zebra"]
    settleRunLoop(Double(PluginProtocol.changedMinIntervalMs) / 1000 + 0.1)
    delegate.pluginLiveSourceChanged(pluginID: "notes", source: "notes.notes")
    XCTAssertEqual(source.pulls, 3)
    XCTAssertEqual(titles(delegate).count, 3, "the rows on screen stay until the new ones land")
    waitUntilTrue("the new rows replace them") { self.titles(delegate).count == 4 }
    XCTAssertEqual(delegate.finder.selectedIndex, 1)
    XCTAssertEqual(delegate.overlay.commandLineText, ":flashlight @notes ")
    XCTAssertEqual(source.pulls, 3, "one pull per change")
  }

  /// Bare flashlight gathers `per_scope` live sources once inside the initial
  /// one-publish barrier and never fires live pulls or async refreshes while
  /// typing; `per_query` sources (`@files`) stay behind their explicit scope,
  /// and narrowing to `@notes` replaces the bare-open rows without duplicates.
  func testBareFlashlightFreezesPerScopeAtOpenAndStaysSyncWhileTyping() {
    let notes = LiveStub()
    notes.titles = ["Groceries", "Gravel"]
    let files = LiveStub(
      id: "files", sourceName: "files.results", type: "files", rowKind: "file", live: .perQuery)
    files.titles = ["groceries.txt"]
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.registry = SourceRegistry(
      descriptors: [], runningApplications: [], pluginSourcesProvider: { [notes, files] })
    delegate.overlay.inputMode = .commandLine
    defer { delegate.overlay.orderOut(nil) }

    // Opening bare flashlight gathers per_scope once into the frozen barrier
    // and never touches per_query sources.
    delegate.openCandidateFinderSession(scope: .all)
    delegate.refreshCommandLine(text: "flashlight ")
    waitUntilTrue("initial barrier published per_scope rows") {
      delegate.finder.initialSnapshotReady
        && Set(self.titles(delegate)) == Set(["Groceries", "Gravel"])
    }
    XCTAssertEqual(notes.pulls, 1)
    XCTAssertEqual(notes.scopedPulls, [false])
    XCTAssertEqual(files.pulls, 0, "per_query stays out of bare flashlight")

    // Typing filters synchronously with zero live pulls, zero epoch churn, and
    // incremental cache reuse across forward keystrokes.
    let frozenEpoch = delegate.finder.candidatesEpoch
    delegate.refreshCommandLine(text: "flashlight g")
    XCTAssertEqual(Set(titles(delegate)), Set(["Groceries", "Gravel"]))
    XCTAssertEqual(delegate.finder.candidatesEpoch, frozenEpoch)
    XCTAssertEqual(delegate.finder.incrementalCache?.normalizedQuery, "g")

    delegate.refreshCommandLine(text: "flashlight gro")
    XCTAssertEqual(titles(delegate), ["Groceries"])
    XCTAssertEqual(delegate.finder.candidatesEpoch, frozenEpoch)
    XCTAssertEqual(delegate.finder.incrementalCache?.normalizedQuery, "gro")
    XCTAssertEqual(notes.pulls, 1, "typing never re-pulls per_scope")
    XCTAssertEqual(files.pulls, 0, "typing bare never pulls per_query")

    // Background `changed` notifications do not trigger async repulls in bare
    // flashlight.
    notes.titles = ["Groceries", "Grocers"]
    delegate.pluginLiveSourceChanged(pluginID: "notes", source: "notes.notes")
    settleRunLoop(0.05)
    XCTAssertEqual(notes.pulls, 1)
    XCTAssertEqual(delegate.finder.candidatesEpoch, frozenEpoch)

    // Explicit `@notes` pulls afresh with `explicitlyScoped: true` and replaces
    // bare-open rows with zero duplicates.
    delegate.refreshCommandLine(text: "flashlight @notes groc")
    waitUntilTrue("explicit @notes shows refreshed rows without duplicates") {
      Set(self.titles(delegate)) == Set(["Groceries", "Grocers"])
    }
    XCTAssertEqual(titles(delegate).count, 2)
    XCTAssertEqual(notes.scopedPulls, [false, true])

    // Explicit `@files` pulls the per_query source on demand.
    delegate.refreshCommandLine(text: "flashlight @files gro")
    waitUntilTrue("explicit @files pulls per_query source") {
      self.titles(delegate) == ["groceries.txt"]
    }
    XCTAssertEqual(files.pulls, 1)
    XCTAssertEqual(files.texts, ["gro"])
    XCTAssertEqual(files.scopedPulls, [true])
  }

  func testAChangeNobodyLooksAtPullsNothing() {
    let source = LiveStub()
    source.titles = ["Groceries"]
    let delegate = flashlight(source)
    defer { delegate.overlay.orderOut(nil) }

    // No query evaluated yet.
    delegate.pluginLiveSourceChanged(pluginID: "notes", source: "notes.notes")
    XCTAssertEqual(source.pulls, 0)

    delegate.refreshCommandLine(text: "flashlight @notes ")
    waitUntilTrue("the scope pulled its source") { source.pulls == 1 }
    // Another plugin's word for this source, and this plugin's for a source
    // it does not declare.
    delegate.pluginLiveSourceChanged(pluginID: "contacts", source: "notes.notes")
    delegate.pluginLiveSourceChanged(pluginID: "notes", source: "notes.folders")
    XCTAssertEqual(source.pulls, 1)

    // Scoped elsewhere, then closed.
    delegate.refreshCommandLine(text: "flashlight @apps ")
    delegate.pluginLiveSourceChanged(pluginID: "notes", source: "notes.notes")
    delegate.refreshCommandLine(text: "flashlight @notes ")
    waitUntilTrue("back on the scope") { source.pulls == 2 }
    delegate.cancelCandidateFinderSessionWork()
    delegate.pluginLiveSourceChanged(pluginID: "notes", source: "notes.notes")
    settleRunLoop(0.1)
    XCTAssertEqual(source.pulls, 2)
    XCTAssertFalse(delegate.liveSourceChangeDeadline.isArmed, "nothing is kept for later")
  }

  /// A burst pulls once at once and once more when its interval ends; a
  /// session that closed meanwhile is owed nothing.
  func testABurstOfChangesIsTwoPulls() {
    let source = LiveStub()
    source.titles = ["Groceries"]
    let delegate = flashlight(source)
    defer { delegate.overlay.orderOut(nil) }
    delegate.refreshCommandLine(text: "flashlight @notes ")
    waitUntilTrue("the scope pulled its source") { source.pulls == 1 }

    for _ in 0..<50 { delegate.pluginLiveSourceChanged(pluginID: "notes", source: "notes.notes") }
    XCTAssertEqual(source.pulls, 2, "the first is honoured at once")
    XCTAssertTrue(delegate.liveSourceChangeDeadline.isArmed)
    waitUntilTrue("the burst ends with one more pull") { source.pulls == 3 }
    settleRunLoop(0.2)
    XCTAssertEqual(source.pulls, 3)
    XCTAssertFalse(delegate.liveSourceChangeDeadline.isArmed)

    for _ in 0..<5 { delegate.pluginLiveSourceChanged(pluginID: "notes", source: "notes.notes") }
    XCTAssertTrue(delegate.liveSourceChangeDeadline.isArmed, "inside the interval: it waits")
    let pulls = source.pulls
    delegate.cancelCandidateFinderSessionWork()
    XCTAssertFalse(delegate.liveSourceChangeDeadline.isArmed, "the close cancels it")
    settleRunLoop(Double(PluginProtocol.changedMinIntervalMs) / 1000 + 0.2)
    XCTAssertEqual(source.pulls, pulls)
  }
}

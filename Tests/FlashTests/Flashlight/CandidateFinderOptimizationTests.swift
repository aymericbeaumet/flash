import AppKit
import FlashCore
import XCTest

@testable import flash

final class CandidateFinderOptimizationTests: XCTestCase {
  // MARK: - Pre-folded UTF-8 byte slab, per-field masks & pre-split tokens (Task 1)

  func testPreparePopulatesSlabMasksTokensAndEmojiRenderable() throws {
    let row = CandidateFinder.prepare(
      Candidate(
        kind: .plugin("emoji"),
        sourceID: "plugin:emojis",
        source: "emojis.glyphs",
        title: "red heart",
        subtitle: "love symbol",
        url: URL(string: "https://example.test/heart"),
        searchAliases: "heart red_heart",
        searchKeywords: "affection|warmth|romance",
        effect: .insertText("❤️")))
    let fields = row.normalizedScoringFields
    let slab = try XCTUnwrap(fields.slab)

    XCTAssertTrue(slab.title.isASCII)
    XCTAssertEqual(Int(slab.title.length), "red heart".utf8.count)
    XCTAssertEqual(fields.titleMask, CandidateFinder.presenceMask("red heart"))
    XCTAssertEqual(fields.aliasMask, CandidateFinder.presenceMask("heart red heart"))
    XCTAssertEqual(fields.keywordMask, CandidateFinder.presenceMask("affection warmth romance"))
    XCTAssertEqual(fields.sourceMask, CandidateFinder.presenceMask("emojis glyphs"))
    XCTAssertEqual(fields.urlMask, CandidateFinder.presenceMask(fields.url))
    XCTAssertEqual(fields.secondaryMask, CandidateFinder.presenceMask(fields.secondary))
    XCTAssertEqual(slab.aliases.count, fields.aliases.count)
    XCTAssertEqual(slab.keywords.count, fields.keywords.count)
    XCTAssertEqual(slab.keywords[0].mask, CandidateFinder.presenceMask("affection"))
    XCTAssertEqual(slab.keywords[1].mask, CandidateFinder.presenceMask("warmth"))
    XCTAssertEqual(slab.keywords[2].mask, CandidateFinder.presenceMask("romance"))
    XCTAssertEqual(fields.sourceTokens, ["emojis", "glyphs"])
    XCTAssertTrue(fields.secondaryTokens.contains("love"))
    XCTAssertTrue(fields.secondaryTokens.contains("symbol"))
    XCTAssertTrue(fields.emojiRenderable)
    XCTAssertFalse(fields.isBang)

    let unrenderable = CandidateFinder.prepare(
      Candidate(
        kind: .plugin("symbol"),
        sourceID: "plugin:symbols",
        source: "symbols.glyphs",
        title: "no piracy",
        effect: .insertText("🕲")))
    XCTAssertFalse(unrenderable.normalizedScoringFields.emojiRenderable)
    XCTAssertFalse(CandidateEmojiSupport.candidateCanRenderInCommandBar(unrenderable))
  }

  func testSlabFastPathMatchesUnpreparedFallbackAcrossASCIIAndNonASCII() throws {
    let rows = [
      CandidateFinder.prepare(
        Candidate(
          kind: .app, sourceID: "core.apps", source: "core.apps",
          title: "Firefox", subtitle: "app", bundleIdentifier: "org.mozilla.firefox",
          searchAliases: "ff browser", isLocation: true)),
      CandidateFinder.prepare(
        Candidate(
          kind: .plugin("emoji"), sourceID: "plugin:emojis", source: "emojis.glyphs",
          title: "face with tears of joy", subtitle: "emoji",
          searchAliases: "joy laugh_cry",
          searchKeywords: "happy|funny|embarrassed|sad cat",
          effect: .insertText("😂"))),
      CandidateFinder.prepare(
        Candidate(
          kind: .plugin("note"), sourceID: "plugin:notes", source: "notes.notes",
          title: "Café Résumé", subtitle: "paris travel",
          searchAliases: "creme_brulee",
          searchKeywords: "français|coffee")),
      CandidateFinder.prepare(
        Candidate(
          kind: .plugin("contact"), sourceID: "plugin:contacts", source: "contacts.cards",
          title: "Ada Lovelace", subtitle: "ada@example.test",
          searchAliases: "4155550123 ada@example.test")),
      CandidateFinder.prepare(
        Candidate(
          kind: .plugin("browser_tab"), sourceID: "plugin:firefox", source: "firefox.tabs",
          title: "Pull Requests", subtitle: "aymericbeaumet",
          url: URL(string: "https://github.com/aymericbeaumet/flash/pulls"),
          isLocation: true)),
      // Non-ASCII variation selector (`U+0020+U+FE0F` whitespace cluster → 0xFE)
      // and multi-scalar flag emoji / accented letters (→ 0xFF).
      CandidateFinder.prepare(
        Candidate(
          kind: .plugin("emoji"), sourceID: "plugin:emojis", source: "emojis.glyphs",
          title: "smiling face", subtitle: "☺️",
          searchAliases: "relaxed",
          searchKeywords: "blush|outlined|smiling face|☺️",
          effect: .insertText("☺️"))),
      CandidateFinder.prepare(
        Candidate(
          kind: .plugin("emoji"), sourceID: "plugin:emojis", source: "emojis.glyphs",
          title: "flag: France", subtitle: "🇫🇷",
          searchAliases: "fr flag_fr",
          searchKeywords: "flag|france|piñata",
          effect: .insertText("🇫🇷"))),
    ]

    let queries = [
      "f", "ff", "fir", "fire", "firefox", "fierfox", "joy", "laugh", "happy",
      "embarased", "sad cat", "café", "cafe", "résumé", "415 555", "ada@example.test",
      "aymericbeaumet pulls", "emojis", "firefox tabs", "zzz", "pull github",
      "smiling face", "smil", "flag france", "france", "piñata", "pinata", "relaxed",
    ]
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)

    for raw in queries {
      let normalized = CandidateFinder.normalizedScoringQuery(raw, scope: nil)
      for prepared in rows {
        var withoutSlab = prepared
        withoutSlab.normalizedScoringFields.slab = nil
        let fast = CandidateFinder.evaluate(
          normalizedQuery: normalized, candidate: prepared, fuzzyScore: fuzzy)
        let fallback = CandidateFinder.evaluate(
          normalizedQuery: normalized, candidate: withoutSlab, fuzzyScore: fuzzy)
        XCTAssertEqual(
          fast?.score, fallback?.score,
          "score diverged for query='\(raw)' title='\(prepared.title)'")
        XCTAssertEqual(
          fast?.tier, fallback?.tier,
          "tier diverged for query='\(raw)' title='\(prepared.title)'")
      }
    }
  }

  func testFuzzyScoreASCIIKnownMaskAndSkipExactMatchFullPath() {
    let candidates = [
      "red heart", "firefox", "embarrassed", "face with tears of joy",
      "visual studio code", "github aymericbeaumet flash", "x", "",
    ]
    let queries = [
      "r", "he", "hea", "heart", "hert", "fierfox", "embarased", "vsc", "code", "zzz",
    ]
    for rawQuery in queries {
      let prepared = NormalModeDispatcher.PreparedFuzzyQuery(normalized: rawQuery)
      for candidate in candidates {
        let baseline = NormalModeDispatcher.fuzzyScore(
          prepared: prepared, normalizedCandidate: candidate)
        let mask = CandidateFinder.presenceMask(candidate)
        let bytes = Array(candidate.utf8)
        let withMask = bytes.withUnsafeBufferPointer { buf in
          NormalModeDispatcher.fuzzyScoreASCII(
            prepared: prepared, candidate: buf, knownMask: mask, skipExactContainment: false)
        }
        XCTAssertEqual(
          withMask, baseline,
          "knownMask diverged for query='\(rawQuery)' candidate='\(candidate)'")
        if !candidate.contains(rawQuery) {
          let skippedExact = bytes.withUnsafeBufferPointer { buf in
            NormalModeDispatcher.fuzzyScoreASCII(
              prepared: prepared, candidate: buf, knownMask: mask, skipExactContainment: true)
          }
          XCTAssertEqual(
            skippedExact, baseline,
            "skipExactContainment diverged for query='\(rawQuery)' candidate='\(candidate)'")
        }
      }
    }
  }

  func testMixedPoolWithAppsFirstAndEmojisTailParallelizesOnShortQueries() {
    var mixed: [Candidate] = []
    for i in 0..<40 {
      mixed.append(
        CandidateFinder.prepare(
          Candidate(
            kind: .app, sourceID: "core.apps", source: "core.apps",
            title: "App \(i)", subtitle: "app", bundleIdentifier: "test.app.\(i)",
            isLocation: true)))
    }
    for i in 0..<40 {
      mixed.append(
        CandidateFinder.prepare(
          Candidate(
            kind: .plugin("emoji"), sourceID: "plugin:emojis", source: "emojis.glyphs",
            title: "emoji \(i)", subtitle: "emoji",
            searchAliases: "heart_\(i)", searchKeywords: "love|happy")))
    }
    XCTAssertTrue(
      CandidateFinder.shouldParallelizeScoring(pool: mixed, queryCount: 1),
      "mixed pool starting with core.apps should still parallelize when emojis follow")
    XCTAssertTrue(CandidateFinder.shouldParallelizeScoring(pool: mixed, queryCount: 2))

    let appsOnly = Array(mixed.prefix(40)) + Array(mixed.prefix(40))
    XCTAssertFalse(
      CandidateFinder.shouldParallelizeScoring(pool: appsOnly, queryCount: 1),
      "small unaliased apps-only pool stays sequential on 1-char query")
  }

  func testStreamingTopKHeapAndPrecedenceCacheMatchFullSortWithDuplicatesAndOverrides() {
    let descriptors = [
      CandidateSourceDescriptor(name: "core.apps", type: "apps", kind: .locations, priority: .high),
      CandidateSourceDescriptor(
        name: "firefox.tabs", type: "tabs", kind: .locations, priority: .high),
      CandidateSourceDescriptor(name: "emojis.glyphs", type: "emojis", kind: .standard),
    ]
    let precedence = CandidateFinder.PrecedenceTable(
      sources: descriptors,
      overrides: ["firefox": 90, "firefox.tabs.pinned": 120],
      aliveBonus: 15)

    // Verify override-only prefix keeps parent's location kind.
    let pinnedTab = CandidateFinder.prepare(
      Candidate(
        kind: .plugin("browser_tab"), sourceID: "plugin:firefox", source: "firefox.tabs.pinned",
        pid: 42, title: "Pinned", isLocation: false))
    XCTAssertTrue(precedence.isLocationSource(pinnedTab))
    XCTAssertEqual(precedence.weight(for: pinnedTab), 135)

    var pool: [CandidateMatch] = []
    let specs: [(CandidateKind, String, String, pid_t?, CandidateFinder.MatchTier)] = [
      (.app, "core.apps", "Safari", 10, .prefix),
      (.app, "core.apps", "Settings", nil, .word),
      (.plugin("browser_tab"), "firefox.tabs", "GitHub", 20, .exact),
      (.plugin("browser_tab"), "firefox.tabs.pinned", "Mail", 20, .prefix),
      (.plugin("emoji"), "emojis.glyphs", "heart", nil, .keyword),
      (CandidateFinder.bangKind, "bang", "!g", nil, .none),
    ]
    for i in 0..<250 {
      let spec = specs[i % specs.count]
      // Intentionally include exact duplicate titles/keys to verify stable order.
      let title = i % 11 == 0 ? spec.2 : "\(spec.2) \(i)"
      let candidate = CandidateFinder.prepare(
        Candidate(
          kind: spec.0, sourceID: spec.1, source: spec.1, pid: spec.3, title: title,
          isLocation: spec.0 == .app))
      pool.append(
        CandidateMatch(candidate: candidate, score: 10_000 + (i % 23) * 10, tier: spec.4))
    }

    let full = CandidateFinder.sortedMatches(pool, precedence: precedence)
    for limit in [1, 3, 10, 30, 100, 249, 250] {
      let topK = CandidateFinder.sortedMatches(pool, precedence: precedence, limit: limit)
      XCTAssertEqual(topK.count, min(limit, full.count))
      XCTAssertEqual(
        topK.map { "\($0.candidate.sourceID)|\($0.candidate.title)|\($0.score)|\($0.tier)" },
        full.prefix(limit).map {
          "\($0.candidate.sourceID)|\($0.candidate.title)|\($0.score)|\($0.tier)"
        },
        "streaming heap diverged from full sort at limit \(limit)")
    }
  }

  // MARK: - Pre-preparation & caching (Task 2)

  func testRegisterRowsAndRunningAppItemsArePrePrepared() {
    let registers = RegisterFlashlightSource.registerRows([
      RegisterStore.Entry(name: "a", text: "deploy command", kind: "named", truncated: false),
      RegisterStore.Entry(name: "b", text: "second line\nmore", kind: "named", truncated: false),
    ])
    XCTAssertEqual(registers.count, 2)
    XCTAssertTrue(registers.allSatisfy { !$0.sortKey.isEmpty })
    XCTAssertTrue(registers.allSatisfy { $0.normalizedScoringFields.slab != nil })
    XCTAssertEqual(registers.map(\.sourceOrder), [0, 1])

    let appSource = ApplicationSource(
      installedAppScanner: { [] },
      watchesApplicationDirectories: false,
      automaticallyPrewarms: false)
    let running = appSource.candidates(
      in: FlashSourceEnvironment(runningApplications: NSWorkspace.shared.runningApplications),
      scope: .running)
    XCTAssertTrue(
      running.allSatisfy { !$0.sortKey.isEmpty && $0.normalizedScoringFields.slab != nil },
      "runningAppItems must be pre-prepared so CandidateFinder.prepare hits its skip guard")
  }

  func testEmojiFontIsCachedBySize() throws {
    let first = try XCTUnwrap(CandidateEmojiSupport.emojiFont(forCandidateFontSize: 16))
    let second = try XCTUnwrap(CandidateEmojiSupport.emojiFont(forCandidateFontSize: 16))
    XCTAssertTrue(first === second, "emojiFont should return the cached NSFont instance")
  }

  func testSameSourceRowsComparesURLsWithoutChangingSemantics() {
    let urlA = URL(string: "https://example.test/a")
    let urlB = URL(string: "https://example.test/b")
    let rowA = Candidate(
      kind: .plugin("browser_tab"), sourceID: "plugin:firefox", source: "firefox.tabs",
      title: "Page", url: urlA)
    let rowACopy = Candidate(
      kind: .plugin("browser_tab"), sourceID: "plugin:firefox", source: "firefox.tabs",
      title: "Page", url: URL(string: "https://example.test/a"))
    let rowB = Candidate(
      kind: .plugin("browser_tab"), sourceID: "plugin:firefox", source: "firefox.tabs",
      title: "Page", url: urlB)

    XCTAssertTrue(CandidateFinderSession.sameSourceRows([rowA], [rowACopy]))
    XCTAssertFalse(CandidateFinderSession.sameSourceRows([rowA], [rowB]))
  }

  func testColdOpenWithScopedLiveQueryDoesNotDoublePullDuringInitialBarrier() {
    let notes = CountingLiveSource(
      id: "notes", sourceName: "notes.notes", type: "notes", live: .perScope)
    notes.titles = ["Groceries"]

    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.registry = SourceRegistry(
      descriptors: [], runningApplications: [], pluginSourcesProvider: { [notes] })
    delegate.overlay.inputMode = .commandLine
    defer { delegate.overlay.orderOut(nil) }

    // Cold open directly into `:flashlight @notes `: while the initial barrier
    // is open, `refreshCommandLine` must not fire a second simultaneous live
    // pull before the barrier finishes.
    delegate.refreshCommandLine(text: "flashlight @notes ")
    XCTAssertNotNil(delegate.finder.initialBarrier)
    XCTAssertEqual(
      notes.pulls, 0,
      "scoped live pull must wait until the initial barrier finishes instead of double-pulling")

    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline {
      if delegate.finder.initialSnapshotReady,
        delegate.finder.matches.map(\.candidate.title) == ["Groceries"]
      {
        break
      }
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    XCTAssertTrue(delegate.finder.initialSnapshotReady)
    XCTAssertEqual(delegate.finder.matches.map(\.candidate.title), ["Groceries"])
    // One bare-open pull in the barrier, then one explicit-scope pull once ready.
    XCTAssertEqual(notes.scopedPulls, [false, true])
  }

  func testBareFlashlightPaintsImmediateSuggestionsOnFirstFrameBeforeSlowSourcesSettle() {
    let notes = CountingLiveSource(
      id: "notes", sourceName: "notes.notes", type: "notes", live: .perScope)
    notes.titles = ["Groceries"]
    notes.deferReplies = true
    let windows = WindowListSource(
      rows: {
        (
          [
            WindowListSource.Row(
              key: WindowLayoutManager.WindowKey(pid: 90_001, window: AXApp.make(pid: 90_001)),
              title: "Firefox", app: "Firefox", badge: nil)
          ], nil
        )
      }, focus: { _ in })

    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.registry = SourceRegistry(
      descriptors: [], runningApplications: [], pluginSourcesProvider: { [notes] },
      windows: windows)
    delegate.overlay.inputMode = .commandLine
    defer { delegate.overlay.orderOut(nil) }

    // Frame 1 (empty query): warm in-memory suggestions must be populated
    // immediately while slow async sources are still gathering.
    delegate.openCandidateFinderSession(scope: .all)
    // Prevent the wall-clock 150 ms barrier timeout from firing before the
    // background worker delivers `notes` on a loaded CI runner.
    delegate.finder.cancelInitialDeadline()
    delegate.refreshCommandLine(text: "flashlight ")
    XCTAssertNotNil(delegate.finder.initialBarrier)
    XCTAssertEqual(delegate.finder.matches.map(\.candidate.title), ["Firefox"])
    XCTAssertTrue(delegate.overlay.candidateFinderResultsVisible)

    // Typing while the barrier is open still matches immediately from the
    // ready warm rows instead of blanking the suggestion list.
    delegate.refreshCommandLine(text: "flashlight fir")
    XCTAssertEqual(delegate.finder.matches.map(\.candidate.title), ["Firefox"])

    // A query matching only the slow async source stays cleanly empty until
    // the barrier finishes, then reveals the settled result.
    delegate.refreshCommandLine(text: "flashlight groc")
    XCTAssertEqual(delegate.finder.matches.map(\.candidate.title), [])

    // Release the async reply deterministically before the main RunLoop can
    // fire the 150 ms first-paint barrier timeout on loaded CI runners.
    notes.flushReplies()

    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline {
      if delegate.finder.initialSnapshotReady,
        delegate.finder.matches.map(\.candidate.title) == ["Groceries"]
      {
        break
      }
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    XCTAssertTrue(delegate.finder.initialSnapshotReady)
    XCTAssertEqual(delegate.finder.matches.map(\.candidate.title), ["Groceries"])
  }

  // MARK: - Incremental cache threshold transitions (Task 3)

  func testIncrementalCacheInvalidatesCrossingTwoToThreeCharsSoSubstringMatchesSurface() {
    let firefox = CandidateFinder.prepare(
      Candidate(
        kind: .app, sourceID: "core.apps", source: "core.apps",
        title: "Firefox", subtitle: "app", bundleIdentifier: "org.mozilla.firefox",
        isLocation: true))
    let iterm = CandidateFinder.prepare(
      Candidate(
        kind: .app, sourceID: "core.apps", source: "core.apps",
        title: "iTerm", subtitle: "app", bundleIdentifier: "com.googlecode.iterm2",
        isLocation: true))

    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.registry = SourceRegistry(descriptors: [], runningApplications: [])
    delegate.overlay.inputMode = .commandLine
    delegate.finder.candidates = [firefox, iterm]
    delegate.finder.publishInitialSnapshot()
    defer { delegate.overlay.orderOut(nil) }

    // 1-char and 2-char queries engage `wordStartMask` and `maxEdits == 0`, so
    // `"Firefox"` (no word starting with `i`) is pruned out of `incrementalCache`.
    delegate.refreshCommandLine(text: "flashlight i")
    XCTAssertEqual(delegate.finder.matches.map(\.candidate.title), ["iTerm"])

    delegate.refreshCommandLine(text: "flashlight ir")
    XCTAssertFalse(delegate.finder.matches.contains { $0.candidate.title == "Firefox" })

    // Crossing 2→3 disengages `wordStartMask` and raises `maxEdits` 0→1:
    // `"ire"` MUST find `"Firefox"` by substring rather than narrowing the
    // empty/pruned 2-char incremental cache.
    delegate.refreshCommandLine(text: "flashlight ire")
    XCTAssertTrue(
      delegate.finder.matches.contains { $0.candidate.title == "Firefox" },
      "expected Firefox for 'ire' after typing 'i' -> 'ir' -> 'ire', got \(delegate.finder.matches.map(\.candidate.title))"
    )
  }

  func testIncrementalCacheInvalidatesCrossingFiveToSixCharsForTwoEditTypos() {
    let target = CandidateFinder.prepare(
      Candidate(
        kind: .app, sourceID: "core.apps", source: "core.apps",
        title: "abcdef", subtitle: "app", bundleIdentifier: "test.abcdef",
        isLocation: true))

    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.registry = SourceRegistry(descriptors: [], runningApplications: [])
    delegate.overlay.inputMode = .commandLine
    delegate.finder.candidates = [target]
    delegate.finder.publishInitialSnapshot()
    defer { delegate.overlay.orderOut(nil) }

    // At 5 chars (`maxEdits == 1`), "abxdy" misses "abcdef" (missing x and y = 2 edits).
    delegate.refreshCommandLine(text: "flashlight abxdy")
    XCTAssertEqual(delegate.finder.matches.map(\.candidate.title), [])

    // Crossing 5→6 raises `maxEdits` 1→2: "abxdyf" is within 2 substitutions of "abcdef".
    delegate.refreshCommandLine(text: "flashlight abxdyf")
    XCTAssertEqual(
      delegate.finder.matches.map(\.candidate.title),
      ["abcdef"],
      "expected 'abcdef' for 6-char 2-edit typo 'abxdyf' after 5-char 'abxdy'")
  }

  func testCanReuseIncrementalCacheDecisionTable() {
    XCTAssertTrue(CandidateFinder.canReuseIncrementalCache(previousQuery: "f", nextQuery: "fi"))
    XCTAssertFalse(CandidateFinder.canReuseIncrementalCache(previousQuery: "fi", nextQuery: "fir"))
    XCTAssertFalse(CandidateFinder.canReuseIncrementalCache(previousQuery: "f", nextQuery: "fir"))
    XCTAssertTrue(
      CandidateFinder.canReuseIncrementalCache(previousQuery: "fir", nextQuery: "fire"))
    XCTAssertTrue(
      CandidateFinder.canReuseIncrementalCache(previousQuery: "fire", nextQuery: "firef"))
    XCTAssertFalse(
      CandidateFinder.canReuseIncrementalCache(previousQuery: "firef", nextQuery: "firefo"))
    XCTAssertTrue(
      CandidateFinder.canReuseIncrementalCache(previousQuery: "firefo", nextQuery: "firefox"))
    // Compact non-space length crossing 5→6 even when full length already >= 6.
    XCTAssertFalse(
      CandidateFinder.canReuseIncrementalCache(previousQuery: "ab cde", nextQuery: "ab cdef"))
    XCTAssertTrue(
      CandidateFinder.canReuseIncrementalCache(previousQuery: "ab cdef", nextQuery: "ab cdefg"))
    XCTAssertFalse(CandidateFinder.canReuseIncrementalCache(previousQuery: "", nextQuery: "a"))
    XCTAssertFalse(CandidateFinder.canReuseIncrementalCache(previousQuery: "abc", nextQuery: "ab"))
  }

  func testClearCandidateFinderStateClearsBangCompletionBuildingAndResourceTypes() {
    let delegate = AppDelegate()
    delegate.overlay = OverlayPanel()
    delegate.registry = SourceRegistry(descriptors: [], runningApplications: [])
    delegate.finder.bangCompletion = (epoch: 1, token: "g", matches: [])
    delegate.finder.bangIndexBuilding = (epoch: 1, session: 1)
    delegate.finder.resourceTypesBySource = ["core.apps": "apps"]
    defer { delegate.overlay.orderOut(nil) }

    delegate.clearCandidateFinderState()
    XCTAssertNil(delegate.finder.bangCompletion)
    XCTAssertNil(delegate.finder.bangIndexBuilding)
    XCTAssertNil(delegate.finder.resourceTypesBySource)
  }

  // MARK: - SourceRegistry lock safety (Task 3)

  func testRefreshRunningApplicationsInvokesDescriptorMakeOutsideLock() {
    var registryRef: SourceRegistry?
    var readEnvironmentInsideMake = false
    let registry = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "probe", activationPolicy: .always) {
          _ = registryRef?.environment
          readEnvironmentInsideMake = true
          return Self.stubSource(identifier: "probe")
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [])
    registryRef = registry
    XCTAssertTrue(readEnvironmentInsideMake)

    // Activate a dynamic descriptor on a subsequent refresh when `dynamicRegistry`
    // is already non-nil; calling `dynamicRegistry?.environment` inside `make()`
    // would deadlock if `SourceRegistry.lock` were still held.
    let app = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil }
    guard let app, let bundleID = app.bundleIdentifier else { return }
    var dynamicRegistry: SourceRegistry?
    var reenteredDuringRefresh = false
    let reg2 = SourceRegistry(
      descriptors: [
        SourceDescriptor(identifier: "dynamic", activationPolicy: .bundleIDs([bundleID])) {
          _ = dynamicRegistry?.environment
          reenteredDuringRefresh = true
          return Self.stubSource(identifier: "dynamic")
        }
      ],
      isTerminalEmulator: { _ in false },
      runningApplications: [])
    dynamicRegistry = reg2
    reg2.refreshRunningApplications([app])
    XCTAssertTrue(reenteredDuringRefresh)
    XCTAssertNotNil(reg2.source(identifier: "dynamic"))
  }

  // MARK: - ApplicationSource stale-root race (Task 3)

  func testReindexInstalledAppsDropsStaleScanAfterUpdateAppDirectories() throws {
    let rootA = FileManager.default.temporaryDirectory.appendingPathComponent(
      "flash-apps-a-\(UUID().uuidString)")
    let rootB = FileManager.default.temporaryDirectory.appendingPathComponent(
      "flash-apps-b-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: rootA)
      try? FileManager.default.removeItem(at: rootB)
    }
    try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

    let scanAEntered = DispatchSemaphore(value: 0)
    let releaseScanA = DispatchSemaphore(value: 0)
    let scanBEntered = DispatchSemaphore(value: 0)
    let releaseScanB = DispatchSemaphore(value: 0)
    let callLock = NSLock()
    var scanCount = 0

    let appA = Candidate(
      kind: .app, sourceID: "core.apps", source: "core.apps",
      title: "OldRootApp", subtitle: "app", bundleIdentifier: "test.old",
      url: rootA.appendingPathComponent("OldRootApp.app"))
    let appB = Candidate(
      kind: .app, sourceID: "core.apps", source: "core.apps",
      title: "NewRootApp", subtitle: "app", bundleIdentifier: "test.new",
      url: rootB.appendingPathComponent("NewRootApp.app"))

    let source = ApplicationSource(
      appDirectories: [rootA.path],
      installedAppScanner: {
        callLock.lock()
        scanCount += 1
        let n = scanCount
        callLock.unlock()
        if n == 1 {
          scanAEntered.signal()
          releaseScanA.wait()
          return [appA]
        }
        scanBEntered.signal()
        releaseScanB.wait()
        return [appB]
      },
      watchesApplicationDirectories: false,
      automaticallyPrewarms: true)

    XCTAssertEqual(scanAEntered.wait(timeout: .now() + 2), .success)

    // Switch directories while scan #1 (rootA) is still running.
    source.updateAppDirectories([rootB.path])

    let published = expectation(description: "waiter gets fresh rootB apps")
    var observedTitles: [String] = []
    source.snapshotCandidates(
      in: FlashSourceEnvironment(runningApplications: []),
      scope: .all
    ) { candidates in
      observedTitles = candidates.map(\.title)
      published.fulfill()
    }

    // Let scan #1 finish while scan #2 is still blocked: scan #1 MUST be
    // dropped without publishing OldRootApp or waking the waiter.
    releaseScanA.signal()
    XCTAssertEqual(scanBEntered.wait(timeout: .now() + 2), .success)
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    XCTAssertEqual(
      observedTitles, [], "stale scan from rootA must not wake waiter or overwrite cache")
    XCTAssertEqual(
      source.candidates(in: FlashSourceEnvironment(runningApplications: []), scope: .all)
        .map(\.title),
      [],
      "stale scan from rootA must not populate installedItemsCache")

    // Now release scan #2: waiter receives NewRootApp from rootB.
    releaseScanB.signal()
    wait(for: [published], timeout: 2)
    XCTAssertEqual(observedTitles, ["NewRootApp"])
  }

  // MARK: - FrecencyStore O(1) recordOpen & off-lock flush/trim (Task 3)

  func testFrecencyStoreUpdatesBoostImmediatelyAndPersistsTrimmedEntries() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "flash-frecency-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let fileURL = dir.appendingPathComponent("frecency.json")

    var config = FrecencyStore.Configuration()
    config.maxEntries = 3
    let store = try XCTUnwrap(FrecencyStore(configuration: config, fileURL: fileURL))
    XCTAssertTrue(store.isEmpty)

    store.recordOpen(itemKey: "app.bundle:a")
    let firstBoost = store.boost(forKey: "app.bundle:a")
    XCTAssertGreaterThan(firstBoost, 0)
    XCTAssertFalse(store.isEmpty)

    store.recordOpen(itemKey: "app.bundle:a")
    XCTAssertGreaterThan(store.boost(forKey: "app.bundle:a"), firstBoost)

    for key in ["app.bundle:b", "app.bundle:c", "app.bundle:d", "app.bundle:e"] {
      store.recordOpen(itemKey: key)
    }
    store.drain()

    let reloaded = try XCTUnwrap(FrecencyStore(configuration: config, fileURL: fileURL))
    XCTAssertEqual(reloaded.boosts().count, 3, "flush should trim persisted entries to maxEntries")
    XCTAssertGreaterThan(
      reloaded.boost(forKey: "app.bundle:a"), 0, "highest-score entry survives trim")
  }

  private static func stubSource(identifier: String) -> FlashSource {
    SimpleStubSource(identifier: identifier)
  }

  private final class SimpleStubSource: FlashSource {
    let identifier: String
    let priority = 0
    let capabilities: FlashSourceCapabilities = [.candidates]
    init(identifier: String) { self.identifier = identifier }
    func supports(_ context: AppContext) -> Bool { false }
    func discover(in context: AppContext) throws -> [JumpTarget] { [] }
  }

  private final class CountingLiveSource: FlashSource {
    let identifier: String
    let priority = 0
    let capabilities: FlashSourceCapabilities = [.candidates]
    let candidateSourceDescriptors: [CandidateSourceDescriptor]
    let servesLiveCandidates = true
    let liveCandidatesDependOnText: Bool
    private let sourceName: String
    var titles: [String] = []
    var delayMs: Int = 0
    private let replyLock = NSLock()
    private var _deferReplies = false
    var deferReplies: Bool {
      get { replyLock.withLock { _deferReplies } }
      set { replyLock.withLock { _deferReplies = newValue } }
    }
    private var pendingReplies: [() -> Void] = []
    private(set) var pulls = 0
    private(set) var scopedPulls: [Bool] = []

    func flushReplies() {
      let queued = replyLock.withLock { () -> [() -> Void] in
        _deferReplies = false
        let items = pendingReplies
        pendingReplies.removeAll()
        return items
      }
      for reply in queued { reply() }
    }

    init(id: String, sourceName: String, type: String, live: CandidateSourceLive) {
      self.identifier = "plugin:\(id)"
      self.sourceName = sourceName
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
      scopedPulls.append(explicitlyScoped)
      let rows = titles.map { title in
        CandidateFinder.prepare(
          Candidate(
            kind: .plugin("note"), sourceID: identifier, source: sourceName, title: title))
      }
      nonisolated(unsafe) let completion = completion
      let deferred = replyLock.withLock { () -> Bool in
        guard _deferReplies else { return false }
        pendingReplies.append {
          DispatchQueue.main.async { completion(rows) }
        }
        return true
      }
      if deferred {
        return
      }
      if delayMs > 0 {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
          completion(rows)
        }
      } else {
        DispatchQueue.main.async { completion(rows) }
      }
    }
  }
}

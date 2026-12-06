import AppKit
import FlashCore
import XCTest

@testable import flash

final class SourceCandidateTests: XCTestCase {
  func testFlashPriorityContractIsGeneralizedAndOrdered() {
    XCTAssertEqual(FlashPriority.allCases, [.low, .normal, .high, .important, .urgent])
    XCTAssertEqual(
      FlashPriority.allCases.map(\.rawValue),
      [
        "low", "normal", "high", "important", "urgent",
      ])
    XCTAssertLessThan(FlashPriority.low, .normal)
    XCTAssertLessThan(FlashPriority.normal, .high)
    XCTAssertLessThan(FlashPriority.high, .important)
    XCTAssertLessThan(FlashPriority.important, .urgent)
    XCTAssertFalse(FlashPriority.high.usesAccentHintStyle)
    XCTAssertTrue(FlashPriority.important.usesAccentHintStyle)
    XCTAssertTrue(FlashPriority.urgent.usesAccentHintStyle)
  }

  func testPrepareBuildsWordStartMaskFromTitleAndAliasTokens() throws {
    let prepared = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "AirPort Base Station Agent",
        subtitle: "app",
        bundleIdentifier: "com.apple.airport",
        searchAliases: "wifi router"))
    // Lower 26 bits are a–z first-letters across all tokens. AirPort →
    // 'a'; Base → 'b'; Station → 's'; Agent → 'a'; wifi → 'w'; router → 'r'.
    let bit: (Character) -> UInt64 = { ch in
      let v = ch.asciiValue!
      return v >= 97 && v <= 122 ? 1 << UInt64(v - 97) : 0
    }
    let expected = bit("a") | bit("b") | bit("s") | bit("w") | bit("r") | bit("c")
    // `c` because the source title contains "core.apps" — `core` is the
    // first token there.
    XCTAssertEqual(prepared.wordStartMask & expected, expected)
    // 'z' is not a word-start anywhere, so its bit must be unset.
    XCTAssertEqual(prepared.wordStartMask & bit("z"), 0)
  }

  func testShortQueryRejectsCandidateWithoutMatchingWordStart() {
    let memory = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "Memory Slot Utility",
        subtitle: "app",
        bundleIdentifier: ""))
    let inboxedMessage = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox",
        name: "Important inbox message",
        subtitle: "browser tab",
        bundleIdentifier: ""))
    // Query "m" matches a word-start in both. Both pass the gate.
    XCTAssertNotNil(CandidateFinder.score(query: "m", candidate: memory))
    XCTAssertNotNil(CandidateFinder.score(query: "m", candidate: inboxedMessage))
    // Query "z" matches a word-start in neither — gate trips for the
    // short query and `score` returns nil.
    XCTAssertNil(CandidateFinder.score(query: "z", candidate: memory))
    XCTAssertNil(CandidateFinder.score(query: "z", candidate: inboxedMessage))
  }

  func testLongQueryBypassesWordStartGate() {
    // "fox" doesn't start any word in "Firefox" but a 3-character query
    // must still surface this substring-only match — the gate is for
    // 1–2 char typeahead, not a hard contract for longer searches.
    let firefox = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox",
        name: "Firefox",
        subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox"))
    XCTAssertNotNil(CandidateFinder.score(query: "fox", candidate: firefox))
  }

  func testExactTitleMatchOutranksSourceOrFuzzyMatches() throws {
    let finder = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "Finder",
        subtitle: "app",
        bundleIdentifier: "com.apple.finder"))
    let firefox = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "finder",
        name: "Firefox Developer Edition",
        subtitle: "app",
        bundleIdentifier: "org.mozilla.firefoxdeveloperedition"))
    let tab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox",
        name: "Notes",
        subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox",
        url: URL(string: "https://docs.example.test/finder")))

    let finderScore = try XCTUnwrap(CandidateFinder.score(query: "finder", candidate: finder))
    let firefoxScore = try XCTUnwrap(CandidateFinder.score(query: "finder", candidate: firefox))
    let tabScore = try XCTUnwrap(CandidateFinder.score(query: "finder", candidate: tab))

    XCTAssertGreaterThan(finderScore, firefoxScore)
    XCTAssertGreaterThan(finderScore, tabScore)
  }

  func testSourceLabelMatchOutranksUnrelatedExactTitleMatches() throws {
    let tmuxWindow = CandidateFinder.prepare(
      candidate(
        kind: .plugin("tmux_window"),
        source: "tmux.windows",
        name: ".dotfiles",
        subtitle: "scratch:1 · zsh · ~/.dotfiles",
        bundleIdentifier: "",
        pid: 4242,
        isLocation: true))
    let processA = CandidateFinder.prepare(
      candidate(
        kind: .plugin("process"),
        source: "processes.processes",
        name: "tmux",
        subtitle: "process",
        bundleIdentifier: "",
        pid: 101))
    let processB = CandidateFinder.prepare(
      candidate(
        kind: .plugin("process"),
        source: "processes.processes",
        name: "tmux",
        subtitle: "process",
        bundleIdentifier: "",
        pid: 102))

    // Naming a source is a deliberate hit on its rows: it ranks in the
    // `.exact` tier beside a literal exact title, scoring just below it so an
    // app named like a source still wins inside one band. Across bands the
    // location rows lead the hidden `processes` source.
    let tmuxScore = try XCTUnwrap(CandidateFinder.score(query: "tmux", candidate: tmuxWindow))
    let processScore = try XCTUnwrap(CandidateFinder.score(query: "tmux", candidate: processA))
    XCTAssertEqual(CandidateFinder.tier(query: "tmux", candidate: tmuxWindow), .exact)
    XCTAssertEqual(CandidateFinder.tier(query: "tmux", candidate: processA), .exact)
    XCTAssertLessThan(tmuxScore, processScore)

    let sorted = CandidateFinder.sortedMatches([
      CandidateMatch(candidate: processA, score: processScore, tier: .exact),
      CandidateMatch(candidate: processB, score: processScore, tier: .exact),
      CandidateMatch(candidate: tmuxWindow, score: tmuxScore, tier: .exact),
    ])
    XCTAssertEqual(sorted.first?.candidate.source, "tmux.windows")
  }

  func testAliveCandidatesSortBeforeDeadCandidatesForOpenResults() {
    let dead = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "Alpha",
        subtitle: "app",
        bundleIdentifier: "com.example.alpha",
        pid: nil))
    let alive = CandidateFinder.prepare(
      candidate(
        kind: .plugin("tmux_window"),
        source: "tmux",
        name: "Zulu",
        subtitle: "tmux window",
        bundleIdentifier: "",
        pid: 123,
        isLocation: true))

    let sorted = CandidateFinder.sortedMatches([
      CandidateMatch(candidate: dead, score: 0),
      CandidateMatch(candidate: alive, score: 0),
    ])

    XCTAssertEqual(sorted.map(\.candidate.title), ["Zulu", "Alpha"])
  }

  func testStrongerMatchWinsWithinOneTierAndSource() throws {
    // Rows with the same tier and source precedence (here: two running apps,
    // both prefix hits) are ordered by match score.
    let shortPrefix = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "Finder Pro",
        subtitle: "app",
        bundleIdentifier: "com.example.finderpro",
        pid: 456))
    let longPrefix = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "Finder notes",
        subtitle: "app",
        bundleIdentifier: "com.example.findernotes",
        pid: 123))

    let shortScore = try XCTUnwrap(CandidateFinder.score(query: "finder", candidate: shortPrefix))
    let longScore = try XCTUnwrap(CandidateFinder.score(query: "finder", candidate: longPrefix))

    let sorted = CandidateFinder.sortedMatches([
      CandidateMatch(candidate: shortPrefix, score: shortScore),
      CandidateMatch(candidate: longPrefix, score: longScore),
    ])

    // Whichever candidate scores higher comes first.
    let expectedFirst = shortScore >= longScore ? "Finder Pro" : "Finder notes"
    XCTAssertEqual(sorted.first?.candidate.title, expectedFirst)
  }

  func testNamePrefixOutranksWordHitAcrossSources() throws {
    // `mes` is a prefix of the app's own name but only starts a word inside
    // the tab title: the prefix tier leads whatever the sources weigh.
    let messagesApp = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "Messages",
        subtitle: "app",
        bundleIdentifier: "com.apple.mobilesms",
        pid: 4242))
    let browserTab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox",
        name: "Important message inbox",
        subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox",
        pid: 9876,
        url: URL(string: "https://mail.example.test/"),
        isLocation: true))

    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    let matches = CandidateFinder.scoreMatches(
      pool: [browserTab, messagesApp], normalizedQuery: "mes", fuzzyScore: fuzzy,
      allowParallel: false)
    XCTAssertEqual(matches.map(\.tier), [.word, .prefix])
    let sorted = CandidateFinder.sortedMatches(matches, precedence: bundledPrecedence)
    XCTAssertEqual(sorted.map(\.candidate.title), ["Messages", "Important message inbox"])
  }

  func testExactTabTitleOutranksPartialAppMatchesWhateverTheSourceWeight() {
    // The reported case: the user types a Firefox tab's title and several
    // apps match it partially. The exact name hit must lead even though the
    // app source is weighted above tabs and installed apps used to form a
    // strict category above browser tabs.
    let tab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"), source: "firefox.tabs", name: "Extract",
        subtitle: "browser tab", bundleIdentifier: "org.mozilla.firefox", pid: 9876,
        url: URL(string: "https://analytics.example.test/extract"), isLocation: true))
    let apps = [
      ("Extractor Pro", pid_t(1)), ("Text Extraction", nil), ("Exact Audio Copy", nil),
      ("Excalidraw", pid_t(4)),
    ].map { name, pid in
      CandidateFinder.prepare(
        candidate(
          kind: .app, source: "core.apps", name: name, subtitle: "app",
          bundleIdentifier: "com.example.\(name.lowercased())", pid: pid))
    }
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    let matches = CandidateFinder.scoreMatches(
      pool: apps + [tab], normalizedQuery: "extract", fuzzyScore: fuzzy, allowParallel: false)
    XCTAssertEqual(matches.first { $0.candidate.title == "Extract" }?.tier, .exact)
    let sorted = CandidateFinder.sortedMatches(matches, precedence: bundledPrecedence)
    XCTAssertEqual(sorted.first?.candidate.title, "Extract")
    // Within the remaining partial hits the tiers still order prefix (`Extractor
    // Pro`) before word (`Text Extraction`) before fuzzy.
    XCTAssertEqual(
      Array(sorted.dropFirst().prefix(2).map(\.candidate.title)),
      ["Extractor Pro", "Text Extraction"])
  }

  func testTabMatchedByWordInsideTitleOutranksFuzzyAppHits() {
    // The query is a word inside the tab title, not its prefix: still a name
    // hit (`.word`), still ahead of apps the fuzzy ladder merely tolerates.
    let tab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"), source: "firefox.tabs",
        name: "Analytics – Extract events", subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox", pid: 9876,
        url: URL(string: "https://analytics.example.test/extract"), isLocation: true))
    let app = CandidateFinder.prepare(
      candidate(
        kind: .app, source: "core.apps", name: "Excalidraw", subtitle: "app",
        bundleIdentifier: "com.example.excalidraw", pid: 4))
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    let matches = CandidateFinder.scoreMatches(
      pool: [app, tab], normalizedQuery: "extract", fuzzyScore: fuzzy, allowParallel: false)
    let sorted = CandidateFinder.sortedMatches(matches, precedence: bundledPrecedence)
    XCTAssertEqual(sorted.first?.candidate.title, "Analytics – Extract events")
    XCTAssertEqual(sorted.first?.tier, .word)
  }

  func testMultiWordQueryMatchesTitleWordsInAnyOrder() throws {
    let tab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"), source: "firefox.tabs",
        name: "GitHub - aymericbeaumet/flash", subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox", pid: 9876,
        url: URL(string: "https://github.com/aymericbeaumet/flash"), isLocation: true))
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    let reversed = try XCTUnwrap(
      CandidateFinder.evaluate(
        normalizedQuery: NormalModeDispatcher.normalizedSearchText("flash github"),
        candidate: tab, fuzzyScore: fuzzy))
    XCTAssertEqual(reversed.tier, .word)
    // Word prefixes are enough: the user types the words they remember.
    let prefixes = try XCTUnwrap(
      CandidateFinder.evaluate(
        normalizedQuery: NormalModeDispatcher.normalizedSearchText("fla git"),
        candidate: tab, fuzzyScore: fuzzy))
    XCTAssertEqual(prefixes.tier, .word)
    // A word that is nowhere in the name cannot be covered by the title; the
    // URL still covers it, as a secondary (`.none`) hit that beats fuzzy noise.
    let secondary = try XCTUnwrap(
      CandidateFinder.evaluate(
        normalizedQuery: NormalModeDispatcher.normalizedSearchText("flash com"),
        candidate: tab, fuzzyScore: fuzzy))
    XCTAssertEqual(secondary.tier, .none)
    XCTAssertGreaterThanOrEqual(secondary.score, 5_200)
    XCTAssertNil(
      CandidateFinder.evaluate(
        normalizedQuery: NormalModeDispatcher.normalizedSearchText("flash zebra"),
        candidate: tab, fuzzyScore: fuzzy))
    // The incremental cache relies on a longer query never matching a row the
    // shorter one rejected.
    XCTAssertNotNil(
      CandidateFinder.evaluate(
        normalizedQuery: NormalModeDispatcher.normalizedSearchText("flash gi"),
        candidate: tab, fuzzyScore: fuzzy))
  }

  func testWordPrefixOutranksContainsAcrossWordBoundary() throws {
    // "mes" matching the start of the word "Messages" in "iOS Messages"
    // (word-prefix, +1500) beats a generic mid-word substring hit
    // (+800).
    let iosMessages = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "iOS Messages",
        subtitle: "app",
        bundleIdentifier: "com.example.iosmessages",
        pid: 1111))
    let irrelevantMidword = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "Compresso",  // contains "mes" but mid-word
        subtitle: "app",
        bundleIdentifier: "com.example.compresso",
        pid: 2222))

    let wordScore = try XCTUnwrap(CandidateFinder.score(query: "mes", candidate: iosMessages))
    let midScore = try XCTUnwrap(CandidateFinder.score(query: "mes", candidate: irrelevantMidword))
    XCTAssertGreaterThan(wordScore, midScore)
  }

  func testLocationScoreTiesUseStableCandidateKeys() {
    let firefoxTab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox",
        name: "agentic",
        subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox",
        pid: 4242,
        url: URL(string: "https://example.test/agentic"),
        isLocation: true))
    let safariTab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "safari",
        name: "agentic",
        subtitle: "browser tab",
        bundleIdentifier: "com.apple.Safari",
        pid: 4243,
        url: URL(string: "https://example.test/agentic"),
        isLocation: true))

    // Same category, exact score tie: fall back to the stable composite key.
    let sorted = CandidateFinder.sortedMatches([
      CandidateMatch(candidate: safariTab, score: 10_120),
      CandidateMatch(candidate: firefoxTab, score: 10_120),
    ])
    XCTAssertEqual(sorted.map(\.candidate.source), ["firefox", "safari"])
  }

  func testSourcePrecedenceOrdersRowsOnlyInsideOneMatchTier() {
    // Source precedence (bundled `sources[].priority`, config overrides) is
    // strict inside a tier — tmux windows lead tabs when both are prefix
    // hits — and powerless across tiers: an exact tab title beats a tmux
    // window the query merely touches through its subtitle.
    let browserTab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox.tabs",
        name: "agentic",
        subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox",
        pid: 4242,
        url: URL(string: "https://example.test/agentic"),
        isLocation: true))
    let tmuxWindow = CandidateFinder.prepare(
      candidate(
        kind: .plugin("tmux_window"),
        source: "tmux.windows",
        name: "flash",
        subtitle: "scratch:1 · agentic · ~/workspace/flash",
        bundleIdentifier: "",
        pid: 4242,
        isLocation: true))

    let crossTier = CandidateFinder.sortedMatches(
      [
        CandidateMatch(candidate: tmuxWindow, score: 16_000, tier: .none),
        CandidateMatch(candidate: browserTab, score: 10_120, tier: .exact),
      ], precedence: bundledPrecedence)
    XCTAssertEqual(crossTier.map(\.candidate.source), ["firefox.tabs", "tmux.windows"])

    let sameTier = CandidateFinder.sortedMatches(
      [
        CandidateMatch(candidate: browserTab, score: 14_000, tier: .prefix),
        CandidateMatch(candidate: tmuxWindow, score: 10_120, tier: .prefix),
      ], precedence: bundledPrecedence)
    XCTAssertEqual(sameTier.map(\.candidate.source), ["tmux.windows", "firefox.tabs"])
  }

  func testFlashlightOrderBangThenSourcePrecedenceThenRest() {
    // Bangs remain the top command surface. With no name hit anywhere (empty
    // query), generalized locations follow by source precedence: the bundled
    // manifests weigh tmux windows (`important`) above running apps and open
    // tabs (`high` + alive), then installed apps, then other locations.
    // Hidden non-location sources sort below and are filtered from the live
    // default pool unless the user types `@source`.
    let bang = CandidateFinder.prepare(
      candidate(
        kind: .plugin("bang"), source: "bang", name: "z-bang",
        subtitle: "bang", bundleIdentifier: "", pid: nil))
    let tmux = CandidateFinder.prepare(
      candidate(
        kind: .plugin("tmux_window"), source: "tmux.windows", name: "z-tmux",
        subtitle: "tmux window", bundleIdentifier: "", pid: nil,
        isLocation: true))
    let tab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"), source: "firefox.tabs", name: "z-tab",
        subtitle: "browser tab", bundleIdentifier: "org.mozilla.firefox", pid: 4242,
        isLocation: true))
    let activeApp = CandidateFinder.prepare(
      candidate(
        kind: .app, source: "core.apps", name: "z-active",
        subtitle: "app", bundleIdentifier: "com.example.active", pid: 4242))
    let inactiveApp = CandidateFinder.prepare(
      candidate(
        kind: .app, source: "core.apps", name: "z-inactive",
        subtitle: "app", bundleIdentifier: "com.example.inactive", pid: nil))
    let pluginLocation = CandidateFinder.prepare(
      candidate(
        kind: .plugin("project"), source: "projects.locations", name: "z-location",
        subtitle: "project location", bundleIdentifier: "", pid: nil,
        isLocation: true))
    let note = CandidateFinder.prepare(
      candidate(
        kind: .plugin("note"), source: "notes", name: "z-note",
        subtitle: "note", bundleIdentifier: "", pid: nil))

    let sorted = CandidateFinder.sortedMatches(
      [
        CandidateMatch(candidate: note, score: 0),
        CandidateMatch(candidate: inactiveApp, score: 0),
        CandidateMatch(candidate: activeApp, score: 0),
        CandidateMatch(candidate: tab, score: 0),
        CandidateMatch(candidate: tmux, score: 0),
        CandidateMatch(candidate: pluginLocation, score: 0),
        CandidateMatch(candidate: bang, score: 0),
      ], precedence: bundledPrecedence)

    XCTAssertEqual(
      sorted.map(\.candidate.title),
      ["z-bang", "z-tmux", "z-active", "z-tab", "z-inactive", "z-location", "z-note"])
  }

  func testNamePrefixOutranksWordHitDespiteSourcePrecedence() throws {
    let safariApp = CandidateFinder.prepare(
      candidate(
        kind: .app, source: "core.apps", name: "Safari",
        subtitle: "app", bundleIdentifier: "com.apple.Safari", pid: 4242))
    // The tmux window only has the query as a later word of its name.
    let tmuxWindow = CandidateFinder.prepare(
      candidate(
        kind: .plugin("tmux_window"), source: "tmux.windows", name: "logs safari",
        subtitle: "tmux window", bundleIdentifier: "", pid: 4242,
        isLocation: true))

    // No query: source precedence keeps the tmux window above the app.
    let banded = CandidateFinder.sortedMatches(
      [
        CandidateMatch(candidate: safariApp, score: 14_000),
        CandidateMatch(candidate: tmuxWindow, score: 12_000),
      ], precedence: bundledPrecedence)
    XCTAssertEqual(banded.map(\.candidate.source), ["tmux.windows", "core.apps"])

    // Typing `safa` — a full-string prefix of the app's own name, a word
    // start inside the window's — lifts Safari.app above the tmux window.
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    let matches = CandidateFinder.scoreMatches(
      pool: [tmuxWindow, safariApp], normalizedQuery: "safa", fuzzyScore: fuzzy,
      allowParallel: false)
    XCTAssertEqual(matches.map(\.tier), [.word, .prefix])
    let prefixed = CandidateFinder.sortedMatches(matches, precedence: bundledPrecedence)
    XCTAssertEqual(prefixed.map(\.candidate.source), ["core.apps", "tmux.windows"])
  }

  func testDefaultFlashlightVisibilityIncludesAllSourcesAndExcludesSyntheticRows() {
    let tmux = candidate(
      kind: .plugin("tmux_window"), source: "tmux.windows", name: "flash",
      subtitle: "tmux window", bundleIdentifier: "", isLocation: true)
    let tab = candidate(
      kind: .plugin("browser_tab"), source: "firefox.tabs", name: "Gmail",
      subtitle: "browser tab", bundleIdentifier: "org.mozilla.firefox", isLocation: true)
    let app = candidate(
      kind: .app, source: "core.apps", name: "Safari",
      subtitle: "app", bundleIdentifier: "com.apple.Safari")
    let pluginLocation = candidate(
      kind: .plugin("project"), source: "projects.locations", name: "Flash",
      subtitle: "project location", bundleIdentifier: "", isLocation: true)
    let note = candidate(
      kind: .plugin("note"), source: "notes.notes", name: "shopping",
      subtitle: "note", bundleIdentifier: "")
    let emoji = candidate(
      kind: .plugin("emoji"), source: "emojis.glyphs", name: "🔥 fire",
      subtitle: "emoji", bundleIdentifier: "")
    let bang = candidate(
      kind: CandidateFinder.bangKind, source: "searchproviders.bangs", name: "!g",
      subtitle: "Google", bundleIdentifier: "")
    let source = CandidateFinder.sourceCompletionCandidate(type: "notes", providers: [])

    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(tmux))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(tab))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(app))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(pluginLocation))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(note))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(emoji))
    XCTAssertFalse(CandidateFinder.isDefaultFlashlightCandidate(bang))
    XCTAssertFalse(CandidateFinder.isDefaultFlashlightCandidate(source))

    // Sources declaring `defaultPool: false` (such as `@emojis` and `@menus`)
    // stay out of bare flashlight even when a user configures a precedence weight.
    let scopedTable = CandidateFinder.PrecedenceTable(
      sources: [
        CandidateSourceDescriptor(name: "core.apps", type: "apps", kind: .locations),
        CandidateSourceDescriptor(
          name: "emojis.glyphs", type: "emojis", kind: .standard, defaultPool: false),
        CandidateSourceDescriptor(
          name: "menus.items", type: "menus", kind: .standard, live: .perScope, defaultPool: false),
      ],
      overrides: ["emojis.glyphs": 500],
      aliveBonus: 0)
    let menu = candidate(
      kind: .plugin("menu"), source: "menus.items", name: "File › Export",
      subtitle: "menu", bundleIdentifier: "")
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(app, precedence: scopedTable))
    XCTAssertFalse(CandidateFinder.isDefaultFlashlightCandidate(emoji, precedence: scopedTable))
    XCTAssertFalse(CandidateFinder.isDefaultFlashlightCandidate(menu, precedence: scopedTable))
  }

  func testRunningAppOutranksInstalledAppOnlyInsideOneTier() {
    // The alive bonus is strict between running and installed apps inside a
    // tier: the running app leads even against a higher-scoring installed
    // app. A better name tier for the installed app (`system` is its prefix,
    // the running app only matches through secondary text) puts it on top.
    let deadExact = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "System Settings",
        subtitle: "app",
        bundleIdentifier: "com.apple.systempreferences",
        pid: nil))
    let aliveWeak = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "Messages",
        subtitle: "app",
        bundleIdentifier: "com.apple.MobileSMS",
        pid: 123))

    let sameTier = CandidateFinder.sortedMatches([
      CandidateMatch(candidate: aliveWeak, score: 10_000, tier: .contains),
      CandidateMatch(candidate: deadExact, score: 11_000, tier: .contains),
    ])
    XCTAssertEqual(sameTier.map(\.candidate.title), ["Messages", "System Settings"])

    let prefixed = CandidateFinder.sortedMatches([
      CandidateMatch(candidate: aliveWeak, score: 10_000, tier: .none),
      CandidateMatch(candidate: deadExact, score: 11_000, tier: .prefix),
    ])
    XCTAssertEqual(prefixed.map(\.candidate.title), ["System Settings", "Messages"])
  }

  func testAliasHitsRankLikeTitleHits() {
    // An exact alias is a deliberate hit: it promotes the aliased row above
    // heavier sources, preserving the alias tier's meaning. An alias prefix
    // is a prefix hit like any other, so it ties with a title prefix and the
    // source precedence (here the alive tmux window) decides.
    // Title deliberately does not start with the alias, so the promotion
    // can only come from the alias itself.
    let browserApp = CandidateFinder.prepare(
      candidate(
        kind: .app, source: "core.apps", name: "Mozilla Browser",
        subtitle: "app", bundleIdentifier: "org.mozilla.firefox", pid: nil,
        searchAliases: "ff web"))
    let tmuxWindow = CandidateFinder.prepare(
      candidate(
        kind: .plugin("tmux_window"), source: "tmux", name: "flash frontend",
        subtitle: "tmux window", bundleIdentifier: "", pid: 4242,
        isLocation: true))

    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    let exact = CandidateFinder.scoreMatches(
      pool: [tmuxWindow, browserApp], normalizedQuery: "ff", fuzzyScore: fuzzy,
      allowParallel: false)
    XCTAssertEqual(exact.map(\.tier), [.none, .exact])
    let aliased = CandidateFinder.sortedMatches(exact)
    XCTAssertEqual(aliased.map(\.candidate.source), ["core.apps", "tmux"])

    // `f` is a prefix of the alias `ff` and of the window's own name: same
    // tier, and the alive tmux window's precedence keeps it on top.
    let prefix = CandidateFinder.scoreMatches(
      pool: [tmuxWindow, browserApp], normalizedQuery: "f", fuzzyScore: fuzzy,
      allowParallel: false)
    XCTAssertEqual(prefix.map(\.tier), [.prefix, .prefix])
    let aliasPrefixOnly = CandidateFinder.sortedMatches(prefix)
    XCTAssertEqual(aliasPrefixOnly.map(\.candidate.source), ["tmux", "core.apps"])
  }

  func testEmojiKeywordsBroadenRecallWithoutOutrankingNamesOrSubstrings() {
    // Semantic keywords live on `.keyword`: strictly below title/alias hits
    // (`.exact`, `.prefix`, `.word`) and strictly above mid-word `.contains`
    // substrings and fuzzy noise. Keywords never mid-word match (`unhappy` for
    // `happy`, `breakfast` for `fast`), while multi-word queries can combine
    // title, alias and keyword words (`sad cat` → `😿`).
    func emoji(
      _ title: String, payload: String, aliases: String = "", keywords: String = "",
      priority: FlashPriority = .normal
    ) -> Candidate {
      CandidateFinder.prepare(
        candidate(
          kind: .plugin("emoji"), source: "emojis.glyphs", name: title,
          subtitle: "emoji", bundleIdentifier: "", sourcePayload: payload,
          searchAliases: aliases, searchKeywords: keywords, priority: priority))
    }
    let pool = [
      emoji(
        "🍹 tropical drink", payload: "🍹",
        aliases: "tropical_drink",
        keywords: "alcohol|bar|booze|cocktail|party|tropics"),
      emoji("🥳 partying face", payload: "🥳", aliases: "partying_face party"),
      emoji("👎 thumbs down", payload: "👎", aliases: "thumbsdown -1 thumb_down"),
      emoji("🤷 person shrugging", payload: "🤷", aliases: "shrug idk", keywords: "dunno|whatever"),
      emoji(
        "🎉 party popper", payload: "🎉",
        aliases: "tada party celebrate",
        keywords: "awesome|excited|hooray|woohoo"),
      emoji("👍 thumbs up", payload: "👍", aliases: "thumbsup +1 yes thumb_up like good"),
      emoji("❤️ red heart", payload: "❤️", aliases: "heart love red_heart", priority: .high),
      emoji("🧡 orange heart", payload: "🧡", aliases: "orange_heart"),
      emoji("🫶 heart hands", payload: "🫶", aliases: "heart_hands", keywords: "love|care"),
      emoji("😄 grinning face with smiling eyes", payload: "😄", aliases: "smile happy"),
      emoji(
        "😊 smiling face with smiling eyes", payload: "😊", aliases: "blush", keywords: "happy|warm"),
      emoji("😠 angry face", payload: "😠", aliases: "angry mad", keywords: "unhappy|upset"),
      emoji("🙄 face with rolling eyes", payload: "🙄", aliases: "roll_eyes", keywords: "eyeroll"),
      emoji("🙆 person gesturing OK", payload: "🙆", aliases: "ok", keywords: "yes|agree"),
      emoji("😿 crying cat", payload: "😿", keywords: "sad|cry|tear"),
      emoji("😳 flushed face", payload: "😳", keywords: "embarrassed|blush|shy"),
    ]
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    func ranked(_ query: String) -> [(payload: String, tier: CandidateFinder.MatchTier)] {
      CandidateFinder.sortedMatches(
        CandidateFinder.scoreMatches(
          pool: pool, normalizedQuery: query, fuzzyScore: fuzzy, allowParallel: false)
      ).map { ($0.candidate.sourcePayload ?? "", $0.tier) }
    }

    let thumbs = ranked("thumbs")
    XCTAssertEqual(thumbs.prefix(2).map(\.payload), ["👍", "👎"])
    XCTAssertEqual(thumbs.prefix(2).map(\.tier), [.prefix, .prefix])

    // Keyword-only hit (`hooray`) lands on `.keyword`.
    XCTAssertEqual(ranked("hooray").map(\.payload), ["🎉"])
    XCTAssertEqual(ranked("hooray").map(\.tier), [.keyword])
    XCTAssertEqual(ranked("idk").first?.payload, "🤷")
    XCTAssertEqual(ranked("idk").first?.tier, .exact)

    // `party` keeps 🎉 and 🥳 (`.exact`) ahead of 🍹, which is still found on `.keyword`.
    let party = ranked("party")
    XCTAssertEqual(Set(party.prefix(2).map(\.payload)), ["🎉", "🥳"])
    XCTAssertEqual(party.prefix(2).map(\.tier), [.exact, .exact])
    XCTAssertEqual(party.dropFirst(2).first?.payload, "🍹")
    XCTAssertEqual(party.dropFirst(2).first?.tier, .keyword)

    // Compound aliases stay phrases: `heart` hits ❤️ `.exact`, 🫶 `.prefix`, 🧡 `.word`.
    let heart = ranked("heart")
    XCTAssertEqual(heart.first?.payload, "❤️")
    XCTAssertEqual(heart.first?.tier, .exact)
    XCTAssertEqual(heart.first(where: { $0.payload == "🫶" })?.tier, .prefix)
    XCTAssertEqual(heart.first(where: { $0.payload == "🧡" })?.tier, .word)

    // `happy` hits 😄 (`.exact`) and 😊 (`.keyword`), while `unhappy` on 😠
    // never matches at all.
    let happy = ranked("happy")
    XCTAssertEqual(happy.prefix(2).map(\.payload), ["😄", "😊"])
    XCTAssertEqual(happy.prefix(2).map(\.tier), [.exact, .keyword])
    XCTAssertNil(happy.first(where: { $0.payload == "😠" }))

    // `yes` puts 👍 (`.exact`) and 🙆 (`.keyword`) ahead of 🙄 (`eyes` `.contains`).
    let yes = ranked("yes")
    XCTAssertEqual(yes.prefix(2).map(\.payload), ["👍", "🙆"])
    XCTAssertEqual(yes.prefix(2).map(\.tier), [.exact, .keyword])
    XCTAssertEqual(yes.first(where: { $0.payload == "🙄" })?.tier, .contains)

    // Multi-word semantic cover combines title (`cat`) and keyword (`sad`).
    let sadCat = ranked("sad cat")
    XCTAssertEqual(sadCat.first?.payload, "😿")
    XCTAssertEqual(sadCat.first?.tier, .keyword)

    // Typo tolerance still recovers a misspelled keyword at `.none`.
    let typo = ranked("embarased")
    XCTAssertEqual(typo.first?.payload, "😳")
    XCTAssertEqual(typo.first?.tier, CandidateFinder.MatchTier.none)
  }

  func testBangCandidatesAlwaysWinEvenAgainstStrongerNonBangScores() {
    // The one strict band: a registered bang must surface above every
    // non-bang candidate, however well it scores. A typed `!yt` means
    // dispatch; we never bury it under a Messages-app exact match.
    let bang = CandidateFinder.prepare(
      candidate(
        kind: .plugin("bang"), source: "bang", name: "!yt",
        subtitle: "youtube search", bundleIdentifier: "", pid: nil))
    let strongApp = CandidateFinder.prepare(
      candidate(
        kind: .app, source: "core.apps", name: "YouTube",
        subtitle: "app", bundleIdentifier: "com.example.youtube", pid: 42))

    let sorted = CandidateFinder.sortedMatches([
      CandidateMatch(candidate: strongApp, score: 50_000),
      CandidateMatch(candidate: bang, score: 100),
    ])

    XCTAssertEqual(sorted.map(\.candidate.title), ["!yt", "YouTube"])
  }

  func testOpenCandidateScoringMatchesURL() throws {
    let tab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox",
        name: "Inbox",
        subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox",
        pid: 123,
        url: URL(string: "https://gmail.com/mail/u/0/#inbox")))

    XCTAssertNotNil(CandidateFinder.score(query: "gmail", candidate: tab))
    XCTAssertNotNil(CandidateFinder.score(query: "gmail.com", candidate: tab))
  }

  func testOpenCandidateScoringMatchesBrowserTabTitleDomainAlias() throws {
    let tab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox",
        name: "Gmail",
        subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox",
        pid: 123,
        url: URL(string: "https://mail.google.com/mail/u/0/#inbox")))

    XCTAssertNotNil(CandidateFinder.score(query: "gmail.com", candidate: tab))
  }

  func testOpenCandidateScoringMatchesBrowserTabURLAliasWithoutTitleMatch() throws {
    let tab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox",
        name: "Inbox - aymeric@example.com - Mail",
        subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox",
        pid: 123,
        url: URL(string: "https://mail.google.com/mail/u/0/#inbox"),
        isLocation: true))

    XCTAssertNotNil(CandidateFinder.score(query: "gmail.com", candidate: tab))
  }

  func testAppCandidateScoringIgnoresCommonFilePathPrefixes() throws {
    let messages = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "Messages",
        subtitle: "app",
        bundleIdentifier: "com.apple.MobileSMS",
        url: URL(fileURLWithPath: "/System/Applications/Messages.app")))
    let settings = CandidateFinder.prepare(
      candidate(
        kind: .app,
        source: "core.apps",
        name: "System Settings",
        subtitle: "app",
        bundleIdentifier: "com.apple.systempreferences",
        url: URL(fileURLWithPath: "/System/Applications/System Settings.app")))

    XCTAssertNil(CandidateFinder.score(query: "settings", candidate: messages))
    XCTAssertNotNil(CandidateFinder.score(query: "settings", candidate: settings))
  }

  func testApplicationSourceCanResolveFinderFromCoreServices() throws {
    let source = ApplicationSource()
    let finder = try XCTUnwrap(
      source.candidate(
        matching: "Finder",
        in: FlashSourceEnvironment(runningApplications: [])))

    XCTAssertEqual(finder.title, "Finder")
    XCTAssertEqual(finder.bundleIdentifier, "com.apple.finder")
    XCTAssertEqual(finder.url?.isFileURL, true)
    XCTAssertTrue(finder.url?.path.hasPrefix("/") ?? false)
  }

  func testApplicationSourceSystemSettingsCandidateHasOpenableFileURL() throws {
    let expectedURL = URL(fileURLWithPath: "/System/Applications/System Settings.app")
    guard FileManager.default.fileExists(atPath: expectedURL.path) else {
      throw XCTSkip("System Settings.app is not present at the standard macOS path")
    }
    let source = ApplicationSource()
    let settings = try XCTUnwrap(
      source.candidate(
        matching: "System Settings",
        in: FlashSourceEnvironment(runningApplications: [])))

    XCTAssertEqual(settings.title, "System Settings")
    XCTAssertEqual(settings.bundleIdentifier, "com.apple.systempreferences")
    XCTAssertEqual(settings.url?.isFileURL, true)
    XCTAssertEqual(settings.url?.standardizedFileURL.path, expectedURL.standardizedFileURL.path)
    XCTAssertTrue(settings.url?.absoluteString.hasPrefix("file://") ?? false)
  }

  func testApplicationSourceInitialPrewarmDoesNotBlockMemoryOnlyGather() {
    let scanStarted = expectation(description: "installed app scan started")
    let releaseScan = DispatchSemaphore(value: 0)
    let installed = Candidate(
      kind: .app,
      sourceID: "core.apps",
      source: "core.apps",
      title: "Indexed App",
      subtitle: "app",
      bundleIdentifier: "test.indexed",
      url: URL(fileURLWithPath: "/Applications/Indexed App.app"))
    let source = ApplicationSource(
      installedAppScanner: {
        XCTAssertFalse(Thread.isMainThread)
        scanStarted.fulfill()
        releaseScan.wait()
        return [installed]
      },
      watchesApplicationDirectories: false)
    wait(for: [scanStarted], timeout: 1)

    let started = CFAbsoluteTimeGetCurrent()
    let beforeIndex = source.candidates(
      in: FlashSourceEnvironment(runningApplications: []),
      scope: .all)
    let elapsed = CFAbsoluteTimeGetCurrent() - started
    XCTAssertTrue(beforeIndex.isEmpty)
    XCTAssertLessThan(elapsed, 0.05)

    releaseScan.signal()
  }

  func testApplicationSourcePrewarmAtomicallyPublishesInstalledSnapshot() {
    let installed = Candidate(
      kind: .app,
      sourceID: "core.apps",
      source: "core.apps",
      title: "Indexed App",
      subtitle: "app",
      bundleIdentifier: "test.indexed",
      url: URL(fileURLWithPath: "/Applications/Indexed App.app"))
    let source = ApplicationSource(
      installedAppScanner: { [installed] },
      watchesApplicationDirectories: false,
      automaticallyPrewarms: false)
    let indexed = expectation(description: "installed snapshot published")

    XCTAssertTrue(
      source.candidates(
        in: FlashSourceEnvironment(runningApplications: []),
        scope: .all
      ).isEmpty)
    source.prewarmInstalledApps {
      indexed.fulfill()
    }
    wait(for: [indexed], timeout: 1)

    let candidates = source.candidates(
      in: FlashSourceEnvironment(runningApplications: []),
      scope: .all)
    XCTAssertEqual(candidates.map(\.title), ["Indexed App"])
    XCTAssertEqual(candidates.first?.normalizedScoringFields.title, "indexed app")
    XCTAssertFalse(candidates.first?.sortKey.isEmpty ?? true)
  }

  func testBrowserTabDisplayTitleIncludesSourceTitleAndURL() throws {
    // The browser tab discovery now lives in `Plugins/browsers` —
    // this test still exercises the host's candidate-prep
    // path (display title formatting, search-text normalisation) by
    // building the same `Candidate` shape the plugins emit.
    let candidate = Candidate(
      kind: .plugin("browser_tab"),
      sourceID: "safari-tabs",
      source: "safari",
      pid: DummyRunningApplication.app.processIdentifier,
      title: "Inbox",
      subtitle: "browser tab",
      bundleIdentifier: DummyRunningApplication.app.bundleIdentifier ?? "",
      url: URL(string: "https://mail.example.test/inbox"),
      isLocation: true)
    let prepared = CandidateFinder.prepare(candidate)

    XCTAssertEqual(prepared.displayTitle, "[safari] Inbox · https://mail.example.test/inbox")
    XCTAssertTrue(prepared.normalizedSearchText.contains("safari"))
    XCTAssertTrue(prepared.normalizedSearchText.contains("mail"))
    XCTAssertTrue(prepared.normalizedSearchText.contains("example"))
  }

  func testPrefilterNeverRejectsAScoringCandidate() {
    // Soundness guard for the presence-mask prefilter: it must keep
    // every candidate the full scorer would accept, or results silently
    // vanish from the flashlight. The query set mixes exact, prefix,
    // subsequence, and typo'd spellings to exercise each scoring tier.
    let candidates = [
      candidate(
        kind: .app, source: "core.apps", name: "Finder", subtitle: "app",
        bundleIdentifier: "com.apple.finder"),
      candidate(
        kind: .app, source: "core.apps", name: "Messages", subtitle: "app",
        bundleIdentifier: "com.apple.MobileSMS"),
      candidate(
        kind: .plugin("browser_tab"), source: "firefox", name: "GitHub - flash",
        subtitle: "browser tab", bundleIdentifier: "org.mozilla.firefox",
        url: URL(string: "https://github.com/aymericbeaumet/flash")),
      candidate(
        kind: .plugin("tmux_window"), source: "tmux", name: "vim editor",
        subtitle: "tmux window", bundleIdentifier: ""),
      candidate(
        kind: .plugin("emoji"), source: "emoji", name: "fire", subtitle: "emoji",
        bundleIdentifier: ""),
      candidate(
        kind: .plugin("note"), source: "notes",
        name: "https://news.example.test/article-42", subtitle: "note",
        bundleIdentifier: ""),
    ].map { CandidateFinder.prepare($0) }

    let queries = [
      "f", "fi", "fir", "fire", "finder", "fnider", "mesages", "msg", "git",
      "github", "gthub", "vim", "editr", "news", "example", "42", "zzz", "xqv",
      "mes", "fox", "fierfox", "flsh", "flash", "article",
    ]

    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    for query in queries {
      let normalizedQuery = NormalModeDispatcher.normalizedSearchText(query)
      let prefilter = CandidateFinder.queryPrefilter(normalizedQuery: normalizedQuery)
      for entry in candidates {
        guard
          CandidateFinder.score(
            normalizedQuery: normalizedQuery, candidate: entry, fuzzyScore: fuzzy) != nil
        else { continue }
        XCTAssertTrue(
          CandidateFinder.passesPrefilter(prefilter, candidateMask: entry.scoringMask),
          "prefilter wrongly rejected '\(entry.title)' for query '\(query)'")
      }
    }
  }

  func testScoreMatchesEqualsNaiveScanAcrossTheParallelThreshold() {
    // The prefilter + parallel fan-out must produce exactly the scores a
    // plain sequential full scan would. The 800-candidate pool crosses
    // the parallel threshold so the concurrent path is exercised.
    let pool = (0..<800).map { i in
      CandidateFinder.prepare(
        candidate(
          kind: .plugin("emoji"), source: "emoji",
          name: "sample item \(i) fire flame", subtitle: "emoji", bundleIdentifier: ""))
    }
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    for query in ["fire", "sample", "flame", "item", "42", "fier", "zzz"] {
      let normalizedQuery = NormalModeDispatcher.normalizedSearchText(query)
      let viaEntry = CandidateFinder.scoreMatches(
        pool: pool, normalizedQuery: normalizedQuery, fuzzyScore: fuzzy)
      let naive = pool.compactMap { entry -> CandidateMatch? in
        guard
          let score = CandidateFinder.score(
            normalizedQuery: normalizedQuery, candidate: entry, fuzzyScore: fuzzy)
        else { return nil }
        return CandidateMatch(candidate: entry, score: score)
      }
      XCTAssertEqual(
        viaEntry.map(\.score), naive.map(\.score),
        "score stream diverged from naive scan for query '\(query)'")
    }
  }

  func testDisplayWindowFollowsSelectionAndClampsAtBothEnds() {
    // Selection near the top: window starts at 0.
    XCTAssertEqual(
      CandidateFinder.displayWindow(count: 100, selectedIndex: 0, windowSize: 10), 0..<10)
    XCTAssertEqual(
      CandidateFinder.displayWindow(count: 100, selectedIndex: 4, windowSize: 10), 0..<10)
    // Mid-list: selection stays centred.
    XCTAssertEqual(
      CandidateFinder.displayWindow(count: 100, selectedIndex: 50, windowSize: 10), 45..<55)
    // Selection near the end: window pins to the tail.
    XCTAssertEqual(
      CandidateFinder.displayWindow(count: 100, selectedIndex: 99, windowSize: 10), 90..<100)
    // Fewer matches than the window: everything shows.
    XCTAssertEqual(CandidateFinder.displayWindow(count: 3, selectedIndex: 1, windowSize: 10), 0..<3)
    // Degenerate inputs.
    XCTAssertEqual(CandidateFinder.displayWindow(count: 0, selectedIndex: 0, windowSize: 10), 0..<0)
    XCTAssertEqual(CandidateFinder.displayWindow(count: 5, selectedIndex: 0, windowSize: 0), 0..<0)
  }

  func testParseBangStateConfirmedOnTrailingSpace() {
    // The visual lock-in fires as soon as the user types whitespace
    // after the token — no need for a character after the space —
    // so `:flashlight !google ` already underlines the bang.
    let just = CandidateFinder.parseBangState("!google ")
    XCTAssertEqual(just?.token, "google")
    XCTAssertEqual(just?.confirmed, true)

    let withMore = CandidateFinder.parseBangState("!google t")
    XCTAssertEqual(withMore?.token, "google")
    XCTAssertEqual(withMore?.confirmed, true)

    let noSpace = CandidateFinder.parseBangState("!google")
    XCTAssertEqual(noSpace?.token, "google")
    XCTAssertEqual(noSpace?.confirmed, false)
  }

  func testParseAtSourceCompletionDetectsInProgressToken() {
    // Bare `@` → empty token, completion active.
    let bare = CandidateFinder.parseAtSourceCompletion("@")
    XCTAssertEqual(bare?.token, "")

    // Partial token, no whitespace yet → completion active.
    let partial = CandidateFinder.parseAtSourceCompletion("@fire")
    XCTAssertEqual(partial?.token, "fire")

    // Whitespace right after the token → already confirmed, no
    // completion (the source-filter parser takes over).
    XCTAssertNil(CandidateFinder.parseAtSourceCompletion("@tabs "))
    XCTAssertNil(CandidateFinder.parseAtSourceCompletion("@tabs gmail"))

    // Multiple `@` filters: only the last (unconfirmed) one drives
    // the completion list.
    let trailing = CandidateFinder.parseAtSourceCompletion("@notes @sl")
    XCTAssertEqual(trailing?.token, "sl")

    // No `@` in the query → no completion.
    XCTAssertNil(CandidateFinder.parseAtSourceCompletion("gmail"))

    // An `@` inside an email address is plain text, never a `@<type>` completion.
    XCTAssertNil(CandidateFinder.parseAtSourceCompletion("ada@example.com"))
    XCTAssertNil(CandidateFinder.parseAtSourceCompletion("ada@"))
    XCTAssertNil(CandidateFinder.parseAtSourceCompletion("@contacts ada@example.com"))
    XCTAssertNil(CandidateFinder.parseAtSourceCompletion("@contacts ada@"))
    XCTAssertEqual(
      CandidateFinder.parseAtSourceCompletion("ada@example.com @con")?.token,
      "con")
  }

  func testSourceCompletionStateIgnoresBangQueriesAndCompletedSelectors() {
    XCTAssertEqual(
      CandidateFinder.sourceCompletionState(query: "@fire")?.token,
      "fire")
    XCTAssertNil(CandidateFinder.sourceCompletionState(query: "!google @fire"))
    XCTAssertNil(
      CandidateFinder.sourceCompletionState(query: "@tabs gmail"))
    XCTAssertNil(CandidateFinder.sourceCompletionState(query: "@source:fire"))
    XCTAssertNil(CandidateFinder.sourceCompletionState(query: "ada@example.com"))
    XCTAssertNil(CandidateFinder.sourceCompletionState(query: "@contacts ada@example.com"))
  }

  func testExpandFlashlightAliasRewritesShorthand() {
    // Keys are literal words — the sigil is part of the key. Both
    // bang aliases and source-filter aliases ride the same table.
    let aliases = [
      "!g": "!google",
      "!gh": "!github",
      "@ft": "@tabs",
    ]
    // Cursor right after the just-typed whitespace.
    let bang = CandidateFinder.expandFlashlightAlias(
      text: ":flashlight !g ", cursorIndex: 15, aliases: aliases)
    XCTAssertEqual(bang?.text, ":flashlight !google ")
    XCTAssertEqual(bang?.cursorIndex, 20)

    // Source-filter aliases work via the same matching rule.
    let source = CandidateFinder.expandFlashlightAlias(
      text: ":flashlight @ft ", cursorIndex: 16, aliases: aliases)
    XCTAssertEqual(source?.text, ":flashlight @tabs ")
    XCTAssertEqual(source?.cursorIndex, 18)

    // Existing canonical word is left alone.
    let canonical = CandidateFinder.expandFlashlightAlias(
      text: ":flashlight !google ", cursorIndex: 20, aliases: aliases)
    XCTAssertNil(canonical)

    // No expansion when the preceding word isn't an alias key.
    let unrelated = CandidateFinder.expandFlashlightAlias(
      text: ":flashlight hello ", cursorIndex: 18, aliases: aliases)
    XCTAssertNil(unrelated)

    // Non-final cursor position (user editing mid-buffer) still
    // expands when the immediately-preceding word matches.
    let middle = CandidateFinder.expandFlashlightAlias(
      text: ":flashlight !gh foo", cursorIndex: 16, aliases: aliases)
    XCTAssertEqual(middle?.text, ":flashlight !github foo")
    XCTAssertEqual(middle?.cursorIndex, 20)

    // Empty alias map short-circuits.
    let empty = CandidateFinder.expandFlashlightAlias(
      text: ":flashlight !g ", cursorIndex: 15, aliases: [:])
    XCTAssertNil(empty)
  }

  func testParseBangRejectsNonBangQueries() {
    XCTAssertNil(CandidateFinder.parseBang(""))
    XCTAssertNil(CandidateFinder.parseBang("finder"))
    XCTAssertNil(CandidateFinder.parseBang("!"), "a bare bang has no token")
    XCTAssertNil(CandidateFinder.parseBang("! query"), "whitespace after `!` is not a token")
    XCTAssertNil(
      CandidateFinder.parseBang("!!foo"), "two `!`s in a row mean an empty token, not a bang")
    XCTAssertNil(CandidateFinder.parseBang("   "), "blank input is not a bang")
  }

  func testParseBangAcceptsBangAnywhereInInput() {
    // The bang can appear anywhere — the first `!` is the bang for the
    // whole input, and pre-bang text joins the remainder so the
    // dispatcher sees one query.
    let trailing = CandidateFinder.parseBang("foo !bar")
    XCTAssertEqual(trailing?.token, "bar")
    XCTAssertEqual(trailing?.remainder, "foo")

    let middle = CandidateFinder.parseBang("foo bar baz !google rust")
    XCTAssertEqual(middle?.token, "google")
    XCTAssertEqual(middle?.remainder, "foo bar baz rust")

    // Only the FIRST `!` is the bang — subsequent ones are literal.
    let multipleBangs = CandidateFinder.parseBang("foo !first bar !second")
    XCTAssertEqual(multipleBangs?.token, "first")
    XCTAssertEqual(multipleBangs?.remainder, "foo bar !second")
  }

  func testBareSigilShowsCompletionsButATrailingSpaceDismissesThem() {
    // `!` (and `!partial`) is an in-progress bang → show bang candidates.
    XCTAssertEqual(CandidateFinder.bangCompletionState(query: "!")?.token, "")
    XCTAssertEqual(CandidateFinder.bangCompletionState(query: "!goo")?.token, "goo")
    // A space right after the bare sigil dismisses the suggestions — the same
    // rule for `@` source completion ("the space dismisses candidates").
    XCTAssertNil(CandidateFinder.bangCompletionState(query: "! "))
    XCTAssertEqual(CandidateFinder.sourceCompletionState(query: "@")?.token, "")
    XCTAssertNil(CandidateFinder.sourceCompletionState(query: "@ "))
  }

  func testSelectedBangMatchesOnlyExactTypedToken() {
    XCTAssertTrue(
      CandidateFinder.selectedBangMatchesTypedToken(
        query: "!googlemaps",
        selectedToken: "googlemaps"))
    XCTAssertTrue(
      CandidateFinder.selectedBangMatchesTypedToken(
        query: "!GoogleMaps",
        selectedToken: "googlemaps"))
    XCTAssertFalse(
      CandidateFinder.selectedBangMatchesTypedToken(
        query: "!goo",
        selectedToken: "googlemaps"))
    XCTAssertFalse(
      CandidateFinder.selectedBangMatchesTypedToken(
        query: "googlemaps",
        selectedToken: "googlemaps"))
  }

  func testParseBangCapturesTokenAndRemainder() {
    let bare = CandidateFinder.parseBang("!yt")
    XCTAssertEqual(bare?.token, "yt")
    XCTAssertEqual(bare?.remainder, "")

    let args = CandidateFinder.parseBang("  !g rust language  ")
    XCTAssertEqual(args?.token, "g")
    XCTAssertEqual(args?.remainder, "rust language")

    // Multiple spaces inside the remainder are preserved (they're the
    // user's query for the bang's URL, not internal punctuation we own).
    let manySpaces = CandidateFinder.parseBang("!g  hello   world")
    XCTAssertEqual(manySpaces?.token, "g")
    XCTAssertEqual(manySpaces?.remainder, "hello   world")

    // Tabs and other whitespace also terminate the token.
    let tabAfterToken = CandidateFinder.parseBang("!g\tfoo")
    XCTAssertEqual(tabAfterToken?.token, "g")
    XCTAssertEqual(tabAfterToken?.remainder, "foo")
  }

  func testParseBangOnlyConsumesTheFirstBang() {
    // The token stops at the next `!` so subsequent bangs in the query
    // are literal — the dispatcher only ever sees one bang per submit.
    let backToBack = CandidateFinder.parseBang("!cla!u")
    XCTAssertEqual(backToBack?.token, "cla")
    XCTAssertEqual(
      backToBack?.remainder, "!u",
      "the second `!` is literal text in the remainder, not another bang")

    let separatedByWord = CandidateFinder.parseBang("!cla foo!bar")
    XCTAssertEqual(separatedByWord?.token, "cla")
    XCTAssertEqual(separatedByWord?.remainder, "foo!bar")

    let separatedBySpace = CandidateFinder.parseBang("!cla !test query")
    XCTAssertEqual(separatedBySpace?.token, "cla")
    XCTAssertEqual(separatedBySpace?.remainder, "!test query")
  }

  func testParseBangStateDistinguishesConfirmedFromOpenBang() {
    // No trailing whitespace → user is still typing the bang token; the
    // flashlight should keep showing matching bang candidates.
    let unconfirmed = CandidateFinder.parseBangState("!g")
    XCTAssertEqual(unconfirmed?.token, "g")
    XCTAssertFalse(unconfirmed?.confirmed ?? true)

    // Trailing whitespace → bang has been locked in (typed or
    // tab-completed); the flashlight must drop candidates.
    let confirmedBare = CandidateFinder.parseBangState("!g ")
    XCTAssertEqual(confirmedBare?.token, "g")
    XCTAssertTrue(confirmedBare?.confirmed ?? false)

    // Confirmation with a remainder — the user is composing the bang's
    // query argument.
    let confirmedWithArgs = CandidateFinder.parseBangState("!g rust language")
    XCTAssertEqual(confirmedWithArgs?.token, "g")
    XCTAssertTrue(confirmedWithArgs?.confirmed ?? false)
    XCTAssertEqual(confirmedWithArgs?.remainder, "rust language")

    // Even an exact match against a known bang is **not** confirmed
    // without trailing whitespace — `!google` could still be the prefix
    // of `!googlemaps`, so we let the user keep typing instead of
    // locking the bang in prematurely.
    let exactNoSpace = CandidateFinder.parseBangState("!google")
    XCTAssertEqual(exactNoSpace?.token, "google")
    XCTAssertFalse(exactNoSpace?.confirmed ?? true)

    let exactWithSpace = CandidateFinder.parseBangState("!google ")
    XCTAssertEqual(exactWithSpace?.token, "google")
    XCTAssertTrue(exactWithSpace?.confirmed ?? false)

    // A trailing `!` (another bang start) is not whitespace and must
    // not validate the first bang — it's the boundary between two
    // tokens, not a confirmation.
    let twoBangs = CandidateFinder.parseBangState("!google!foo")
    XCTAssertEqual(twoBangs?.token, "google")
    XCTAssertFalse(twoBangs?.confirmed ?? true)
  }

  func testBangDisplayTitleCarriesDescription() {
    let described = CandidateFinder.prepare(
      candidate(
        kind: .plugin("bang"), source: "bang", name: "!g",
        subtitle: "Google search", bundleIdentifier: ""))
    XCTAssertEqual(described.displayTitle, "[bang] !g (Google search)")

    let bare = CandidateFinder.prepare(
      candidate(
        kind: .plugin("bang"), source: "bang", name: "!yt",
        subtitle: "", bundleIdentifier: ""))
    XCTAssertEqual(bare.displayTitle, "[bang] !yt")
  }

  func testBrowserTabDisplayTitleUsesUnifiedDotSeparator() {
    // Browser tabs render with the same `·` rhythm as tmux candidates so
    // the flashlight list reads consistently across sources. Verified
    // with both raw URL-only candidates and title+url candidates.
    let titled = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"), source: "firefox", name: "Gmail",
        subtitle: "browser tab", bundleIdentifier: "org.mozilla.firefox",
        url: URL(string: "https://mail.google.com/"), isLocation: true))
    XCTAssertEqual(titled.displayTitle, "[firefox] Gmail · https://mail.google.com/")

    // When the title is missing we fall through to URL-only display —
    // no stray trailing `·`.
    let urlOnly = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"), source: "firefox", name: "",
        subtitle: "browser tab", bundleIdentifier: "org.mozilla.firefox",
        url: URL(string: "https://mail.google.com/"), isLocation: true))
    XCTAssertEqual(urlOnly.displayTitle, "[firefox] https://mail.google.com/")
  }

  /// What a location row shows and is found by comes from its fields, never
  /// from the kind its plugin chose.
  func testALocationRowShowsItsURLElseItsSubtitleWhateverItsKind() {
    let page = CandidateFinder.prepare(
      candidate(
        kind: .plugin("page"), source: "reader.pages", name: " Gmail ",
        subtitle: "", bundleIdentifier: "",
        url: URL(string: "https://mail.google.com/"), isLocation: true))
    XCTAssertEqual(page.displayTitle, "[reader.pages] Gmail · https://mail.google.com/")
    XCTAssertEqual(
      page.normalizedScoringFields.secondary, "https mail google com gmail com",
      "its title words are searchable under its URL's top-level domain")

    let session = CandidateFinder.prepare(
      candidate(
        kind: .plugin("session"), source: "zellij.sessions", name: "flash",
        subtitle: "main · zsh · ~/work", bundleIdentifier: "", isLocation: true))
    XCTAssertEqual(session.displayTitle, "[zellij.sessions] flash · main · zsh · ~/work")

    let bare = CandidateFinder.prepare(
      candidate(
        kind: .plugin("session"), source: "zellij.sessions", name: "flash",
        subtitle: "", bundleIdentifier: "", isLocation: true))
    XCTAssertEqual(bare.displayTitle, "[zellij.sessions] flash")

    // A row that is no location keeps its title: a bookmark's URL and a
    // note's subtitle are searched, not shown.
    let bookmark = CandidateFinder.prepare(
      candidate(
        kind: .plugin("bookmark"), source: "firefox.bookmarks", name: "Gmail",
        subtitle: "bookmark", bundleIdentifier: "",
        url: URL(string: "https://mail.google.com/")))
    XCTAssertEqual(bookmark.displayTitle, "[firefox.bookmarks] Gmail")
    XCTAssertEqual(bookmark.normalizedScoringFields.secondary, "bookmark https mail google com")
    // An app is a location Flash feeds itself; its bundle path is not shown.
    let app = CandidateFinder.prepare(
      candidate(
        kind: .app, source: "core.apps", name: "Mail", subtitle: "app",
        bundleIdentifier: "com.apple.mail",
        url: URL(fileURLWithPath: "/System/Applications/Mail.app"), isLocation: true))
    XCTAssertEqual(app.displayTitle, "[core.apps] Mail")
  }

  func testPrecedenceTableDefaultsUseCandidateKinds() {
    // Fallbacks use location metadata, so code paths that score
    // without the live registry still keep the same visible order:
    // bangs > active locations > inactive locations > rest.
    let bang = candidate(
      kind: .plugin("bang"), source: "bang", name: "!g",
      subtitle: "", bundleIdentifier: "")
    let tmux = candidate(
      kind: .plugin("tmux_window"), source: "tmux.windows", name: "scratch:1",
      subtitle: "tmux", bundleIdentifier: "", isLocation: true)
    let tab = candidate(
      kind: .plugin("browser_tab"), source: "firefox.tabs", name: "Gmail",
      subtitle: "browser tab", bundleIdentifier: "", pid: 100, isLocation: true)
    let activeApp = candidate(
      kind: .app, source: "core.apps", name: "Safari",
      subtitle: "app", bundleIdentifier: "com.apple.Safari", pid: 4242)
    let inactiveApp = candidate(
      kind: .app, source: "core.apps", name: "Notes",
      subtitle: "app", bundleIdentifier: "com.apple.notes")
    let note = candidate(
      kind: .plugin("note"), source: "notes.notes", name: "shopping",
      subtitle: "note", bundleIdentifier: "")

    let table = CandidateFinder.PrecedenceTable.default
    XCTAssertEqual(table.weight(for: bang), CandidateFinder.PrecedenceTable.bangWeight)
    XCTAssertEqual(table.weight(for: tmux), 50)
    XCTAssertEqual(table.weight(for: tab), 60)  // 50 + alive bonus
    XCTAssertEqual(table.weight(for: activeApp), 60)  // 50 + alive bonus
    XCTAssertEqual(table.weight(for: inactiveApp), 50)
    XCTAssertEqual(table.weight(for: note), 0)
  }

  func testPrecedenceTableHonoursLongestPatternFirst() {
    // A user can pin a sub-source above its parent: `firefox.bookmarks`
    // > `firefox`. Longer pattern wins regardless of dict ordering.
    let table = CandidateFinder.PrecedenceTable(
      sources: [CandidateSourceDescriptor(name: "firefox", type: "firefox", kind: .locations)],
      overrides: ["firefox.bookmarks": 120],
      aliveBonus: 0)
    let tab = candidate(
      kind: .plugin("browser_tab"), source: "firefox.tabs", name: "Gmail",
      subtitle: "tab", bundleIdentifier: "")
    let bookmark = candidate(
      kind: .plugin("bookmark"), source: "firefox.bookmarks", name: "Inbox",
      subtitle: "bookmark", bundleIdentifier: "")
    XCTAssertEqual(table.weight(for: tab), 50)
    XCTAssertEqual(table.weight(for: bookmark), 120)
  }

  func testPrecedenceTableUsesSourceDescriptors() {
    let table = CandidateFinder.PrecedenceTable(
      sources: [
        CandidateSourceDescriptor(name: "terminal.windows", type: "windows", kind: .locations),
        CandidateSourceDescriptor(name: "web.pages", type: "pages", kind: .locations),
        CandidateSourceDescriptor(name: "projects.locations", type: "locations", kind: .locations),
      ],
      overrides: [:],
      aliveBonus: 0)
    let terminal = candidate(
      kind: .plugin("window"), source: "terminal.windows", name: "scratch:1",
      subtitle: "window", bundleIdentifier: "")
    let web = candidate(
      kind: .plugin("page"), source: "web.pages", name: "Inbox",
      subtitle: "page", bundleIdentifier: "")
    let project = candidate(
      kind: .plugin("project"), source: "projects.locations", name: "Flash",
      subtitle: "project location", bundleIdentifier: "")

    XCTAssertEqual(table.weight(for: terminal), 50)
    XCTAssertEqual(table.weight(for: web), 50)
    XCTAssertEqual(table.weight(for: project), 50)
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(terminal, precedence: table))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(web, precedence: table))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(project, precedence: table))
  }

  func testPrecedenceTableUsesSourceDescriptorPriority() {
    let table = CandidateFinder.PrecedenceTable(
      sources: [
        CandidateSourceDescriptor(
          name: "terminal.windows", type: "windows", kind: .locations, priority: .high),
        CandidateSourceDescriptor(
          name: "web.pages", type: "pages", kind: .locations, priority: .low),
      ],
      overrides: [:],
      aliveBonus: 0)
    let terminal = candidate(
      kind: .plugin("window"), source: "terminal.windows", name: "scratch:1",
      subtitle: "window", bundleIdentifier: "")
    let web = candidate(
      kind: .plugin("page"), source: "web.pages", name: "Inbox",
      subtitle: "page", bundleIdentifier: "")

    XCTAssertEqual(table.weight(for: terminal), 75)
    XCTAssertEqual(table.weight(for: web), 30)
  }

  func testCandidatePriorityOnlyTieBreaksWithinSameMatchTier() {
    let ordinary = CandidateFinder.prepare(
      candidate(
        kind: .plugin("project"), source: "projects.locations", name: "General",
        subtitle: "Project location", bundleIdentifier: "", isLocation: true))
    let important = CandidateFinder.prepare(
      candidate(
        kind: .plugin("project"), source: "projects.locations", name: "Random",
        subtitle: "Project location", bundleIdentifier: "", isLocation: true, priority: .urgent))

    XCTAssertEqual(
      CandidateFinder.sortedMatches([
        CandidateMatch(candidate: ordinary, score: 0),
        CandidateMatch(candidate: important, score: 0),
      ]).first?.candidate.title,
      "Random")

    XCTAssertEqual(
      CandidateFinder.sortedMatches([
        CandidateMatch(candidate: ordinary, score: 10),
        CandidateMatch(candidate: important, score: 5),
      ]).first?.candidate.title,
      "General")
  }

  func testLocationBandMembershipUsesDescriptorsWithoutTreatingOverridesAsLocations() {
    let table = CandidateFinder.PrecedenceTable(
      sources: [
        CandidateSourceDescriptor(name: "terminal.windows", type: "windows", kind: .locations),
        CandidateSourceDescriptor(name: "contacts.cards", type: "contacts", live: .perScope),
        CandidateSourceDescriptor(name: "firefox.history", type: "history", kind: .standard),
        CandidateSourceDescriptor(
          name: "processes.processes", type: "processes", kind: .standard, live: .perQuery),
      ],
      overrides: [
        "terminal.windows": 5,
        "firefox.history": 500,
        "unregistered": 500,
      ],
      aliveBonus: 0)
    let terminal = candidate(
      kind: .plugin("window"), source: "terminal.windows", name: "scratch:1",
      subtitle: "window", bundleIdentifier: "")
    let contact = candidate(
      kind: .plugin("contact"), source: "contacts.cards", name: "Ada Lovelace",
      subtitle: "Contact", bundleIdentifier: "")
    let history = candidate(
      kind: .plugin("history"), source: "firefox.history", name: "Inbox",
      subtitle: "history", bundleIdentifier: "")
    let process = candidate(
      kind: .plugin("process"), source: "processes.processes", name: "Safari",
      subtitle: "process", bundleIdentifier: "")
    let unregistered = candidate(
      kind: .plugin("item"), source: "unregistered", name: "Custom",
      subtitle: "item", bundleIdentifier: "")

    XCTAssertEqual(table.weight(for: terminal), 5)
    XCTAssertEqual(table.weight(for: history), 500)
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(terminal, precedence: table))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(contact, precedence: table))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(history, precedence: table))
    XCTAssertFalse(CandidateFinder.isDefaultFlashlightCandidate(process, precedence: table))
    XCTAssertTrue(CandidateFinder.isDefaultFlashlightCandidate(unregistered, precedence: table))
    XCTAssertTrue(table.isLocationSource(terminal))
    XCTAssertFalse(table.isLocationSource(contact))
    XCTAssertFalse(table.isLocationSource(history))
    XCTAssertFalse(table.isLocationSource(process))
    XCTAssertFalse(table.isLocationSource(unregistered))
  }

  func testLocationsBandLeadsOtherDefaultPoolSourcesInsideOneMatchTier() {
    let table = CandidateFinder.PrecedenceTable(
      sources: [
        CandidateSourceDescriptor(
          name: "core.apps", type: "apps", kind: .locations, priority: .high),
        CandidateSourceDescriptor(name: "contacts.cards", type: "contacts", live: .perScope),
        CandidateSourceDescriptor(name: "firefox.bookmarks", type: "bookmarks"),
      ],
      overrides: [:],
      aliveBonus: 10)
    let app = CandidateFinder.prepare(
      candidate(
        kind: .app, source: "core.apps", name: "Safari", subtitle: "app",
        bundleIdentifier: "com.apple.Safari"))
    let contact = CandidateFinder.prepare(
      candidate(
        kind: .plugin("contact"), source: "contacts.cards", name: "Safari Guide",
        subtitle: "Contact", bundleIdentifier: "", searchAliases: "Safari"))
    let bookmark = CandidateFinder.prepare(
      candidate(
        kind: .plugin("bookmark"), source: "firefox.bookmarks", name: "Safari",
        subtitle: "bookmark", bundleIdentifier: ""))
    let pool = [bookmark, contact, app]
    let normalized = CandidateFinder.normalizedScoringQuery("safari", scope: nil)
    let matches = CandidateFinder.scoreMatches(
      pool: pool, normalizedQuery: normalized,
      fuzzyScore: NormalModeDispatcher.fuzzyScorer(normalizedQuery: normalized))
    let sorted = CandidateFinder.sortedMatches(matches, precedence: table)
    XCTAssertEqual(sorted.first?.candidate.source, "core.apps")

    // Empty query keeps locations ahead of other default-pool sources too.
    let empty = CandidateFinder.sortedMatches(
      pool.map { CandidateMatch(candidate: $0, score: 0) }, precedence: table)
    XCTAssertEqual(empty.first?.candidate.source, "core.apps")
  }

  func testBareFlashlightMatchesContactEmailAndPhoneWithoutBreakingIPsOrDates() {
    let contact = CandidateFinder.prepare(
      candidate(
        kind: .plugin("contact"), source: "contacts.cards", name: "Ada Lovelace",
        subtitle: "Contact", bundleIdentifier: "",
        searchAliases: "Ada Lovelace ada@example.test 14155550123"))
    let ip = CandidateFinder.prepare(
      candidate(
        kind: .plugin("network_address"), source: "network.addresses", name: "192.168.1.1",
        subtitle: "en0", bundleIdentifier: ""))
    let note = CandidateFinder.prepare(
      candidate(
        kind: .plugin("note"), source: "notes.notes", name: "2026-11-30",
        subtitle: "Note", bundleIdentifier: ""))
    let pool = [ip, note, contact]

    for (raw, expected) in [
      ("ada@EXAMPLE.test", "Ada Lovelace"),
      ("+1 (415) 555-0123", "Ada Lovelace"),
      ("415-555-0123", "Ada Lovelace"),
      ("192.168.1.1", "192.168.1.1"),
      ("2026-11-30", "2026-11-30"),
    ] {
      XCTAssertNil(CandidateFinder.sourceCompletionState(query: raw), raw)
      let normalized = CandidateFinder.normalizedScoringQuery(raw, scope: nil)
      let matches = CandidateFinder.scoreMatches(
        pool: pool, normalizedQuery: normalized,
        fuzzyScore: NormalModeDispatcher.fuzzyScorer(normalizedQuery: normalized))
      XCTAssertEqual(CandidateFinder.sortedMatches(matches).first?.candidate.title, expected, raw)
    }
  }

  /// One character is typed, leaving the clipboard alone; longer text is
  /// pasted.
  func testInsertedTextOfOneCharacterIsTyped() {
    XCTAssertTrue(CandidateFinder.insertionTypesDirectly("🔥"))
    XCTAssertTrue(CandidateFinder.insertionTypesDirectly("👨‍👩‍👧"))
    XCTAssertTrue(CandidateFinder.insertionTypesDirectly("§"))
    XCTAssertFalse(CandidateFinder.insertionTypesDirectly("ok"))
    XCTAssertFalse(CandidateFinder.insertionTypesDirectly(""))
  }

  func testCandidateFinderScoreReturnsNilForUnmatchableQuery() {
    let safari = CandidateFinder.prepare(
      candidate(
        kind: .app, source: "core.apps", name: "Safari",
        subtitle: "app", bundleIdentifier: "com.apple.Safari"))
    XCTAssertNotNil(CandidateFinder.score(query: "safari", candidate: safari))
    XCTAssertNotNil(CandidateFinder.score(query: "saf", candidate: safari))
    // Letters not in the candidate's presence mask should reject via the
    // prefilter without invoking the full scorer.
    XCTAssertNil(
      CandidateFinder.score(query: "xqz", candidate: safari),
      "letters missing from the candidate fail the presence-mask prefilter")
  }

  func testCandidateFinderScoreUsesUrlFieldForDomainQueries() throws {
    // The URL field is searchable so `:flashlight gmail.com` ranks a
    // tab whose URL contains the domain even when the title doesn't
    // mention it — this is the workhorse for "switch to that tab"
    // muscle memory.
    let tab = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"), source: "firefox", name: "Inbox",
        subtitle: "browser tab", bundleIdentifier: "org.mozilla.firefox",
        pid: 4242,
        url: URL(string: "https://mail.google.com/mail/u/0/#inbox"),
        isLocation: true))
    let titleQuery = try XCTUnwrap(CandidateFinder.score(query: "Inbox", candidate: tab))
    let urlQuery = try XCTUnwrap(CandidateFinder.score(query: "gmail.com", candidate: tab))
    XCTAssertGreaterThan(titleQuery, 0)
    XCTAssertGreaterThan(urlQuery, 0)
  }

  func testEmojiAliasScoresAboveUnicodeNameMatches() throws {
    // Slack-style shortcode aliases are a dedicated high tier. Typing
    // `pray` should surface 🙏 from its alias before Unicode names like
    // "prayer beads" that merely prefix-match the query.
    let foldedHands = CandidateFinder.prepare(
      candidate(
        kind: .plugin("emoji"),
        source: "emojis.glyphs",
        name: "🙏 folded hands",
        subtitle: "emoji",
        bundleIdentifier: "",
        searchAliases: "pray prayer thanks"))
    let prayerBeads = CandidateFinder.prepare(
      candidate(
        kind: .plugin("emoji"),
        source: "emojis.glyphs",
        name: "📿 prayer beads",
        subtitle: "emoji",
        bundleIdentifier: ""))

    let foldedScore = try XCTUnwrap(CandidateFinder.score(query: "pray", candidate: foldedHands))
    let beadsScore = try XCTUnwrap(CandidateFinder.score(query: "pray", candidate: prayerBeads))
    XCTAssertGreaterThan(foldedScore, beadsScore)

    let sorted = CandidateFinder.sortedMatches([
      CandidateMatch(candidate: prayerBeads, score: beadsScore),
      CandidateMatch(candidate: foldedHands, score: foldedScore),
    ])
    XCTAssertEqual(sorted.map(\.candidate.title), ["🙏 folded hands", "📿 prayer beads"])
  }

  /// A row that types one glyph the emoji font cannot draw would show as a
  /// blank: it is left out, whichever plugin listed it.
  func testARowTypingAGlyphTheEmojiFontLacksIsHiddenFromCommandBar() {
    func row(_ title: String, _ effect: CandidateEffect?) -> Candidate {
      Candidate(
        kind: .plugin("symbol"), sourceID: "plugin:reference", source: "symbols.glyphs",
        title: title, effect: effect)
    }
    XCTAssertTrue(
      AppDelegate.candidateCanRenderInCommandBar(
        row("🙏 person with folded hands", .insertText("🙏"))))
    XCTAssertFalse(
      AppDelegate.candidateCanRenderInCommandBar(row("🕲 no piracy", .insertText("🕲"))))
    // Text the font was never asked to draw stays: a snippet, a plain
    // symbol, a copied value, a row with no effect.
    XCTAssertTrue(
      AppDelegate.candidateCanRenderInCommandBar(row("sig", .insertText("🕲 Regards, A."))))
    XCTAssertTrue(AppDelegate.candidateCanRenderInCommandBar(row("section sign", .insertText("§"))))
    XCTAssertTrue(AppDelegate.candidateCanRenderInCommandBar(row("🕲 no piracy", .copyText("🕲"))))
    XCTAssertTrue(AppDelegate.candidateCanRenderInCommandBar(row("🕲 no piracy", nil)))
  }

  /// A catalog row is labelled with where it comes from whether or not
  /// selecting it runs a host effect; an evaluator's answer and a
  /// `menu choose` line are the text alone.
  func testACatalogRowWithAnEffectKeepsItsLabel() {
    let emoji = CandidateFinder.prepare(
      candidate(
        kind: .plugin("emoji"), source: "emojis.glyphs", name: "🔥 fire",
        subtitle: "emoji", bundleIdentifier: "", effect: .insertText("🔥")))
    XCTAssertEqual(emoji.displayTitle, "[emojis.glyphs] 🔥 fire")
    let snippet = CandidateFinder.prepare(
      candidate(
        kind: .plugin("snippet"), source: "snippets.snippets", name: "sig",
        subtitle: "", bundleIdentifier: "", effect: .insertText("Regards, A.")))
    XCTAssertEqual(snippet.displayTitle, "[snippets.snippets] sig")

    let answer = CandidateFinder.prepare(
      candidate(
        kind: .plugin("query_answer"), source: "answers", name: "2",
        subtitle: "", bundleIdentifier: "", effect: .copyText("2")))
    XCTAssertEqual(answer.displayTitle, "2")
    XCTAssertEqual(
      CandidateFinder.prepare(MenuChoice.candidates(["main"])[0]).displayTitle, "main")
  }

  /// A row that inserts text is committed by Return and by Tab, like every
  /// row with a host effect: it is never completed into the query.
  func testARowThatInsertsTextIsAFinalDestination() {
    let emoji = candidate(
      kind: .plugin("emoji"), source: "emojis.glyphs", name: "🔥 fire",
      subtitle: "emoji", bundleIdentifier: "", effect: .insertText("🔥"))
    XCTAssertTrue(CandidateFinder.isFinalDestination(emoji))
    XCTAssertTrue(
      CandidateFinder.selectionSubmits(
        emoji, query: "fi", submit: false, allowFinisher: false, submitFinalDestinations: true))
    XCTAssertTrue(CandidateFinder.selectionSubmits(emoji, query: "fi", submit: false))
  }

  func testEmojiAliasPreparationPreservesCompoundPhrasesAndWords() throws {
    let candidate = CandidateFinder.prepare(
      candidate(
        kind: .plugin("emoji"),
        source: "emojis.glyphs",
        name: "😂 face with tears of joy",
        subtitle: "emoji",
        bundleIdentifier: "",
        searchAliases: "joy lol cry_laugh",
        searchKeywords: "funny|crying laughing"))

    XCTAssertEqual(
      candidate.normalizedScoringFields.titleTokens, ["face", "with", "tears", "of", "joy"])
    XCTAssertEqual(candidate.normalizedScoringFields.aliases, ["joy", "lol", "cry laugh"])
    XCTAssertEqual(candidate.normalizedScoringFields.aliasWords, ["joy", "lol", "cry", "laugh"])
    XCTAssertEqual(candidate.normalizedScoringFields.keywords, ["funny", "crying laughing"])
    XCTAssertEqual(candidate.normalizedScoringFields.keywordWords, ["funny", "crying", "laughing"])
    XCTAssertEqual(CandidateFinder.tier(query: "joy", candidate: candidate), .exact)
    XCTAssertEqual(CandidateFinder.tier(query: "cry laugh", candidate: candidate), .exact)
    XCTAssertEqual(CandidateFinder.tier(query: "cry", candidate: candidate), .prefix)
    XCTAssertEqual(CandidateFinder.tier(query: "laugh", candidate: candidate), .word)
    XCTAssertEqual(CandidateFinder.tier(query: "funny", candidate: candidate), .keyword)
    XCTAssertEqual(CandidateFinder.tier(query: "crying laughing", candidate: candidate), .keyword)
  }

  func testFrecencyMapperKeysEmojisAndIgnoresSnippets() {
    let emoji = candidate(
      kind: .plugin("emoji"), source: "emojis.glyphs", name: "❤️ red heart",
      subtitle: "emoji", bundleIdentifier: "", effect: .insertText("❤️"))
    let snippet = candidate(
      kind: .plugin("snippet"), source: "snippets.snippets", name: "sig",
      subtitle: "", bundleIdentifier: "", effect: .insertText("Regards, A."))
    XCTAssertEqual(FrecencyMapper.itemKey(for: emoji), "emoji:❤️")
    XCTAssertNil(FrecencyMapper.itemKey(for: snippet))
  }

  func testEmoticonQuerySurfacesIntendedGlyph() throws {
    // End-to-end: mirror the coordinator pipeline (expand → score → sort) and
    // assert each emoticon ranks its intended glyph first.
    let smiling = CandidateFinder.prepare(
      candidate(
        kind: .plugin("emoji"), source: "emojis.glyphs", name: "🙂 slightly smiling face",
        subtitle: "emoji", bundleIdentifier: "", searchAliases: "slightly_smiling_face"))
    let frowning = CandidateFinder.prepare(
      candidate(
        kind: .plugin("emoji"), source: "emojis.glyphs", name: "🙁 slightly frowning face",
        subtitle: "emoji", bundleIdentifier: "", searchAliases: "slightly_frowning_face"))
    let winking = CandidateFinder.prepare(
      candidate(
        kind: .plugin("emoji"), source: "emojis.glyphs", name: "😉 winking face",
        subtitle: "emoji", bundleIdentifier: "", searchAliases: "wink winking"))
    let pool = [smiling, frowning, winking]
    let aliases = QueryAliasTable([
      ":)": "slightly_smiling_face", ":-)": "slightly_smiling_face",
      ":(": "slightly_frowning_face", ":-(": "slightly_frowning_face",
      ";)": "wink", ";-)": "wink",
    ])

    func topGlyph(for emoticon: String) throws -> String {
      let query = aliases.expand(emoticon)
      let scored = pool.compactMap { candidate -> CandidateMatch? in
        guard let score = CandidateFinder.score(query: query, candidate: candidate) else {
          return nil
        }
        return CandidateMatch(candidate: candidate, score: score)
      }
      return try XCTUnwrap(CandidateFinder.sortedMatches(scored).first).candidate.title
    }

    XCTAssertEqual(try topGlyph(for: ":)"), "🙂 slightly smiling face")
    XCTAssertEqual(try topGlyph(for: ":-)"), "🙂 slightly smiling face")
    XCTAssertEqual(try topGlyph(for: ":("), "🙁 slightly frowning face")
    XCTAssertEqual(try topGlyph(for: ":-("), "🙁 slightly frowning face")
    XCTAssertEqual(try topGlyph(for: ";)"), "😉 winking face")
    XCTAssertEqual(try topGlyph(for: ";-)"), "😉 winking face")
  }

  func testSourceCompletionCandidateHasStableShapeAndRanksByToken() throws {
    let tabs = CandidateFinder.prepare(
      CandidateFinder.sourceCompletionCandidate(type: "tabs", providers: ["chrome", "firefox"]))
    let notes = CandidateFinder.prepare(
      CandidateFinder.sourceCompletionCandidate(type: "notes", providers: []))

    XCTAssertEqual(tabs.kind, CandidateFinder.sourceKind)
    XCTAssertEqual(tabs.source, "type")
    XCTAssertEqual(tabs.sourcePayload, "tabs")
    XCTAssertEqual(tabs.displayTitle, "[type] @tabs")
    XCTAssertEqual(tabs.subtitle, "chrome, firefox")
    XCTAssertEqual(notes.subtitle, "")
    XCTAssertNil(tabs.url)
    XCTAssertFalse(tabs.finishesCommand)

    let query = NormalModeDispatcher.normalizedSearchText("ta")
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    let matches = CandidateFinder.scoreMatches(
      pool: [notes, tabs],
      normalizedQuery: query,
      fuzzyScore: fuzzy,
      allowParallel: false)
    let sorted = CandidateFinder.sortedMatches(matches)
    XCTAssertEqual(sorted.first?.candidate.sourcePayload, "tabs")
  }

  func testCommandInsertionTextUsesCanonicalTokensAndSourceQualifiedTitles() {
    XCTAssertEqual(
      CandidateFinder.commandInsertionText(
        CandidateFinder.sourceCompletionCandidate(type: "tabs", providers: [])),
      "@tabs ")
    XCTAssertEqual(
      CandidateFinder.commandInsertionText(
        candidate(
          kind: CandidateFinder.bangKind,
          source: "bang",
          name: "!google",
          subtitle: "Google search",
          bundleIdentifier: "",
          sourcePayload: "google")),
      "!google ")
    XCTAssertEqual(
      CandidateFinder.commandInsertionText(
        candidate(
          kind: .app,
          source: "core.apps",
          name: "Messages",
          subtitle: "app",
          bundleIdentifier: "com.apple.MobileSMS")),
      "@apps Messages ")
    let tab = candidate(
      kind: .plugin("browser_tab"),
      source: "Firefox.Tabs",
      name: "Gmail",
      subtitle: "browser tab",
      bundleIdentifier: "org.mozilla.firefox")
    XCTAssertEqual(
      CandidateFinder.commandInsertionText(tab, types: ["firefox.tabs": "tabs"]), "@tabs Gmail ")
    XCTAssertEqual(
      CandidateFinder.commandInsertionText(tab), "Gmail ",
      "a source of no known type inserts no scope: its name is not one")
  }

  /// The line an insert-first row writes filters to that row again: the word
  /// after `@` is the type the row's source feeds, never the source's name.
  func testAnInsertedRowIsFoundByTheLineItWrote() {
    let types = ["menus.items": "menus", "notes.notes": "notes"]
    let item = candidate(
      kind: .plugin("menu_item"),
      source: "menus.items",
      name: "Edit › Select All",
      subtitle: "menu item",
      bundleIdentifier: "")
    let line = CandidateFinder.commandInsertionText(item, types: types)
    XCTAssertEqual(line, "@menus Edit › Select All ")
    let parsed = NormalModeDispatcher.candidateFinderQuery(line)
    XCTAssertEqual(parsed.scope, .type("menus"))
    XCTAssertEqual(parsed.scope?.matches(item, types: types), true)
    XCTAssertTrue(
      CandidateFinder.selectionFinishes(item, query: line), "the second Return performs the row")
  }

  func testCandidateSelectionFinishesForFinalDestinationsMarkedRowsAndExactPrimaryTitle() {
    let app = candidate(
      kind: .app,
      source: "core.apps",
      name: "Messages",
      subtitle: "app",
      bundleIdentifier: "com.apple.MobileSMS")
    let tmux = candidate(
      kind: .plugin("tmux_window"),
      source: "tmux.windows",
      name: "scratch:1 flash",
      subtitle: "scratch:1 · zsh · ~/workspace/flash",
      bundleIdentifier: "",
      isLocation: true)
    let browserTab = candidate(
      kind: .plugin("browser_tab"),
      source: "firefox.tabs",
      name: "Gmail",
      subtitle: "browser tab",
      bundleIdentifier: "org.mozilla.firefox",
      isLocation: true)
    let answer = Candidate(
      title: "2",
      metadata: [
        CandidateMetadataKey.source: "answers",
        CandidateMetadataKey.sourceID: "plugin:answers",
        CandidateMetadataKey.kind: "query_answer",
      ],
      effect: .copyText("2"))

    XCTAssertTrue(CandidateFinder.isFinalDestination(app))
    XCTAssertTrue(CandidateFinder.selectionFinishes(app, query: "mes"))
    XCTAssertTrue(CandidateFinder.selectionFinishes(app, query: "@apps Messages "))
    XCTAssertTrue(CandidateFinder.isFinalDestination(browserTab))
    XCTAssertTrue(CandidateFinder.selectionFinishes(browserTab, query: "gmail"))
    XCTAssertTrue(CandidateFinder.isFinalDestination(tmux))
    XCTAssertTrue(CandidateFinder.selectionFinishes(tmux, query: "scr"))
    XCTAssertTrue(CandidateFinder.isFinalDestination(answer))
    XCTAssertEqual(CandidateFinder.prepare(answer).displayTitle, "2")
    var source = CandidateFinder.sourceCompletionCandidate(type: "terminals", providers: [])
    source.metadata[CandidateMetadataKey.finishesCommand] = "1"
    XCTAssertFalse(CandidateFinder.isFinalDestination(source))
    XCTAssertFalse(CandidateFinder.selectionFinishes(source, query: "@term"))
    XCTAssertFalse(CandidateFinder.selectionFinishes(source, query: "@terminals "))
    XCTAssertTrue(
      CandidateFinder.selectionFinishes(
        candidate(
          kind: .plugin("notes.note"),
          source: "notes",
          name: "Inbox",
          subtitle: "note",
          bundleIdentifier: "",
          finishesCommand: true),
        query: "in"))
    XCTAssertTrue(
      CandidateFinder.selectionFinishes(
        candidate(
          kind: .plugin("emoji"),
          source: "emoji",
          name: "grinning face",
          subtitle: "emoji",
          bundleIdentifier: "",
          effect: .insertText("😀")),
        query: "grin"))
  }

  func testTabSelectionSubmitsOnlyFinalDestinationRowsIncludingBrowserTabs() {
    let app = candidate(
      kind: .app,
      source: "core.apps",
      name: "System Settings",
      subtitle: "app",
      bundleIdentifier: "com.apple.systempreferences")
    let tmux = candidate(
      kind: .plugin("tmux_window"),
      source: "tmux.windows",
      name: "scratch:1 flash",
      subtitle: "scratch:1 · zsh · ~/workspace/flash",
      bundleIdentifier: "",
      isLocation: true)
    let browserTab = candidate(
      kind: .plugin("browser_tab"),
      source: "firefox.tabs",
      name: "System Design",
      subtitle: "browser tab",
      bundleIdentifier: "org.mozilla.firefox",
      isLocation: true)
    let answer = Candidate(title: "2", effect: .copyText("2"))
    var source = CandidateFinder.sourceCompletionCandidate(type: "terminals", providers: [])
    source.metadata[CandidateMetadataKey.finishesCommand] = "1"

    XCTAssertTrue(
      CandidateFinder.selectionSubmits(
        app,
        query: "syst",
        submit: false,
        allowFinisher: false,
        submitFinalDestinations: true))
    XCTAssertTrue(
      CandidateFinder.selectionSubmits(
        tmux,
        query: "flash",
        submit: false,
        allowFinisher: false,
        submitFinalDestinations: true))
    XCTAssertTrue(
      CandidateFinder.selectionSubmits(
        browserTab,
        query: "system",
        submit: false,
        allowFinisher: false,
        submitFinalDestinations: true))
    XCTAssertTrue(
      CandidateFinder.selectionSubmits(
        answer,
        query: "1+1",
        submit: false,
        allowFinisher: false,
        submitFinalDestinations: true))
    XCTAssertFalse(
      CandidateFinder.selectionSubmits(
        source,
        query: "@tmux",
        submit: false,
        allowFinisher: false,
        submitFinalDestinations: true))
  }

  func testBangCompletionStateAcceptsBareBangAndRejectsConfirmedBang() {
    let bare = CandidateFinder.bangCompletionState(query: "!")
    XCTAssertEqual(bare?.token, "")

    let partial = CandidateFinder.bangCompletionState(query: "!fire")
    XCTAssertEqual(partial?.token, "fire")

    XCTAssertNil(CandidateFinder.bangCompletionState(query: "!fire "))
    XCTAssertNil(CandidateFinder.bangCompletionState(query: "! fire"))
  }

  func testPrimaryTitleOutranksExactSecondaryMatch() throws {
    let primary = CandidateFinder.prepare(
      candidate(
        kind: .plugin("browser_tab"),
        source: "firefox.tabs",
        name: "Fire notes",
        subtitle: "browser tab",
        bundleIdentifier: "org.mozilla.firefox",
        url: URL(string: "https://example.test/notes")))
    let secondary = CandidateFinder.prepare(
      candidate(
        kind: .plugin("tmux_window"),
        source: "tmux.windows",
        name: "scratch",
        subtitle: "fire",
        bundleIdentifier: ""))

    let primaryScore = try XCTUnwrap(CandidateFinder.score(query: "fire", candidate: primary))
    let secondaryScore = try XCTUnwrap(CandidateFinder.score(query: "fire", candidate: secondary))

    XCTAssertGreaterThan(primaryScore, secondaryScore)
  }

  func testSourceNameQueryRanksAllTmuxWindowsBeforeUnrelatedFuzzyHits() {
    let tmuxRows = [
      ("btop", "headquarter:1 · btop · ~/workspace/aymericbeaumet/flash"),
      ("nvtop", "headquarter:2 · nvtop · ~/workspace/aymericbeaumet/flash"),
      ("lazydocker", "headquarter:3 · zsh · ~/workspace/aymericbeaumet/flash"),
      (".dotfiles", "scratch:1 · ssh · ~/.dotfiles"),
      ("flash", "scratch:2 · node · ~/workspace/aymericbeaumet/flash"),
      ("moria", "scratch:3 · claude.exe · ~/workspace/aymericbeaumet/moria"),
      ("beside-agentic", "beside:1 · codex-aarch64-a · ~/workspace/beside/beside-agentic"),
    ].map { title, subtitle in
      CandidateFinder.prepare(
        candidate(
          kind: .plugin("tmux_window"),
          source: "tmux.windows",
          name: title,
          subtitle: subtitle,
          bundleIdentifier: "",
          pid: 4242))
    }
    let noise = [
      CandidateFinder.prepare(
        candidate(
          kind: .plugin("browser_tab"),
          source: "safari.tabs",
          name: "Numbers | CallRail",
          subtitle: "browser tab",
          bundleIdentifier: "com.apple.Safari",
          url: URL(string: "https://app.callrail.com/settings/a/215502720/routing/calls"))),
      CandidateFinder.prepare(
        candidate(
          kind: .app,
          source: "core.apps",
          name: "TextInputMenuAgent",
          subtitle: "app",
          bundleIdentifier: "com.apple.TextInputMenuAgent")),
    ]
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    let matches = CandidateFinder.scoreMatches(
      pool: tmuxRows + noise,
      normalizedQuery: NormalModeDispatcher.normalizedSearchText("tmux"),
      fuzzyScore: fuzzy,
      allowParallel: false)
    let sorted = CandidateFinder.sortedMatches(matches, limit: 10)

    XCTAssertEqual(sorted.prefix(tmuxRows.count).map(\.candidate.source), tmuxRows.map(\.source))
    XCTAssertTrue(
      sorted.dropFirst(tmuxRows.count).allSatisfy { $0.candidate.source != "tmux.windows" })
  }

  func testIncrementalCacheKeepsRowsOutsideDisplayLimitForLongerSourceQuery() {
    let tmuxRows = [
      ".dotfiles", "flash", "moria", "beside-agentic",
    ].map { title in
      CandidateFinder.prepare(
        candidate(
          kind: .plugin("tmux_window"),
          source: "tmux.windows",
          name: title,
          subtitle: "scratch:1 · zsh · ~/workspace/\(title)",
          bundleIdentifier: "",
          pid: 4242))
    }
    let topNoise = (0..<40).map { index in
      CandidateMatch(
        candidate: CandidateFinder.prepare(
          candidate(
            kind: .plugin("tmux_window"),
            source: "tmux.windows",
            name: "temporary noise \(index)",
            subtitle: "scratch:\(index) · zsh · /tmp/noise",
            bundleIdentifier: "",
            pid: pid_t(index + 1000))),
        score: 20_000 - index)
    }
    let firstKeystrokeMatches =
      topNoise
      + tmuxRows.map { CandidateMatch(candidate: $0, score: 1_000) }

    let ranked = CandidateFinder.displayAndIncrementalMatches(
      firstKeystrokeMatches,
      limit: 10)

    XCTAssertFalse(
      ranked.display.contains { match in
        tmuxRows.contains { $0.title == match.candidate.title }
      })
    XCTAssertEqual(ranked.incremental.count, firstKeystrokeMatches.count)

    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    let narrowed = CandidateFinder.scoreMatches(
      pool: ranked.incremental.map(\.candidate),
      normalizedQuery: NormalModeDispatcher.normalizedSearchText("moria"),
      fuzzyScore: fuzzy,
      allowParallel: false)
    let sorted = CandidateFinder.sortedMatches(narrowed, limit: 10)

    XCTAssertEqual(sorted.first?.candidate.title, "moria")
  }

  func testTmuxWindowDisplayShowsPrimaryTitleBeforeSecondaryMetadata() {
    let tmux = CandidateFinder.prepare(
      candidate(
        kind: .plugin("tmux_window"),
        source: "tmux.windows",
        name: "flash",
        subtitle: "scratch:2 · zsh · ~/workspace/flash",
        bundleIdentifier: "",
        isLocation: true))

    XCTAssertEqual(
      tmux.displayTitle,
      "[tmux.windows] flash · scratch:2 · zsh · ~/workspace/flash")
  }

  func testBoundedSortMatchesFullSortPrefixForFlashlightMix() {
    var pool: [CandidateMatch] = []
    let names = [
      ("core.apps", CandidateKind.app, "Messages", pid_t(42)),
      ("core.apps", CandidateKind.app, "System Settings", nil),
      ("firefox.tabs", CandidateKind.plugin("browser_tab"), "Gmail", pid_t(55)),
      ("tmux", CandidateKind.plugin("tmux_window"), "scratch:1 flash", pid_t(77)),
      ("notes.notes", CandidateKind.plugin("note"), "Flash notes", nil),
      ("bang", CandidateFinder.bangKind, "!google", nil),
      ("emojis.glyphs", CandidateKind.plugin("emoji"), "🔥 fire", nil),
    ]
    for i in 0..<120 {
      let item = names[i % names.count]
      let candidate = CandidateFinder.prepare(
        candidate(
          kind: item.1,
          source: item.0,
          name: "\(item.2) \(i)",
          subtitle: "test",
          bundleIdentifier: item.0,
          pid: item.3))
      pool.append(CandidateMatch(candidate: candidate, score: 10_000 - (i % 17)))
    }

    let full = CandidateFinder.sortedMatches(pool)
    for limit in [1, 2, 5, 17, 64] {
      let bounded = CandidateFinder.sortedMatches(pool, limit: limit)
      XCTAssertEqual(
        bounded.map(\.candidate.sourceID),
        full.prefix(limit).map(\.candidate.sourceID),
        "bounded sort diverged from full sorted prefix at limit \(limit)")
      XCTAssertEqual(
        bounded.map(\.candidate.title),
        full.prefix(limit).map(\.candidate.title),
        "bounded sort returned a different candidate order at limit \(limit)")
    }
    XCTAssertTrue(CandidateFinder.sortedMatches(pool, limit: 0).isEmpty)
  }

  func testSequentialAndParallelScoreMatchesAgreeForEmojiPool() {
    let pool = (0..<900).map { i in
      CandidateFinder.prepare(
        candidate(
          kind: .plugin("emoji"),
          source: "emojis.glyphs",
          name: "emoji sample \(i) fire flame heart",
          subtitle: "emoji",
          bundleIdentifier: "",
          searchAliases: i % 3 == 0 ? "spark hot" : ""))
    }
    let fuzzy = NormalModeDispatcher.fuzzyScore(normalizedQuery:normalizedCandidate:)
    for query in ["fire", "flame", "spark", "heart", "sample 42", "zzz"] {
      let normalized = NormalModeDispatcher.normalizedSearchText(query)
      let parallel = CandidateFinder.scoreMatches(
        pool: pool,
        normalizedQuery: normalized,
        fuzzyScore: fuzzy,
        allowParallel: true)
      let sequential = CandidateFinder.scoreMatches(
        pool: pool,
        normalizedQuery: normalized,
        fuzzyScore: fuzzy,
        allowParallel: false)
      XCTAssertEqual(
        sequential.map(\.candidate.title),
        parallel.map(\.candidate.title),
        "sequential and parallel candidate streams diverged for \(query)")
      XCTAssertEqual(
        sequential.map(\.score),
        parallel.map(\.score),
        "sequential and parallel scores diverged for \(query)")
    }
  }

  // MARK: - @<type> narrow

  func testTheQueryParsesAtTypeAndPreservesResidualText() {
    let none = NormalModeDispatcher.candidateFinderQuery("inbox")
    XCTAssertNil(none.scope)
    XCTAssertEqual(none.text, "inbox")

    let tabs = NormalModeDispatcher.candidateFinderQuery("@Tabs gmail")
    XCTAssertEqual(tabs.scope, .type("tabs"), "a type reads lowercased")
    XCTAssertEqual(tabs.text, "gmail")

    // Just a confirmed type with no residual: every row of that type.
    let empty = NormalModeDispatcher.candidateFinderQuery("@emojis ")
    XCTAssertEqual(empty.scope, .type("emojis"))
    XCTAssertEqual(empty.text, "")

    // Bare `@` (no token) is no type.
    let dangling = NormalModeDispatcher.candidateFinderQuery("@")
    XCTAssertNil(dangling.scope)
    XCTAssertEqual(dangling.text, "@")
  }

  /// `@<type>` reads every source of the type, across apps; a dotted source
  /// name is no type and matches nothing.
  func testATypeScopeMatchesEverySourceOfThatTypeAndNothingElse() {
    let types = [
      "firefox.tabs": "tabs", "safari.tabs": "tabs", "firefox.history": "history",
      "chrome.bookmarks": "bookmarks",
    ]
    let firefoxTab = candidate(
      kind: .plugin("browser_tab"), source: "firefox.tabs", name: "Inbox",
      subtitle: "browser tab", bundleIdentifier: "org.mozilla.firefox")
    let safariTab = candidate(
      kind: .plugin("browser_tab"), source: "safari.tabs", name: "Docs",
      subtitle: "browser tab", bundleIdentifier: "com.apple.Safari")
    let visit = candidate(
      kind: .plugin("history"), source: "firefox.history", name: "Docs",
      subtitle: "history", bundleIdentifier: "")
    let app = candidate(
      kind: .app, source: "core.apps", name: "Safari", subtitle: "app",
      bundleIdentifier: "com.apple.Safari")

    XCTAssertTrue(SourceScope.type("tabs").matches(firefoxTab, types: types))
    XCTAssertTrue(SourceScope.type("tabs").matches(safariTab, types: types))
    XCTAssertFalse(SourceScope.type("tabs").matches(visit, types: types))
    XCTAssertTrue(SourceScope.type("history").matches(visit, types: types))
    XCTAssertTrue(SourceScope.type("apps").matches(app, types: types))
    XCTAssertFalse(
      SourceScope.type("firefox.tabs").matches(firefoxTab, types: types),
      "a dotted source name is no type")
    XCTAssertFalse(SourceScope.type("firefox").matches(firefoxTab, types: types))
    // A bang binds one source exactly.
    XCTAssertTrue(SourceScope.source("firefox.history").matches(visit, types: types))
    XCTAssertFalse(SourceScope.source("firefox.history").matches(firefoxTab, types: types))
  }

  func testATypeScopeMatchesTheDescriptorsOfItsType() {
    let tabs = CandidateSourceDescriptor(name: "arc.tabs", type: "tabs", kind: .locations)
    XCTAssertTrue(SourceScope.type("tabs").matches(tabs))
    XCTAssertFalse(SourceScope.type("history").matches(tabs))
    XCTAssertTrue(SourceScope.source("ARC.TABS").matches(tabs))
  }

  /// Precedence table mirroring the bundled source declarations: tmux
  /// windows `important`, apps and browser tabs `high`, other plugin
  /// locations `normal`; standard sources stay out of the default band.
  private var bundledPrecedence: CandidateFinder.PrecedenceTable {
    CandidateFinder.PrecedenceTable(
      sources: [
        CandidateSourceDescriptor(
          name: "core.apps", type: "apps", kind: .locations, priority: .high),
        CandidateSourceDescriptor(
          name: "tmux.windows", type: "terminals", kind: .locations, priority: .important),
        CandidateSourceDescriptor(
          name: "firefox.tabs", type: "tabs", kind: .locations, priority: .high),
        CandidateSourceDescriptor(
          name: "safari.tabs", type: "tabs", kind: .locations, priority: .high),
        CandidateSourceDescriptor(name: "projects.locations", type: "locations", kind: .locations),
        CandidateSourceDescriptor(name: "notes.notes", type: "notes", kind: .standard),
        CandidateSourceDescriptor(name: "processes.processes", type: "processes", kind: .standard),
      ],
      overrides: [:],
      aliveBonus: 10)
  }

  private func candidate(
    kind: CandidateKind,
    source: String,
    name: String,
    subtitle: String,
    bundleIdentifier: String,
    pid: pid_t? = nil,
    url: URL? = nil,
    sourcePayload: String? = nil,
    searchAliases: String = "",
    searchKeywords: String = "",
    finishesCommand: Bool = false,
    isLocation: Bool = false,
    isCurrentLocation: Bool = false,
    priority: FlashPriority = .normal,
    effect: CandidateEffect? = nil
  ) -> Candidate {
    Candidate(
      kind: kind,
      sourceID: source,
      source: source,
      pid: pid,
      title: name,
      subtitle: subtitle,
      bundleIdentifier: bundleIdentifier,
      url: url,
      sourcePayload: sourcePayload,
      searchAliases: searchAliases,
      searchKeywords: searchKeywords,
      finishesCommand: finishesCommand,
      isLocation: isLocation,
      isCurrentLocation: isCurrentLocation,
      priority: priority,
      effect: effect)
  }
}

private enum DummyRunningApplication {
  static var app: NSRunningApplication {
    NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier != nil }
      ?? NSRunningApplication.current
  }
}

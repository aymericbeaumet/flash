import AppKit
import FlashCore
import XCTest

@testable import flash

final class FlashlightIconCacheTests: XCTestCase {
  func testResolvesIconsForAppAndFileBackedRowsAndCachesThem() {
    let cache = FlashlightIconCache()

    // @apps (bundle id)
    let finderApp = Candidate(
      kind: .app, sourceID: "core.apps", source: "apps",
      title: "Finder", subtitle: "Application", bundleIdentifier: "com.apple.finder")
    let first = cache.icon(for: finderApp)
    let second = cache.icon(for: finderApp)
    XCTAssertNotNil(first)
    XCTAssertTrue(first === second, "repeated bundle lookups hit cache")

    // @contacts, @notes, @reminders, @shortcuts via bundle_id
    for (source, bundleID) in [
      ("contacts.cards", "com.apple.AddressBook"),
      ("notes.notes", "com.apple.Notes"),
      ("reminders.tasks", "com.apple.reminders"),
      ("shortcuts.entries", "com.apple.shortcuts"),
      ("safari.tabs", "com.apple.Safari"),
    ] {
      let row = Candidate(
        kind: .plugin("item"), sourceID: "plugin:test", source: source,
        title: "Sample", subtitle: source, bundleIdentifier: bundleID)
      XCTAssertNotNil(cache.icon(for: row), "expected icon for \(source) (\(bundleID))")
    }

    // @terminals attached (via switcherIcon hook) and detached (fallback to terminal app)
    var askedPID: pid_t?
    let attachedTerm = Candidate(
      kind: .plugin("tmux_window"), sourceID: "plugin:tmux", source: "tmux.windows",
      pid: 4242, title: "flash", subtitle: "scratch:1",
      url: URL(string: "tmux://window/local%7Cscratch:%401"))
    let sentinel = first!
    let termIcon = cache.icon(for: attachedTerm) { pid in
      askedPID = pid
      return sentinel
    }
    XCTAssertEqual(askedPID, 4242)
    XCTAssertTrue(termIcon === sentinel)

    let detachedTerm = Candidate(
      kind: .plugin("tmux_window"), sourceID: "plugin:tmux", source: "tmux.windows",
      pid: nil, title: "detached", subtitle: "bg:1",
      url: URL(string: "tmux://window/local%7Cbg:%402"))
    XCTAssertNotNil(
      cache.icon(for: detachedTerm, defaultIcon: .terminal),
      "detached tmux falls back to declarative defaultIcon(.terminal)")

    // @files (file:// URL by extension UTType + .app bundle path)
    let fileRow = Candidate(
      kind: .plugin("file"), sourceID: "core.files", source: "files",
      title: "report.pdf", subtitle: "~/Documents",
      url: URL(fileURLWithPath: "/tmp/nonexistent-flash-report.pdf"))
    XCTAssertNotNil(cache.icon(for: fileRow))

    let appBundleFile = Candidate(
      kind: .plugin("file"), sourceID: "core.files", source: "files",
      title: "Safari.app", subtitle: "/Applications",
      url: URL(
        fileURLWithPath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app"))
    XCTAssertNotNil(cache.icon(for: appBundleFile))

    // @history / @bookmarks (https:// URL → default browser icon)
    let historyRow = Candidate(
      kind: .plugin("history"), sourceID: "plugin:browsers", source: "firefox.history",
      title: "Example", subtitle: "https://example.com",
      url: URL(string: "https://example.com"))
    XCTAssertNotNil(cache.icon(for: historyRow))

    // AI, web, and user bangs (all resolved via declarative `Candidate.icon`)
    let claudeBang = Candidate(
      kind: CandidateFinder.bangKind, sourceID: "bang:claude", source: "bang",
      title: "!claude", subtitle: "Claude", sourcePayload: "claude",
      icon: .bundles(["com.anthropic.claudefordesktop"], fallbackScheme: "https"))
    XCTAssertNotNil(cache.icon(for: claudeBang))

    let webBang = Candidate(
      kind: CandidateFinder.bangKind, sourceID: "bang:searchproviders", source: "bang",
      title: "!g", subtitle: "Google", sourcePayload: "g",
      icon: .scheme("https"))
    XCTAssertNotNil(cache.icon(for: webBang))

    let userBangs = UserBangs.candidates([
      "jira": Config.Flashlight.Bang(url: "https://jira.example.com/?q={query}", description: "")
    ])
    XCTAssertEqual(userBangs.first?.icon, .scheme("https"))
    XCTAssertNotNil(userBangs.first.flatMap { cache.icon(for: $0) })

    // @processes GUI app row (via bundle_id) vs headless daemon & group row
    let processAppRow = Candidate(
      kind: .plugin("process"), sourceID: "plugin:processes",
      source: "processes.processes",
      title: "Finder", subtitle: "App · pid 99", bundleIdentifier: "com.apple.finder",
      sourcePayload: "99:100")
    XCTAssertNotNil(cache.icon(for: processAppRow))

    let processGroupRow = Candidate(
      kind: .plugin("process"), sourceID: "plugin:processes",
      source: "processes.processes",
      title: "node (all 3 processes)", subtitle: "pids 10, 11, 12",
      sourcePayload: "group:10:1,11:2,12:3")
    XCTAssertNil(cache.icon(for: processGroupRow))

    let headlessDaemonRow = Candidate(
      kind: .plugin("process"), sourceID: "plugin:processes",
      source: "processes.processes",
      title: "sleep", subtitle: "pid 999999", sourcePayload: "999999:1")
    XCTAssertNil(cache.icon(for: headlessDaemonRow))

    cache.removeAll()
  }

  func testReturnsNilForNonAppRowsAndScopeCompletions() {
    let cache = FlashlightIconCache()
    let nonAppRows: [Candidate] = [
      Candidate(
        kind: .plugin("emoji"), sourceID: "plugin:emojis", source: "emojis.entries",
        title: "🔥 fire", subtitle: "Emoji"),
      Candidate(
        kind: .plugin("snippet"), sourceID: "plugin:snippets", source: "snippets.entries",
        title: "addr", subtitle: "Snippet"),
      Candidate(
        kind: .plugin("clipboard"), sourceID: "plugin:clipboard", source: "clipboard",
        title: "Copied text", subtitle: "Clipboard"),
      Candidate(
        kind: .plugin("system"), sourceID: "plugin:system", source: "system.actions",
        title: "Lock Screen", subtitle: "System"),
      Candidate(
        kind: .plugin("network"), sourceID: "plugin:sysinfo", source: "sysinfo.network",
        title: "192.168.1.10", subtitle: "en0"),
      Candidate(
        kind: CandidateFinder.answerKind, sourceID: "plugin:answers", source: "answers",
        title: "42", subtitle: "21 + 21"),
      Candidate(
        kind: CandidateFinder.sourceKind, sourceID: "core.sources", source: "source",
        title: "@tabs", subtitle: "firefox", sourcePayload: "tabs"),
      Candidate(
        kind: CandidateFinder.bangKind, sourceID: "bang:core", source: "bang",
        title: "!f", subtitle: "Search files", sourcePayload: "f"),
      Candidate(
        kind: CandidateFinder.bangKind, sourceID: "bang:processes", source: "bang",
        title: "!pkill", subtitle: "Kill a process", sourcePayload: "pkill"),
    ]
    for row in nonAppRows {
      XCTAssertNil(cache.icon(for: row), "row \(row.title) (\(row.sourceID)) should stay icon-free")
    }
  }

  func testNativeAppItemBundleIDDoesNotAlterFrecencyKey() {
    let contactRow = Candidate(
      kind: .plugin("contact"), sourceID: "plugin:contacts", source: "contacts.cards",
      title: "Ada Lovelace", subtitle: "ada@example.com",
      bundleIdentifier: "com.apple.AddressBook", sourcePayload: "card-1")
    XCTAssertEqual(contactRow.bundleIdentifier, "com.apple.AddressBook")
    XCTAssertNil(
      FrecencyMapper.itemKey(for: contactRow),
      "bundle_id on non-.app rows must not collide with the app's own frecency key")
  }
}

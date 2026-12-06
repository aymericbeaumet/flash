import Carbon
import Contacts
import Foundation
import XCTest

@testable import flash

/// `HostAppItems` (`notes`, `reminders`, `contacts`): what the native plugins
/// read of each app, when macOS is asked, and how listings are bounded. The
/// apps are stubs: no test here reads the Mac's notes, reminders or contacts,
/// runs a script or shows a prompt.
final class HostAppItemsTests: XCTestCase {
  private func host(_ kind: HostAppItemKind, _ stub: AppItemStub) -> HostAppItems {
    AppItemStub.host(kind, stub)
  }

  private func list(_ host: HostAppItems) -> HostAppItems.Listing {
    let listed = expectation(description: "list \(host.kind)")
    var result: HostAppItems.Listing = .failed("unanswered")
    host.queue.async {
      result = host.list()
      listed.fulfill()
    }
    wait(for: [listed], timeout: 5)
    return result
  }

  private func access(_ host: HostAppItems) -> GrantAccess {
    let read = expectation(description: "access \(host.kind)")
    var result: GrantAccess = .denied
    host.queue.async {
      result = host.access()
      read.fulfill()
    }
    wait(for: [read], timeout: 5)
    return result
  }

  private func requestAccess(_ host: HostAppItems) -> GrantAccess {
    let answered = expectation(description: "requestAccess \(host.kind)")
    var result: GrantAccess = .denied
    host.queue.async {
      host.requestAccess { access in
        result = access
        answered.fulfill()
      }
    }
    wait(for: [answered], timeout: 5)
    return result
  }

  private func show(_ host: HostAppItems, id: String) -> String? {
    let shown = expectation(description: "show \(host.kind) \(id)")
    var failure: String?
    HostAppItems.showQueue.async {
      host.show(id: id) { error in
        failure = error
        shown.fulfill()
      }
    }
    wait(for: [shown], timeout: 5)
    return failure
  }

  // MARK: - Reading

  func testTheAccessAndAListAreReadOffMainInTheAppsOrder() throws {
    let stub = AppItemStub.corpus(.reminders)
    let reminders = host(.reminders, stub)
    XCTAssertEqual(access(reminders), .granted)
    guard case .items(let items, let truncated) = list(reminders) else {
      return XCTFail("expected items")
    }
    XCTAssertFalse(truncated)
    XCTAssertEqual(items.count, 2)
    XCTAssertEqual(items[0].id, "5F8A-R1")
    XCTAssertEqual(items[0].title, "Buy milk")
    XCTAssertEqual(items[0].list, "Inbox")
    XCTAssertEqual(items[0].listIndex, 0)
    XCTAssertEqual(items[0].created, Date(timeIntervalSince1970: 1_800_000_000))
    XCTAssertNil(items[1].created)
    XCTAssertEqual(stub.lists, 1)
    XCTAssertEqual(stub.asks, 0, "a read never asks")
    XCTAssertFalse(stub.calledOnMain)

    guard case .items(let noteItems, _) = list(host(.notes, AppItemStub.corpus(.notes))) else {
      return XCTFail("expected note items")
    }
    XCTAssertEqual(noteItems.count, 2)

    guard case .items(let cardItems, _) = list(host(.contacts, AppItemStub.corpus(.contacts)))
    else {
      return XCTFail("expected contact items")
    }
    XCTAssertEqual(cardItems.count, 2)
    XCTAssertEqual(cardItems[0].searchAliases, "Ada Lovelace ada@example.test 14155550123")
    XCTAssertEqual(cardItems[1].searchAliases, "")
  }

  func testContactFieldsBecomeBoundedSearchAliases() throws {
    let contact = CNMutableContact()
    contact.givenName = "Ada"
    contact.familyName = "Lovelace"
    contact.nickname = "Enchantress"
    contact.organizationName = "Analytical Engines"
    contact.jobTitle = "Mathematician"
    contact.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: "ada@example.test")]
    contact.phoneNumbers = [
      CNLabeledValue(label: CNLabelHome, value: CNPhoneNumber(stringValue: "+1 (415) 555-0123"))
    ]
    let card = try XCTUnwrap(LiveContactsItems.item(for: contact))
    XCTAssertEqual(card.title, "Ada Lovelace")
    XCTAssertEqual(
      card.searchAliases,
      "Ada Lovelace Enchantress Analytical Engines Mathematician ada@example.test 14155550123")

    let stub = AppItemStub(
      access: .granted,
      items: [
        HostAppItem(id: "1", title: "Ada", searchAliases: String(repeating: "é", count: 4096))
      ]
    )
    guard case .items(let listed, _) = list(host(.contacts, stub)) else {
      return XCTFail("expected items")
    }
    XCTAssertEqual(listed[0].searchAliases.utf8.count, PluginProtocol.maxTitleBytes)
  }

  /// Each app answers on its own queue: a Notes script still running holds
  /// up neither Reminders nor Contacts.
  func testASlowAppHoldsUpNoOther() {
    let notesStub = AppItemStub.corpus(.notes)
    let gate = DispatchSemaphore(value: 0)
    notesStub.gate = gate
    let notes = host(.notes, notesStub)
    let contacts = host(.contacts, AppItemStub.corpus(.contacts))
    let listed = expectation(description: "notes listed")
    notes.queue.async {
      _ = notes.list()
      listed.fulfill()
    }
    waitUntilTrue("the notes listing began") { notesStub.lists == 1 }
    guard case .items(let cards, _) = list(contacts) else {
      gate.signal()
      return XCTFail("expected contacts")
    }
    XCTAssertEqual(cards.count, 2)
    gate.signal()
    wait(for: [listed], timeout: 5)
  }

  func testAListingHoldsTheFirstItemsWithinItsBounds() throws {
    func item(_ index: Int, title: String = "Item") -> HostAppItem {
      HostAppItem(id: "I\(index)", title: title)
    }
    let exactStub = AppItemStub(
      access: .granted, items: (0..<HostAppItems.maxItems).map { item($0) })
    guard case .items(let exact, let exactTruncated) = list(host(.notes, exactStub)) else {
      return XCTFail("expected exact items")
    }
    XCTAssertEqual(exact.count, HostAppItems.maxItems)
    XCTAssertFalse(exactTruncated)

    let overStub = AppItemStub(
      access: .granted, items: (0...HostAppItems.maxItems).map { item($0) })
    guard case .items(let over, let overTruncated) = list(host(.notes, overStub)) else {
      return XCTFail("expected over items")
    }
    XCTAssertEqual(over.count, HostAppItems.maxItems)
    XCTAssertTrue(overTruncated)
    XCTAssertEqual(over.first?.id, "I0", "the app's order is kept")
    XCTAssertEqual(over.last?.id, "I\(HostAppItems.maxItems - 1)")

    // Titles and list names cut cleanly at a character boundary.
    let wide = String(repeating: "é", count: PluginProtocol.maxTitleBytes)
    let wideStub = AppItemStub(
      access: .granted, items: [HostAppItem(id: "R", title: wide, list: wide, listIndex: 3)])
    guard case .items(let cut, _) = list(host(.reminders, wideStub)) else {
      return XCTFail("expected cut item")
    }
    XCTAssertEqual(cut[0].title.utf8.count, PluginProtocol.maxTitleBytes, "cut at a character")
    XCTAssertTrue(wide.hasPrefix(cut[0].title))
    XCTAssertEqual(cut[0].list?.utf8.count, PluginProtocol.maxTitleBytes)
  }

  func testAListWithoutTheGrantAnswersTheAccessAloneAndNeverAsks() {
    for access in [GrantAccess.denied, .undetermined] {
      let stub = AppItemStub(access: access, items: [HostAppItem(id: "N", title: "Secret")])
      XCTAssertEqual(list(host(.notes, stub)), .noAccess(access))
      XCTAssertEqual(stub.asks, 0)
      XCTAssertEqual(stub.lists, 0)
    }
  }

  func testAFailedReadIsReported() {
    let stub = AppItemStub(access: .granted)
    stub.listing = .failed("applescript status=124 timed out")
    XCTAssertEqual(list(host(.notes, stub)), .failed("applescript status=124 timed out"))
    // Access revoked between the check and the read.
    stub.listing = .denied
    XCTAssertEqual(list(host(.notes, stub)), .noAccess(.denied))
  }

  // MARK: - Asking

  func testRequestAccessAsksOnceAndCoalescesWaiters() {
    for kind in HostAppItemKind.allCases {
      let stub = AppItemStub(access: .undetermined)
      let items = host(kind, stub)
      XCTAssertEqual(access(items), .undetermined)
      XCTAssertEqual(requestAccess(items), .granted)
      XCTAssertEqual(stub.asks, 1)
      // Answered once: nothing asks again.
      XCTAssertEqual(requestAccess(items), .granted)
      XCTAssertEqual(stub.asks, 1)
      XCTAssertFalse(stub.calledOnMain)
    }
  }

  func testARefusalIsDeniedAndNeverAskedAgain() {
    let stub = AppItemStub(access: .undetermined, grants: false)
    let contacts = host(.contacts, stub)
    for _ in 0..<2 {
      XCTAssertEqual(requestAccess(contacts), .denied)
    }
    XCTAssertEqual(stub.asks, 1)
  }

  func testRequestsMadeWhileThePromptIsOpenShareItsAnswer() {
    let stub = AppItemStub(access: .undetermined, holdsAnswer: true)
    let reminders = host(.reminders, stub)
    let lock = NSLock()
    var replies: [GrantAccess] = []
    let answered = expectation(description: "both requests")
    answered.expectedFulfillmentCount = 2
    for _ in 0..<2 {
      reminders.queue.async {
        reminders.requestAccess { access in
          lock.lock()
          replies.append(access)
          lock.unlock()
          answered.fulfill()
        }
      }
    }
    reminders.drain()
    XCTAssertEqual(stub.asks, 1, "one prompt")
    // The queue stays free while the prompt is up.
    XCTAssertEqual(access(reminders), .undetermined)
    stub.answer()
    wait(for: [answered], timeout: 5)
    XCTAssertEqual(replies, [.granted, .granted])
  }

  // MARK: - Showing

  func testShowBringsTheAppForwardOnAnItemOfAnAppFlashMayRead() {
    let stub = AppItemStub.corpus(.notes)
    let notes = host(.notes, stub)
    let id = "x-coredata://4F1C/ICNote/p12"
    XCTAssertNil(show(notes, id: id))
    XCTAssertEqual(stub.shown, [id])
    stub.failure = "applescript status=1 no such note"
    XCTAssertEqual(show(notes, id: id), "applescript status=1 no such note")

    // Invalid IDs are rejected before touching the provider.
    for bad in ["", "a\nb", "a\u{0}b", "a\u{7F}", String(repeating: "a", count: 1_025)] {
      XCTAssertEqual(show(notes, id: bad), "invalid notes item id", bad)
    }

    // Without the grant nothing is sent to the app: a Notes script would
    // raise macOS's prompt.
    for access in [GrantAccess.undetermined, .denied] {
      let refused = AppItemStub(access: access)
      XCTAssertEqual(show(host(.notes, refused), id: id), "notes show requires access")
      XCTAssertEqual(refused.shown, [])
      XCTAssertEqual(refused.asks, 0)
    }
  }

  /// A pick never waits behind a listing in flight: Notes' script can run
  /// for seconds on the app's queue.
  func testAShowNeverWaitsBehindAListingInFlight() {
    let stub = AppItemStub.corpus(.notes)
    let gate = DispatchSemaphore(value: 0)
    stub.gate = gate
    let notes = host(.notes, stub)
    let listed = expectation(description: "notes listed")
    notes.queue.async {
      _ = notes.list()
      listed.fulfill()
    }
    waitUntilTrue("the listing began") { stub.lists == 1 }
    XCTAssertNil(show(notes, id: "x-coredata://4F1C/ICNote/p12"))
    XCTAssertEqual(stub.shown, ["x-coredata://4F1C/ICNote/p12"])
    XCTAssertFalse(stub.calledOnMain)
    gate.signal()
    wait(for: [listed], timeout: 5)
  }

  /// The URL a reminder or a card opens by takes its identifier whole: one
  /// that would add a path, a query or a fragment opens nothing.
  func testAnItemsURLTakesItsIdentifierWhole() {
    XCTAssertEqual(
      LiveRemindersItems.url(id: "5F8A-91C2")?.absoluteString,
      "x-apple-reminderkit://REMCDReminder/5F8A-91C2")
    XCTAssertEqual(
      LiveContactsItems.url(id: "5F8A:ABPerson")?.absoluteString,
      "addressbook://5F8A:ABPerson?appIntentShow")
    for id in ["", "5F8A/../x", "5F8A?x=1", "5F8A#x", "5F 8A", "5F8A%2F", "é", "a@b"] {
      XCTAssertNil(LiveRemindersItems.url(id: id), id)
      XCTAssertNil(LiveContactsItems.url(id: id), id)
    }
  }

  // MARK: - Notes

  /// `id<TAB>name` per line, as the list script prints them; a line without
  /// both fields is no note.
  func testTheNotesListingIsReadLineByLine() {
    XCTAssertEqual(
      LiveNotesItems.items(
        listing: "note-1\tFirst\nmalformed\nnote-2\t Second \n\tMissing ID\nnote-3\t\n\n"),
      [
        HostAppItem(id: "note-1", title: "First"), HostAppItem(id: "note-2", title: " Second"),
      ])
    XCTAssertEqual(LiveNotesItems.items(listing: ""), [])
    XCTAssertEqual(LiveNotesItems.items(listing: " \nmalformed\n"), [])
    // A name may hold a tab: only the first one separates.
    XCTAssertEqual(
      LiveNotesItems.items(listing: "n\ta\tb"), [HostAppItem(id: "n", title: "a\tb")])
  }

  func testTheNotesScriptsOutputIsItsItemsARefusalOrAFailure() {
    XCTAssertEqual(
      LiveNotesItems.listing(
        of: AppleScriptOutput(status: 0, stdout: "n\tGroceries\n", stderr: "")),
      .items([HostAppItem(id: "n", title: "Groceries")]))
    XCTAssertEqual(
      LiveNotesItems.listing(
        of: AppleScriptOutput(
          status: 1, stdout: "",
          stderr: "execution error: Not authorized to send Apple events to Notes. (-1743)\n")),
      .denied)
    XCTAssertEqual(Int(errAEEventNotPermitted), -1743)
    let timedOut = AppleScriptOutput(
      status: AppleScriptOutput.timeoutStatus, stdout: "", stderr: "timed out\n")
    XCTAssertEqual(LiveNotesItems.listing(of: timedOut), .failed(timedOut.failure ?? ""))
    XCTAssertEqual(LiveNotesItems.listTimeout, 30)
    XCTAssertEqual(LiveNotesItems.showTimeout, 10)
  }

  /// Each Apple Event is a round trip Notes answers on its main thread: a
  /// per-note loop over a few hundred notes took 10–30 s per listing (the
  /// resident logged a slow refresh at 18 s p50 and hit the 30 s timeout)
  /// and left Notes unresponsive meanwhile. The listing reads the ids and
  /// names of `every note` of an account in bulk and pairs them by index,
  /// and never asks a single note for a property.
  func testNotesListingReadsEveryNoteInBulkNotOnePerNote() {
    let script = NotesScripts.list
    XCTAssertTrue(script.contains("set ids to id of every note of acc"), script)
    XCTAssertTrue(script.contains("set names to name of every note of acc"), script)
    XCTAssertTrue(script.contains("repeat with i from 1 to count of ids"), script)
    XCTAssertFalse(script.contains("repeat with n in notes of acc"), script)
    XCTAssertFalse(script.contains("id of n"), script)
    XCTAssertFalse(script.contains("name of n"), script)
    // The output contract the reader takes is unchanged: id, tab, name.
    XCTAssertTrue(script.contains("& tab &"), script)
    XCTAssertTrue(script.contains("set AppleScript's text item delimiters to linefeed"), script)
    // A listing never launches Notes.
    XCTAssertTrue(script.hasPrefix("if application \"Notes\" is not running then return \"\""))
  }

  /// The identifier a plugin sends reaches the script as a literal.
  func testTheShowScriptQuotesItsIdentifier() {
    XCTAssertTrue(NotesScripts.show(id: "x\"y\\z").contains("show note id \"x\\\"y\\\\z\""))
    let hostile = NotesScripts.show(id: "p1\"\ndelete every note\n\"")
    XCTAssertTrue(hostile.contains(#"show note id "p1\"\ndelete every note\n\"""#), hostile)
    XCTAssertEqual(
      hostile.components(separatedBy: "\n").count,
      NotesScripts.show(id: "p1").components(separatedBy: "\n").count,
      "no line of the plugin's own")
  }

  func testAutomationConsentReadsMacOSAnswer() {
    XCTAssertEqual(AutomationConsent.access(status: noErr), .granted)
    XCTAssertEqual(AutomationConsent.access(status: OSStatus(errAEEventNotPermitted)), .denied)
    XCTAssertEqual(
      AutomationConsent.access(status: OSStatus(errAEEventWouldRequireUserConsent)),
      .undetermined)
    XCTAssertEqual(AutomationConsent.access(status: OSStatus(procNotFound)), .undetermined)
  }

  // MARK: - Live mechanisms and entitlements

  /// The resident's own mechanisms read nothing, ask nothing, run no script
  /// and open no app inside the test runner, whoever reaches them.
  func testTheLiveMechanismsAreInertInsideTheTestRunner() {
    XCTAssertFalse(LiveAppItems.mechanismsAllowed)
    let providers = LiveAppItems.providers()
    XCTAssertEqual(Set(providers.keys), Set(HostAppItemKind.allCases))
    for (kind, live) in providers {
      XCTAssertEqual(live.access(), .denied, kind.rawValue)
      XCTAssertEqual(live.list(), .failed(LiveAppItems.inertReason), kind.rawValue)
      let answered = expectation(description: "\(kind) no prompt")
      live.requestAccess { granted in
        XCTAssertFalse(granted)
        answered.fulfill()
      }
      let shown = expectation(description: "\(kind) nothing shown")
      live.show(id: "5F8A") { failure in
        XCTAssertEqual(failure, LiveAppItems.inertReason)
        shown.fulfill()
      }
      wait(for: [answered, shown], timeout: 5)
    }
    XCTAssertFalse(LiveNotesItems().canRequestAccess())
  }

  /// macOS kills an app that reads Contacts or Reminders without saying why
  /// (macOS 14 reads the full-access Reminders key, macOS 13 the original
  /// one), and the hardened runtime denies them without the entitlements.
  func testTheBundleExplainsAndEntitlesTheReads() throws {
    let resources = TestPaths.repoRoot
      .appendingPathComponent("Resources")
    func plist(_ name: String) throws -> [String: Any] {
      let data = try Data(contentsOf: resources.appendingPathComponent(name))
      return try XCTUnwrap(
        try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }
    let info = try plist("Info.plist")
    XCTAssertNotNil(info["NSContactsUsageDescription"] as? String)
    XCTAssertNotNil(info["NSRemindersFullAccessUsageDescription"] as? String)
    XCTAssertEqual(
      info["NSRemindersUsageDescription"] as? String,
      info["NSRemindersFullAccessUsageDescription"] as? String)
    XCTAssertTrue(
      (info["NSAppleEventsUsageDescription"] as? String)?.contains("Notes") == true)
    let entitlements = try plist("Flash.entitlements")
    XCTAssertEqual(
      entitlements["com.apple.security.personal-information.addressbook"] as? Bool, true)
    XCTAssertEqual(
      entitlements["com.apple.security.personal-information.calendars"] as? Bool, true)
  }
}

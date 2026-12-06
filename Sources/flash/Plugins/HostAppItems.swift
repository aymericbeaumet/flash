import AppKit
import Carbon
import Contacts
import EventKit
import Foundation

/// An Apple app whose items a native plugin lists through the host: Notes,
/// Reminders and Contacts. Flash holds the grant (Automation of Notes,
/// Reminders, Contacts).
enum HostAppItemKind: String, CaseIterable, Sendable {
  case notes
  case reminders
  case contacts

  /// The grant as macOS names it, for the log.
  var grant: String {
    switch self {
    case .notes: return "Notes"
    case .reminders: return "Reminders"
    case .contacts: return "Contacts"
    }
  }
}

/// One item as its reader saw it. What a plugin receives of it is
/// `HostAppItems.wire`: an identifier, the one line the app shows it by,
/// plus ordering for reminders and searchable fields for contacts.
struct HostAppItem: Equatable {
  /// Selects the item in its app again (`show`).
  var id: String
  /// A note's name, a reminder's title, the name Contacts shows for a card.
  var title: String
  /// A reminder's list: its title, and its position among Reminders' lists
  /// (nil when Reminders no longer names it).
  var list: String?
  var listIndex: Int?
  /// When a reminder was created.
  var created: Date?
  /// Contact details indexed as search aliases.
  var searchAliases: String = ""
}

/// What one listing found.
enum HostAppItemListing: Equatable {
  /// In the app's own order.
  case items([HostAppItem])
  case denied
  case failed(String)
}

/// Reads one app's items. The blocking calls run on `HostAppItems`' queue,
/// never main, but for a `show` and the `access` it reads first, which run
/// on `HostAppItems.showQueue` beside a listing; nothing here asks macOS
/// for access but `requestAccess`. The
/// resident wires the live readers at launch; nothing is wired inside the
/// test runner, where a test injects its own and no test reads the Mac's
/// notes, reminders or contacts, runs a script or shows a prompt.
protocol AppItemProviding: AnyObject {
  /// Whether Flash may read the app now, as macOS answers without asking.
  func access() -> GrantAccess
  /// Whether macOS can be asked now. Notes answers an Automation request
  /// only while it runs.
  func canRequestAccess() -> Bool
  /// Ask macOS (its prompt names Flash); `done` gets whether access was
  /// granted, on any queue.
  func requestAccess(_ done: @escaping (Bool) -> Void)
  func list() -> HostAppItemListing
  /// Bring the app forward on the item with `id`; `done` gets nil, or why
  /// it failed, on any queue.
  func show(id: String, done: @escaping (String?) -> Void)
}

/// One app's items for its host RPC: plugins never reach the app or its
/// framework themselves, and the grant stays Flash's. Every read runs on
/// the kind's own serial queue, never main, so a slow Notes script never
/// holds up Reminders.
///
/// Sendable by confinement: every stored property is immutable or touched
/// on `queue` alone.
final class HostAppItems: @unchecked Sendable {
  /// The most items one listing returns.
  static let maxItems = 10_000
  /// The longest identifier `show` takes.
  static let maxIDBytes = 1_024
  /// A listing this slow is logged as a warning.
  static let slowListMs = 1_000
  /// Where a `show` runs, for every app: a pick never waits behind a
  /// listing in flight on the app's queue, and Notes' script can take
  /// seconds.
  static let showQueue = DispatchQueue(
    label: "flash.app-items.show", qos: .userInitiated, attributes: .concurrent)

  /// What a `list` answers.
  enum Listing: Equatable {
    /// The items in the app's own order, and whether later ones were left out.
    case items([HostAppItem], truncated: Bool)
    case noAccess(GrantAccess)
    case failed(String)
  }

  let kind: HostAppItemKind
  let queue: DispatchQueue
  private let provider: any AppItemProviding
  // Confined to `queue`.
  private var prompt = PendingGrantRequest()

  init(kind: HostAppItemKind, provider: any AppItemProviding, queue: DispatchQueue? = nil) {
    self.kind = kind
    self.provider = provider
    // `.userInitiated`: a plugin's search or command waits on its read.
    self.queue =
      queue ?? DispatchQueue(label: "flash.app-items.\(kind.rawValue)", qos: .userInitiated)
  }

  /// Runs on `queue`.
  func access() -> GrantAccess { provider.access() }

  /// Runs on `queue`.
  func canRequestAccess() -> Bool { provider.canRequestAccess() }

  /// Ask macOS when Flash never asked; `done` gets the access once the user
  /// answered, on `queue`. Runs on `queue`, which stays free while the
  /// prompt is up.
  func requestAccess(_ done: @escaping (GrantAccess) -> Void) {
    let access = provider.access()
    guard access == .undetermined else { return done(access) }
    guard prompt.join({ done($0 ? .granted : .denied) }) else { return }
    let grant = kind.grant
    FlashLog.info("[apple] asking for \(grant) access")
    provider.requestAccess { [weak self] granted in
      guard let self else { return }
      self.queue.async {
        FlashLog.info("[apple] \(grant) access \(granted ? "granted" : "denied")")
        for waiter in self.prompt.finish() { waiter(granted) }
      }
    }
  }

  /// List the items. Runs on `queue`; never asks.
  func list() -> Listing {
    let access = provider.access()
    guard access == .granted else { return .noAccess(access) }
    switch provider.list() {
    case .items(let items):
      let truncated = items.count > Self.maxItems
      let bounded = (truncated ? Array(items.prefix(Self.maxItems)) : items).map { item in
        HostAppItem(
          id: item.id,
          title: HostCalendarEvents.cut(item.title, toBytes: PluginProtocol.maxTitleBytes),
          list: item.list.map {
            HostCalendarEvents.cut($0, toBytes: PluginProtocol.maxTitleBytes)
          },
          listIndex: item.listIndex,
          created: item.created,
          searchAliases: HostCalendarEvents.cut(
            item.searchAliases, toBytes: PluginProtocol.maxTitleBytes))
      }
      return .items(bounded, truncated: truncated)
    case .denied:
      return .noAccess(.denied)
    case .failed(let reason):
      FlashLog.warn("[apple] \(kind.rawValue) list failed: \(reason)")
      return .failed(reason)
    }
  }

  /// Bring the app forward on the item with `id`; `done` gets nil, or why it
  /// failed, on any queue. Runs on `showQueue`. Only an app Flash may read
  /// is asked: a Notes script sent without the grant would raise macOS's
  /// prompt.
  func show(id: String, done: @escaping (String?) -> Void) {
    guard Self.isShowableID(id) else {
      return done("invalid \(kind.rawValue) item id")
    }
    guard provider.access() == .granted else {
      return done("\(kind.rawValue) show requires access")
    }
    provider.show(id: id, done: done)
  }

  /// Wait for every queued read: tests only.
  func drain() { queue.sync {} }

  /// Check whether every store in `stores` is present and currently has
  /// `.granted` access without prompting macOS or blocking the caller's
  /// thread. Each check runs on `showQueue` (never behind a slow listing in
  /// flight on `items.queue`); `completion` runs on main.
  static func checkGranted(
    _ stores: [HostAppItems?],
    completion: @escaping (Bool) -> Void
  ) {
    // `completion` runs on main alone below.
    nonisolated(unsafe) let completion = completion
    @Sendable func check(index: Int) {
      guard index < stores.count else {
        DispatchQueue.main.async { completion(true) }
        return
      }
      guard let items = stores[index] else {
        DispatchQueue.main.async { completion(false) }
        return
      }
      Self.showQueue.async {
        guard items.access() == .granted else {
          DispatchQueue.main.async { completion(false) }
          return
        }
        check(index: index + 1)
      }
    }
    check(index: 0)
  }

  /// Whether `id` is one `show` takes: 1 to `maxIDBytes` bytes, none of
  /// them a control character.
  static func isShowableID(_ id: String) -> Bool {
    !id.isEmpty && id.utf8.count <= maxIDBytes
      && !id.unicodeScalars.contains { $0.properties.generalCategory == .control }
  }
}

// MARK: - The resident's readers

/// The resident's mechanisms, inert inside the test runner, whoever reaches
/// them: no access, no prompt, no read, no script, no app opened.
enum LiveAppItems {
  /// False inside the test runner.
  static let mechanismsAllowed = NSClassFromString("XCTestCase") == nil
  static let inertReason = "app items are inert inside the test runner"

  static func providers() -> [HostAppItemKind: any AppItemProviding] {
    [.notes: LiveNotesItems(), .reminders: LiveRemindersItems(), .contacts: LiveContactsItems()]
  }

  /// An identifier a URL scheme takes whole: letters, digits and the marks
  /// EventKit and Contacts use in theirs, so it adds no path, query or
  /// fragment to the URL built around it.
  static func isURLSafeID(_ id: String) -> Bool {
    !id.isEmpty
      && id.unicodeScalars.allSatisfy { scalar in
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
          || ("0"..."9").contains(scalar) || ":._-".unicodeScalars.contains(scalar)
      }
  }

  /// Open `url` in its app.
  static func open(_ url: URL?, done: @escaping (String?) -> Void) {
    guard mechanismsAllowed else { return done(inertReason) }
    guard let url else { return done("no URL for the item") }
    // `done` only replies to the plugin.
    nonisolated(unsafe) let done = done
    // NSWorkspace's asynchronous open, started on main as the flashlight's
    // other opens are.
    DispatchQueue.main.async {
      NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
        done(error?.localizedDescription)
      }
    }
  }
}

/// Notes: fixed AppleScript through the in-process runner, since Notes has
/// no framework API. macOS asks once whether Flash may control Notes
/// (Automation), and answers only while Notes runs.
final class LiveNotesItems: AppItemProviding {
  static let bundleID = "com.apple.Notes"
  static let listTimeout: TimeInterval = 30
  static let showTimeout: TimeInterval = 10

  func access() -> GrantAccess {
    guard LiveAppItems.mechanismsAllowed else { return .denied }
    return AutomationConsent.access(toBundleID: Self.bundleID, ask: false)
  }

  /// The running-app gate: macOS has nobody to ask about while Notes is not
  /// running, and nothing here launches it.
  func canRequestAccess() -> Bool {
    guard LiveAppItems.mechanismsAllowed else { return false }
    return !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
  }

  /// macOS's Automation prompt blocks its caller until the user answers, so
  /// it waits on a global queue rather than the notes queue.
  func requestAccess(_ done: @escaping (Bool) -> Void) {
    guard LiveAppItems.mechanismsAllowed else { return done(false) }
    // `done` only hands the answer to the notes queue.
    nonisolated(unsafe) let done = done
    DispatchQueue.global(qos: .userInitiated).async {
      done(AutomationConsent.access(toBundleID: Self.bundleID, ask: true) == .granted)
    }
  }

  func list() -> HostAppItemListing {
    guard LiveAppItems.mechanismsAllowed else { return .failed(LiveAppItems.inertReason) }
    return Self.listing(of: AppleScriptRunner.run(NotesScripts.list, timeout: Self.listTimeout))
  }

  /// What the list script's run says: its items, a refused Automation
  /// request, or why it failed.
  static func listing(of output: AppleScriptOutput) -> HostAppItemListing {
    if output.ok { return .items(items(listing: output.stdout)) }
    if output.stderr.hasSuffix("(\(errAEEventNotPermitted))\n") { return .denied }
    return .failed(output.failure ?? "applescript failed")
  }

  /// `id<TAB>name` per line, as `NotesScripts.list` prints them; a line
  /// without both fields is no note.
  static func items(listing: String) -> [HostAppItem] {
    listing.split(whereSeparator: \.isNewline).compactMap { line in
      let fields = String(line).trimmed.split(
        separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
      guard fields.count == 2 else { return nil }
      return HostAppItem(id: String(fields[0]), title: String(fields[1]))
    }
  }

  /// The script, which activates Notes, runs on a global queue: a listing
  /// in flight never holds a pick back.
  func show(id: String, done: @escaping (String?) -> Void) {
    guard LiveAppItems.mechanismsAllowed else { return done(LiveAppItems.inertReason) }
    // `done` only replies to the plugin.
    nonisolated(unsafe) let done = done
    DispatchQueue.global(qos: .userInitiated).async {
      done(AppleScriptRunner.run(NotesScripts.show(id: id), timeout: Self.showTimeout).failure)
    }
  }
}

/// The scripts behind `host.notes`: Notes has no framework API. They are
/// the host's own and fixed; a plugin supplies the identifier `show` takes
/// and nothing else, as an escaped literal.
enum NotesScripts {
  /// Every note of every account as `id<TAB>name`, one per line; nothing
  /// when Notes is not running, so a listing never launches it.
  ///
  /// The ids and names are read with one `every note` request each per
  /// account, never one request per note: each Apple Event is a round trip
  /// Notes answers on its main thread, so a per-note loop over a few hundred
  /// notes took 10–30 s per listing (and hit the 30 s timeout) while Notes
  /// itself stopped responding. Notes returns both lists in the same element
  /// order, so they pair by index.
  static let list = """
    if application "Notes" is not running then return ""
    tell application "Notes"
      set output to {}
      repeat with acc in accounts
        try
          set ids to id of every note of acc
          set names to name of every note of acc
          repeat with i from 1 to count of ids
            set the end of output to ((item i of ids as text) & tab & (item i of names as text))
          end repeat
        end try
      end repeat
      set AppleScript's text item delimiters to linefeed
      return output as text
    end tell
    """

  /// Bring Notes forward on the note with this id.
  static func show(id: String) -> String {
    """
    tell application "Notes"
      activate
      try
        show note id \(PluginAppleScriptOperation.quote(id))
      end try
    end tell
    """
  }
}

/// Reminders: the open reminders of every list, through EventKit. macOS asks
/// once whether Flash may access Reminders.
final class LiveRemindersItems: AppItemProviding {
  static let listTimeout: TimeInterval = 30
  /// Made by the first listing, once access is granted, and kept. Only the
  /// reminders queue touches it.
  private var store: EKEventStore?

  func access() -> GrantAccess {
    guard LiveAppItems.mechanismsAllowed else { return .denied }
    return EventKitAccess.access(EKEventStore.authorizationStatus(for: .reminder))
  }

  func canRequestAccess() -> Bool { LiveAppItems.mechanismsAllowed }

  func requestAccess(_ done: @escaping (Bool) -> Void) {
    guard LiveAppItems.mechanismsAllowed else { return done(false) }
    EventKitAccess.request(.reminder, done)
  }

  func list() -> HostAppItemListing {
    guard LiveAppItems.mechanismsAllowed else { return .failed(LiveAppItems.inertReason) }
    guard access() == .granted else { return .denied }
    let store = self.store ?? EKEventStore()
    self.store = store
    let lists = store.calendars(for: .reminder).map(\.calendarIdentifier)
    let rank = Dictionary(
      lists.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    let predicate = store.predicateForIncompleteReminders(
      withDueDateStarting: nil, ending: nil, calendars: nil)
    let fetched = FetchedReminders()
    let request = store.fetchReminders(matching: predicate) { reminders in
      fetched.finish(
        (reminders ?? []).map { reminder in
          FetchedReminders.Entry(
            id: reminder.calendarItemIdentifier,
            listID: reminder.calendar?.calendarIdentifier ?? "",
            list: reminder.calendar?.title ?? "",
            title: reminder.title ?? "",
            created: reminder.creationDate)
        })
    }
    guard let entries = fetched.wait(seconds: Self.listTimeout) else {
      store.cancelFetchRequest(request)
      return .failed("reminders fetch timed out after \(Int(Self.listTimeout))s")
    }
    return .items(
      entries.map { entry in
        HostAppItem(
          id: entry.id, title: entry.title, list: entry.list, listIndex: rank[entry.listID],
          created: entry.created)
      })
  }

  /// Reminders opens its own URL scheme on the reminder.
  func show(id: String, done: @escaping (String?) -> Void) {
    LiveAppItems.open(Self.url(id: id), done: done)
  }

  static func url(id: String) -> URL? {
    guard LiveAppItems.isURLSafeID(id) else { return nil }
    return URL(string: "x-apple-reminderkit://REMCDReminder/\(id)")
  }
}

/// One EventKit fetch, handed from its callback queue to the waiting reader.
final class FetchedReminders {
  struct Entry: Equatable {
    var id: String
    var listID: String
    var list: String
    var title: String
    var created: Date?
  }

  private let lock = NSLock()
  private let done = DispatchSemaphore(value: 0)
  private var entries: [Entry] = []

  func finish(_ entries: [Entry]) {
    lock.lock()
    self.entries = entries
    lock.unlock()
    done.signal()
  }

  func wait(seconds: TimeInterval) -> [Entry]? {
    guard done.wait(timeout: .now() + seconds) == .success else { return nil }
    lock.lock()
    defer { lock.unlock() }
    return entries
  }
}

/// Contacts cards and their searchable fields through the Contacts framework.
/// macOS asks once whether Flash may access Contacts.
final class LiveContactsItems: AppItemProviding {
  func access() -> GrantAccess {
    guard LiveAppItems.mechanismsAllowed else { return .denied }
    switch CNContactStore.authorizationStatus(for: .contacts) {
    case .authorized: return .granted
    case .notDetermined: return .undetermined
    case .denied, .restricted: return .denied
    @unknown default: return .denied
    }
  }

  func canRequestAccess() -> Bool { LiveAppItems.mechanismsAllowed }

  func requestAccess(_ done: @escaping (Bool) -> Void) {
    guard LiveAppItems.mechanismsAllowed else { return done(false) }
    // `done` only hands the answer to the contacts queue.
    nonisolated(unsafe) let done = done
    // Held until macOS answers; nothing else reaches this store.
    nonisolated(unsafe) let asking = CNContactStore()
    asking.requestAccess(for: .contacts) { granted, _ in
      withExtendedLifetime(asking) { done(granted) }
    }
  }

  func list() -> HostAppItemListing {
    guard LiveAppItems.mechanismsAllowed else { return .failed(LiveAppItems.inertReason) }
    guard access() == .granted else { return .denied }
    let request = CNContactFetchRequest(keysToFetch: [
      CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
      CNContactGivenNameKey as CNKeyDescriptor,
      CNContactMiddleNameKey as CNKeyDescriptor,
      CNContactFamilyNameKey as CNKeyDescriptor,
      CNContactPreviousFamilyNameKey as CNKeyDescriptor,
      CNContactNicknameKey as CNKeyDescriptor,
      CNContactOrganizationNameKey as CNKeyDescriptor,
      CNContactDepartmentNameKey as CNKeyDescriptor,
      CNContactJobTitleKey as CNKeyDescriptor,
      CNContactEmailAddressesKey as CNKeyDescriptor,
      CNContactPhoneNumbersKey as CNKeyDescriptor,
    ])
    request.sortOrder = .userDefault
    var contacts: [HostAppItem] = []
    do {
      try CNContactStore().enumerateContacts(with: request) { contact, _ in
        if let item = Self.item(for: contact) { contacts.append(item) }
      }
    } catch let error as CNError where error.code == .authorizationDenied {
      return .denied
    } catch {
      return .failed(error.localizedDescription)
    }
    return .items(contacts)
  }

  static func item(for contact: CNContact) -> HostAppItem? {
    let name = CNContactFormatter.string(from: contact, style: .fullName)?.trimmed ?? ""
    let emails = contact.emailAddresses.map { ($0.value as String).trimmed }
    let phones = contact.phoneNumbers.map { $0.value.stringValue.trimmed }
    let labels = [name, contact.organizationName.trimmed, contact.nickname.trimmed]
    guard let title = (labels + emails + phones).first(where: { !$0.isEmpty }) else {
      return nil
    }

    let names = [
      contact.givenName, contact.middleName, contact.familyName, contact.previousFamilyName,
      contact.nickname, contact.organizationName, contact.departmentName, contact.jobTitle,
    ]
    var seen: Set<String> = [title]
    let aliases = (names + emails + phones.map { $0.filter(\.isNumber) })
      .map(\.trimmed)
      .filter { !$0.isEmpty && seen.insert($0).inserted }
    return HostAppItem(
      id: contact.identifier, title: title, searchAliases: aliases.joined(separator: " "))
  }

  /// Reveal the card in Contacts' main window.
  func show(id: String, done: @escaping (String?) -> Void) {
    LiveAppItems.open(Self.url(id: id), done: done)
  }

  static func url(id: String) -> URL? {
    guard LiveAppItems.isURLSafeID(id) else { return nil }
    // Contacts' App Intents route selects the record in the main window.
    return URL(string: "addressbook://\(id)?appIntentShow")
  }
}

import ApplicationServices
import Darwin
import Foundation
import os

/// Keeps a Gecko app's lazily-built AX tree alive while the app is focused,
/// and its accessibility mode off whenever a window is moved.
///
/// Gecko enables accessibility when its application role is read. That mode
/// also turns programmatic window moves into a slow, often incomplete
/// animation, and switching it off discards the tree, so the next read finds
/// it empty while Gecko rebuilds it. The mode is process-wide: every Flash AX
/// client shares a per-process lock, and one ledger
/// (`GeckoAccessibilityLedger`) records which processes have it on because
/// Flash turned it on.
///
/// A mode Flash turned on stays on after tree work while the app is focused
/// (`focusChanged(to:)`), and lingers for `focusLossLingerMs` (30 s) across
/// brief app switches so returning to Firefox does not pay a cold tree
/// rebuild. It is switched off immediately on a Space change, when focus stops
/// being reported (`releaseAll`), and immediately before every window geometry
/// write (`withWindowManagement`); the next tree operation turns it on again.
/// A mode Flash did not turn on (VoiceOver and other assistive clients) is
/// never switched off. Without focus reports (the integration oracles) nothing
/// lingers: every operation restores the mode it found.
public enum GeckoAccessibility {
  /// How long a Flash-owned Gecko AX mode stays alive after focus leaves the
  /// app, so brief app switches do not discard and rebuild Firefox's AX tree.
  public static let focusLossLingerMs = 30_000

  public static func matches(bundleIdentifier: String?, pid: pid_t) -> Bool {
    AppTraits.of(bundleIdentifier: bundleIdentifier, pid: pid).engine == .gecko
  }

  /// True while Flash's AX mode is currently active for `pid` (focused or
  /// within the focus-loss linger window).
  public static func isModeActive(pid: pid_t) -> Bool {
    shared.isModeActive(pid: pid)
  }

  /// Run synchronous AX tree work while Gecko accessibility is active.
  /// Apps outside the Gecko family pass through without locking or mutation.
  public static func withTree<T>(
    pid: pid_t,
    bundleIdentifier: String?,
    app suppliedApp: AXUIElement? = nil,
    _ operation: (AXUIElement) throws -> T
  ) rethrows -> T {
    try shared.withTree(
      pid: pid, bundleIdentifier: bundleIdentifier, app: suppliedApp, operation)
  }

  /// Serialize a window operation against Gecko AX-tree work. When `needsWake`
  /// is true (the caller must resolve its window from `app`), Gecko's tree is
  /// woken first; when `needsWake` is false (the caller already holds an
  /// `AXUIElement`), wake is skipped and `prepareGeometry` only switches off a
  /// Flash-owned mode that was already lingering. A mode another client turned
  /// on is left on.
  public static func withWindowManagement<T>(
    pid: pid_t,
    bundleIdentifier: String?,
    app suppliedApp: AXUIElement? = nil,
    needsWake: Bool = true,
    _ operation: (AXUIElement, _ prepareGeometry: () -> Void) throws -> T
  ) rethrows -> T {
    try shared.withWindowManagement(
      pid: pid, bundleIdentifier: bundleIdentifier, app: suppliedApp, needsWake: needsWake,
      operation)
  }

  /// The focused app changed (nil: none). Every other process's Flash-owned
  /// mode is scheduled off after `focusLossLingerMs` off the calling thread;
  /// returning focus before then keeps the tree alive.
  public static func focusChanged(to pid: pid_t?) {
    shared.focusChanged(to: pid)
  }

  /// The active Space changed, when window managers re-tile: every
  /// Flash-owned mode is switched off, off the calling thread. The next tree
  /// operation of the focused app turns its mode on again.
  public static func spaceChanged() {
    shared.spaceChanged()
  }

  /// The app quit and its mode went with it.
  public static func appTerminated(pid: pid_t) {
    shared.appTerminated(pid: pid)
  }

  /// Stop lingering: forget the focused app and switch every Flash-owned mode
  /// off, waiting at most `timeout` for operations in flight to finish. For
  /// shutdown, where nothing would run a deferred release.
  public static func releaseAll(waitingAtMost timeout: DispatchTimeInterval) {
    shared.releaseAll(waitingAtMost: timeout)
  }

  static let shared = GeckoAccessibilityCoordinator(driver: .live)
}

/// Which Gecko processes have accessibility on because Flash turned it on,
/// and which of those stay on once Flash's operation ends. Pure: the caller
/// reads the mode, performs the switch-offs it is told to, and holds the
/// process lock around every scope and release.
public struct GeckoAccessibilityLedger: Equatable, Sendable {
  public struct ProcessState: Equatable, Sendable {
    /// The mode is on because Flash turned it on, and Flash has not switched
    /// it off since.
    public var ownedByFlash = false
    /// Flash left its mode on after its last operation because the app was
    /// focused; cleared when the app loses focus or the Space changes.
    public var lingerUntilFocusLoss = false
    /// Operations in progress, nested on the thread holding the process lock.
    public var activeScopes = 0

    public init(
      ownedByFlash: Bool = false, lingerUntilFocusLoss: Bool = false, activeScopes: Int = 0
    ) {
      self.ownedByFlash = ownedByFlash
      self.lingerUntilFocusLoss = lingerUntilFocusLoss
      self.activeScopes = activeScopes
    }
  }

  /// The app focus reports name as frontmost; nil when none is reported.
  public private(set) var focusedPID: pid_t?
  /// Processes with any state; a process back to the defaults is dropped.
  public private(set) var processes: [pid_t: ProcessState] = [:]

  public init() {}

  /// An operation begins. `modeWasOn` is the mode read before Flash wakes the
  /// tree: off, Flash's wake turns it on and Flash owns it; on and not
  /// Flash's, another client owns it.
  public mutating func beginScope(pid: pid_t, modeWasOn: Bool) {
    var process = processes[pid] ?? ProcessState()
    process.activeScopes += 1
    if !modeWasOn { process.ownedByFlash = true }
    store(process, for: pid)
  }

  /// An operation ends. True when Flash must switch the mode off now: the
  /// outermost scope of a Flash-owned mode in an app that is not focused. A
  /// focused app's mode lingers.
  public mutating func endScope(pid: pid_t) -> Bool {
    guard var process = processes[pid], process.activeScopes > 0 else { return false }
    process.activeScopes -= 1
    var switchOff = false
    if process.activeScopes == 0 {
      if process.ownedByFlash, pid == focusedPID {
        process.lingerUntilFocusLoss = true
      } else {
        switchOff = process.ownedByFlash
        process.ownedByFlash = false
        process.lingerUntilFocusLoss = false
      }
    }
    store(process, for: pid)
    return switchOff
  }

  /// End a read-locked tree scope without switching off inline. Returns true
  /// when this was the last active scope of a Flash-owned mode on an unfocused
  /// app so the caller must perform an exclusive release under the write lock.
  /// Keeps `ownedByFlash = true` until `takeRelease` runs under the write lock
  /// so a racing reader cannot mistake the still-active mode for another
  /// client's.
  public mutating func endScopeDeferringSwitchOff(pid: pid_t) -> Bool {
    guard var process = processes[pid], process.activeScopes > 0 else { return false }
    process.activeScopes -= 1
    var deferSwitchOff = false
    if process.activeScopes == 0 {
      if process.ownedByFlash, pid == focusedPID {
        process.lingerUntilFocusLoss = true
      } else if process.ownedByFlash {
        process.lingerUntilFocusLoss = false
        deferSwitchOff = true
      } else {
        process.lingerUntilFocusLoss = false
      }
    }
    store(process, for: pid)
    return deferSwitchOff
  }

  /// Immediately before a window geometry write. True when Flash must switch
  /// its mode off, lingering or not.
  public mutating func prepareGeometry(pid: pid_t) -> Bool {
    guard var process = processes[pid], process.ownedByFlash else { return false }
    process.ownedByFlash = false
    process.lingerUntilFocusLoss = false
    store(process, for: pid)
    return true
  }

  /// The focused app changed. Returns the processes whose Flash-owned mode is
  /// now due off. The newly focused app lingers again if its mode is still on.
  public mutating func focusChanged(to pid: pid_t?) -> [pid_t] {
    focusedPID = pid
    var due: [pid_t] = []
    for (other, var process) in processes where process.ownedByFlash {
      process.lingerUntilFocusLoss = other == pid
      if other != pid { due.append(other) }
      processes[other] = process
    }
    return due.sorted()
  }

  /// The active Space changed. Returns every process whose Flash-owned mode
  /// is now due off, the focused one included.
  public mutating func spaceChanged() -> [pid_t] {
    var due: [pid_t] = []
    for (pid, var process) in processes where process.ownedByFlash {
      process.lingerUntilFocusLoss = false
      processes[pid] = process
      due.append(pid)
    }
    return due.sorted()
  }

  /// Focus is no longer reported: nothing lingers from now on. Returns every
  /// process whose Flash-owned mode is due off.
  public mutating func stop() -> [pid_t] {
    focusedPID = nil
    return spaceChanged()
  }

  /// The app quit; its mode went with it.
  public mutating func terminated(pid: pid_t) {
    if focusedPID == pid { focusedPID = nil }
    guard var process = processes[pid] else { return }
    process.ownedByFlash = false
    process.lingerUntilFocusLoss = false
    store(process, for: pid)
  }

  /// A release made due by `focusChanged`, `spaceChanged` or `stop` runs,
  /// holding the process lock. True when Flash must switch the mode off now:
  /// it is still Flash's, no operation is using it, and the app did not
  /// regain focus (nor a newer operation of the focused app re-arm it) in
  /// the meantime.
  public mutating func takeRelease(pid: pid_t) -> Bool {
    guard var process = processes[pid], process.ownedByFlash,
      !process.lingerUntilFocusLoss, process.activeScopes == 0
    else { return false }
    process.ownedByFlash = false
    store(process, for: pid)
    return true
  }

  private mutating func store(_ process: ProcessState, for pid: pid_t) {
    processes[pid] = process == ProcessState() ? nil : process
  }
}

/// The AX reads and writes `GeckoAccessibilityCoordinator` performs, and
/// where it runs deferred releases; faked in tests.
/// The coordinator calls it from whichever thread an operation runs on.
struct GeckoAccessibilityDriver: Sendable {
  var isGecko: @Sendable (_ bundleIdentifier: String?, _ pid: pid_t) -> Bool
  var makeApp: @Sendable (pid_t) -> AXUIElement
  /// The mode as the app reports it; nil when it does not answer.
  var readMode: @Sendable (AXUIElement) -> Bool?
  /// Wake the tree: read the application role.
  var wake: @Sendable (AXUIElement) -> Void
  /// Switch the mode off. Gecko reports `.cannotComplete` for this setter
  /// even though it applies the value, so the result is not inspected.
  var switchOff: @Sendable (AXUIElement) -> Void
  /// Run a deferred release off the calling thread after `delayMs` (0 = immediate).
  var schedule: @Sendable (_ delayMs: Int, _ job: @escaping @Sendable () -> Void) -> Void

  static let live: GeckoAccessibilityDriver = {
    let releases = DispatchQueue(label: "flash.gecko_accessibility", qos: .userInitiated)
    return GeckoAccessibilityDriver(
      isGecko: { GeckoAccessibility.matches(bundleIdentifier: $0, pid: $1) },
      makeApp: { AXApp.make(pid: $0) },
      readMode: { app in
        var value: CFTypeRef?
        guard
          AXUIElementCopyAttributeValue(
            app, "AXEnhancedUserInterface" as CFString, &value) == .success,
          let value,
          CFGetTypeID(value) == CFBooleanGetTypeID()
        else { return nil }
        return CFBooleanGetValue((value as! CFBoolean))
      },
      wake: { app in
        var role: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
      },
      switchOff: { app in
        _ = AXUIElementSetAttributeValue(
          app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
      },
      schedule: { delayMs, job in
        if delayMs <= 0 {
          releases.async(execute: job)
        } else {
          releases.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: job)
        }
      })
  }()
}

/// Owns the ledger and the per-process locks. Every scope and release holds
/// its process lock around the AX calls; the ledger has its own short lock,
/// never held across IPC, so focus reports from the main thread never wait
/// on a walk.
final class GeckoAccessibilityCoordinator: @unchecked Sendable {
  private let driver: GeckoAccessibilityDriver
  private let ledgerLock = NSLock()
  private var ledger = GeckoAccessibilityLedger()
  private var releaseGenerations: [pid_t: UInt64] = [:]
  private let locks = GeckoAccessibilityLockStore()

  init(driver: GeckoAccessibilityDriver) {
    self.driver = driver
  }

  var snapshot: GeckoAccessibilityLedger {
    withLedger { $0 }
  }

  var trackedLockCount: Int {
    locks.count
  }

  func isModeActive(pid: pid_t) -> Bool {
    withLedger { $0.processes[pid]?.ownedByFlash == true }
  }

  func withTree<T>(
    pid: pid_t,
    bundleIdentifier: String?,
    app suppliedApp: AXUIElement?,
    _ operation: (AXUIElement) throws -> T
  ) rethrows -> T {
    let app = suppliedApp ?? driver.makeApp(pid)
    guard driver.isGecko(bundleIdentifier, pid) else {
      return try operation(app)
    }
    let lock = locks.lock(for: pid)
    // Shared read-lock fast path: when Flash already owns an active mode (or
    // another reader already woke Gecko), concurrent readers (`AccessibilityProvider`,
    // `commitQueue`, `AXBroker`) run in parallel with zero `readMode`/`wake` IPCs.
    lock.readLock()
    let alreadyActive = withLedgerAndGenerations { ledger, generations -> Bool in
      guard let state = ledger.processes[pid], state.ownedByFlash || state.activeScopes > 0 else {
        return false
      }
      generations[pid, default: 0] &+= 1
      ledger.beginScope(pid: pid, modeWasOn: true)
      return true
    }
    if alreadyActive {
      var deferredReleaseGeneration: UInt64?
      defer {
        deferredReleaseGeneration = withLedgerAndGenerations { ledger, generations -> UInt64? in
          guard ledger.endScopeDeferringSwitchOff(pid: pid) else { return nil }
          generations[pid, default: 0] &+= 1
          return generations[pid]
        }
        lock.readUnlock()
        if let gen = deferredReleaseGeneration {
          release(pid: pid, generation: gen)
        }
      }
      return try operation(app)
    }
    // Cold path: release the read lock and acquire the exclusive write lock to
    // inspect and wake Gecko atomically.
    lock.readUnlock()
    lock.writeLock()
    defer { lock.writeUnlock() }
    begin(pid: pid, app: app)
    defer { end(pid: pid, app: app) }
    return try operation(app)
  }

  func withWindowManagement<T>(
    pid: pid_t,
    bundleIdentifier: String?,
    app suppliedApp: AXUIElement?,
    needsWake: Bool = true,
    _ operation: (AXUIElement, _ prepareGeometry: () -> Void) throws -> T
  ) rethrows -> T {
    guard driver.isGecko(bundleIdentifier, pid) else {
      return try operation(suppliedApp ?? driver.makeApp(pid), {})
    }
    let lock = locks.lock(for: pid)
    lock.writeLock()
    defer { lock.writeUnlock() }
    let app = suppliedApp ?? driver.makeApp(pid)
    if needsWake {
      begin(pid: pid, app: app)
    }
    var prepared = false
    let prepareGeometry = {
      guard !prepared else { return }
      prepared = true
      if self.withLedger({ $0.prepareGeometry(pid: pid) }) {
        self.driver.switchOff(app)
      }
    }
    defer {
      if needsWake {
        prepareGeometry()
        end(pid: pid, app: app)
      }
    }
    return try operation(app, prepareGeometry)
  }

  func focusChanged(to pid: pid_t?) {
    let scheduled: [(pid: pid_t, generation: UInt64)] = withLedgerAndGenerations {
      ledger, generations in
      if let pid {
        generations[pid, default: 0] &+= 1
      }
      return ledger.focusChanged(to: pid).map { other in
        generations[other, default: 0] &+= 1
        return (other, generations[other]!)
      }
    }
    scheduleReleases(scheduled, delayMs: GeckoAccessibility.focusLossLingerMs, group: nil)
  }

  func spaceChanged() {
    let scheduled: [(pid: pid_t, generation: UInt64)] = withLedgerAndGenerations {
      ledger, generations in
      ledger.spaceChanged().map { pid in
        generations[pid, default: 0] &+= 1
        return (pid, generations[pid]!)
      }
    }
    scheduleReleases(scheduled, delayMs: 0, group: nil)
  }

  func appTerminated(pid: pid_t) {
    withLedgerAndGenerations { ledger, generations in
      ledger.terminated(pid: pid)
      generations.removeValue(forKey: pid)
    }
    locks.remove(pid: pid)
  }

  func releaseAll(waitingAtMost timeout: DispatchTimeInterval) {
    let group = DispatchGroup()
    let scheduled: [(pid: pid_t, generation: UInt64)] = withLedgerAndGenerations {
      ledger, generations in
      ledger.stop().map { pid in
        generations[pid, default: 0] &+= 1
        return (pid, generations[pid]!)
      }
    }
    scheduleReleases(scheduled, delayMs: 0, group: group)
    _ = group.wait(timeout: .now() + timeout)
  }

  private func begin(pid: pid_t, app: AXUIElement) {
    let alreadyOwned = withLedgerAndGenerations { ledger, generations -> Bool in
      guard let state = ledger.processes[pid], state.ownedByFlash || state.activeScopes > 0 else {
        return false
      }
      generations[pid, default: 0] &+= 1
      ledger.beginScope(pid: pid, modeWasOn: true)
      return true
    }
    if alreadyOwned { return }
    let modeWasOn = driver.readMode(app) == true
    withLedgerAndGenerations { ledger, generations in
      generations[pid, default: 0] &+= 1
      ledger.beginScope(pid: pid, modeWasOn: modeWasOn)
    }
    driver.wake(app)
  }

  private func end(pid: pid_t, app: AXUIElement) {
    if withLedger({ $0.endScope(pid: pid) }) {
      driver.switchOff(app)
    }
  }

  private func scheduleReleases(
    _ items: [(pid: pid_t, generation: UInt64)], delayMs: Int, group: DispatchGroup?
  ) {
    for item in items {
      group?.enter()
      driver.schedule(delayMs) { [self] in
        release(pid: item.pid, generation: item.generation)
        group?.leave()
      }
    }
  }

  /// Runs where `schedule` put it; waits for any operation in flight on the
  /// process, whose own end already honours the focus it sees.
  private func release(pid: pid_t, generation: UInt64) {
    let potentiallyDue = withLedgerAndGenerations { ledger, generations in
      generations[pid] == generation && (ledger.processes[pid]?.ownedByFlash ?? false)
    }
    guard potentiallyDue else { return }
    let lock = locks.lock(for: pid)
    // If a release fires synchronously on the same thread that currently holds
    // a shared read lock for this pid, `activeScopes > 0` so the scope's own
    // `end` will perform the switch-off when it unwinds.
    if lock.isReadLockedByCurrentThread { return }
    lock.writeLock()
    defer { lock.writeUnlock() }
    let shouldSwitchOff = withLedgerAndGenerations { ledger, generations in
      guard generations[pid] == generation else { return false }
      return ledger.takeRelease(pid: pid)
    }
    guard shouldSwitchOff else { return }
    driver.switchOff(driver.makeApp(pid))
  }

  @discardableResult
  private func withLedger<R>(_ body: (inout GeckoAccessibilityLedger) -> R) -> R {
    ledgerLock.lock()
    defer { ledgerLock.unlock() }
    return body(&ledger)
  }

  @discardableResult
  private func withLedgerAndGenerations<R>(
    _ body: (inout GeckoAccessibilityLedger, inout [pid_t: UInt64]) -> R
  ) -> R {
    ledgerLock.lock()
    defer { ledgerLock.unlock() }
    return body(&ledger, &releaseGenerations)
  }
}

/// Reentrant reader-writer lock backed by `pthread_rwlock_t`. Multiple readers
/// (`withTree`) run concurrently without blocking each other; state transitions
/// (cold wake, `withWindowManagement`, deferred `release`) acquire the
/// exclusive write lock. Same-thread reentrancy is tracked per thread to avoid
/// writer-priority deadlocks on nested read locks or recursive write locks.
private final class GeckoProcessRWLock: @unchecked Sendable {
  private struct ThreadState {
    var writerThread: UInt?
    var writeDepth: Int = 0
    var readerDepths: [UInt: Int] = [:]
  }

  private let rwlock: UnsafeMutablePointer<pthread_rwlock_t>
  private let stateLock = OSAllocatedUnfairLock(initialState: ThreadState())

  init() {
    rwlock = .allocate(capacity: 1)
    rwlock.initialize(to: pthread_rwlock_t())
    pthread_rwlock_init(rwlock, nil)
  }

  deinit {
    pthread_rwlock_destroy(rwlock)
    rwlock.deinitialize(count: 1)
    rwlock.deallocate()
  }

  private static func currentThreadID() -> UInt {
    UInt(bitPattern: pthread_self())
  }

  var isReadLockedByCurrentThread: Bool {
    let tid = Self.currentThreadID()
    return stateLock.withLock { $0.readerDepths[tid] != nil }
  }

  func readLock() {
    let tid = Self.currentThreadID()
    let reentered = stateLock.withLock { state -> Bool in
      if state.writerThread == tid {
        state.writeDepth += 1
        return true
      }
      if let depth = state.readerDepths[tid] {
        state.readerDepths[tid] = depth + 1
        return true
      }
      return false
    }
    if reentered { return }
    pthread_rwlock_rdlock(rwlock)
    stateLock.withLock { state in
      state.readerDepths[tid] = 1
    }
  }

  func readUnlock() {
    let tid = Self.currentThreadID()
    let shouldUnlock = stateLock.withLock { state -> Bool in
      if state.writerThread == tid {
        state.writeDepth -= 1
        if state.writeDepth == 0 {
          state.writerThread = nil
          return true
        }
        return false
      }
      guard let depth = state.readerDepths[tid] else { return false }
      if depth > 1 {
        state.readerDepths[tid] = depth - 1
        return false
      }
      state.readerDepths.removeValue(forKey: tid)
      return true
    }
    if shouldUnlock {
      pthread_rwlock_unlock(rwlock)
    }
  }

  func writeLock() {
    let tid = Self.currentThreadID()
    let reentered = stateLock.withLock { state -> Bool in
      if state.writerThread == tid {
        state.writeDepth += 1
        return true
      }
      return false
    }
    if reentered { return }
    pthread_rwlock_wrlock(rwlock)
    stateLock.withLock { state in
      state.writerThread = tid
      state.writeDepth = 1
    }
  }

  func writeUnlock() {
    let tid = Self.currentThreadID()
    let shouldUnlock = stateLock.withLock { state -> Bool in
      guard state.writerThread == tid else { return false }
      state.writeDepth -= 1
      if state.writeDepth == 0 {
        state.writerThread = nil
        return true
      }
      return false
    }
    if shouldUnlock {
      pthread_rwlock_unlock(rwlock)
    }
  }
}

private final class GeckoAccessibilityLockStore: @unchecked Sendable {
  private let guardLock = NSLock()
  private var processLocks: [pid_t: GeckoProcessRWLock] = [:]

  var count: Int {
    guardLock.lock()
    defer { guardLock.unlock() }
    return processLocks.count
  }

  func lock(for pid: pid_t) -> GeckoProcessRWLock {
    guardLock.lock()
    defer { guardLock.unlock() }
    if let existing = processLocks[pid] {
      return existing
    }
    let created = GeckoProcessRWLock()
    processLocks[pid] = created
    return created
  }

  func remove(pid: pid_t) {
    guardLock.lock()
    processLocks.removeValue(forKey: pid)
    guardLock.unlock()
  }
}

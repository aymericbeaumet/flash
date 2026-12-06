import AppKit
import Carbon.HIToolbox
import Foundation

/// Owns the native modified-key mapping lifecycle.
///
/// All-scope Carbon registrations stay installed across base mode transitions;
/// terminal focus, and a frontmost full-screen app (`setSuspended`), suspend
/// both registration sets. AOT: parsing of the mapping
/// lhs and URL value happens at config load, before any keypress arrives. The
/// hot path on a Carbon callback is one switch over the pre-resolved
/// `MappingCommand`.
///
/// Dispatch policy:
///   - `flashCommand` → fed back to the shared `URLCommand` handler
///     (the same one `URLEventHandler` consults when the AppleEvent
///     receiver decodes a CLI-sent verb). All in-process; no shell-out.
///   - `shellCommand` → launched as an argv array exactly because the
///     user configured that explicit native mapping.
/// Fixed 2048-bit (`32 × UInt64`) inline bitset over `(virtualKey < 128,
/// 4-bit modifier nibble)` for O(1), zero-allocation chord membership checks
/// inside the synchronous keyboard tap callback.
struct MappingChordBitset {
  private var words:
    (
      UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
      UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
      UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
      UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64
    ) = (
      0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0, 0, 0, 0, 0
    )
  private(set) var hasOverflowKeys = false

  @inline(__always)
  static func modifierNibble(fromCarbon modifiers: UInt32) -> Int {
    var nibble = 0
    if modifiers & UInt32(cmdKey) != 0 { nibble |= 1 }
    if modifiers & UInt32(shiftKey) != 0 { nibble |= 2 }
    if modifiers & UInt32(controlKey) != 0 { nibble |= 4 }
    if modifiers & UInt32(optionKey) != 0 { nibble |= 8 }
    return nibble
  }

  @inline(__always)
  static func modifierNibble(fromCG flags: CGEventFlags) -> Int {
    var nibble = 0
    if flags.contains(.maskCommand) { nibble |= 1 }
    if flags.contains(.maskShift) { nibble |= 2 }
    if flags.contains(.maskControl) { nibble |= 4 }
    if flags.contains(.maskAlternate) { nibble |= 8 }
    return nibble
  }

  mutating func insert(virtualKey: UInt32, modifierNibble: Int) {
    guard virtualKey < 128 else {
      hasOverflowKeys = true
      return
    }
    let bitIndex = ((modifierNibble & 0xF) << 7) | Int(virtualKey)
    let byteOffset = (bitIndex >> 6) << 3
    let mask = UInt64(1) &<< UInt64(bitIndex & 63)
    withUnsafeMutableBytes(of: &words) { raw in
      let current = raw.load(fromByteOffset: byteOffset, as: UInt64.self)
      raw.storeBytes(of: current | mask, toByteOffset: byteOffset, as: UInt64.self)
    }
  }

  @inline(__always)
  func contains(virtualKey: UInt32, modifierNibble: Int) -> Bool {
    guard virtualKey < 128 else { return false }
    let bitIndex = ((modifierNibble & 0xF) << 7) | Int(virtualKey)
    let byteOffset = (bitIndex >> 6) << 3
    let mask = UInt64(1) &<< UInt64(bitIndex & 63)
    return withUnsafeBytes(of: words) { raw in
      (raw.load(fromByteOffset: byteOffset, as: UInt64.self) & mask) != 0
    }
  }
}

final class MappingsCoordinator {

  private let allHotkeys = HotKeyManager()
  private let scopedHotkeys = HotKeyManager()
  private var mappingDispatch: ((MappingCommand) -> Void)?
  private var activeMappings: [ParsedHotkey: ModeMapping] = [:]
  private var activeBitset = MappingChordBitset()
  private var configuredMode: Config.Mode = .init()
  /// The native tables of each scope under `configuredMode`, built on first
  /// use after `apply(mode:)`: a NORMAL/INSERT/COMMAND transition then swaps
  /// a prepared table instead of resolving the mapping lists again.
  private struct ScopeTables {
    var active: [ParsedHotkey: ModeMapping]
    var bitset: MappingChordBitset
    var scoped: [ModeMapping]
  }
  private var scopeTables: [MappingScope: ScopeTables] = [:]

  private func tables(for scope: MappingScope) -> ScopeTables {
    if let cached = scopeTables[scope] { return cached }
    let active = Self.activeMappingTable(in: configuredMode, scope: scope)
    var bitset = MappingChordBitset()
    for chord in active.keys {
      bitset.insert(
        virtualKey: chord.virtualKey,
        modifierNibble: MappingChordBitset.modifierNibble(fromCarbon: chord.modifiers))
    }
    let built = ScopeTables(
      active: active,
      bitset: bitset,
      scoped: Self.scopedNativeMappings(in: configuredMode, scope: scope))
    scopeTables[scope] = built
    return built
  }
  private var lastAppliedScope: MappingScope = .insert
  /// A frontmost full-screen app owns every chord: while suspended no
  /// registration set holds one, whatever the scope.
  private(set) var isSuspended = false
  /// When the session `KeyboardCaptureTap` is active, it intercepts and routes
  /// every scoped chord across NORMAL/INSERT/HOLD/TEXT/VISUAL/LAYER (and the
  /// key window owns COMMAND). Carbon therefore holds only `all`-mode chords
  /// as a secure-input fallback, and mode/text-field transitions perform zero
  /// Carbon IPC.
  private(set) var tapActive = false
  private var lastFiredAction: MappingCommand?
  private var lastFireAt: Date = .distantPast
  /// Chords Flash just synthesized into the focused app (e.g. the `⌘⇧]`
  /// Messages tab-traversal fallback). `postToPid` is *supposed* to bypass
  /// the session-level Carbon dispatcher, but the OS sometimes routes the
  /// synthetic event back through it, where it re-triggers the scope-bound
  /// hotkey for the SAME chord: `tab next` → synthesize `⌘⇧]` → `tab next`
  /// … a self-feeding loop. `fire`'s 80 ms same-action debounce masks it
  /// only when the round-trip beats 80 ms; Messages' conversation-switch
  /// latency regularly loses that race, so the loop runs away. Each
  /// synthesize notes one expected echo keyed by chord; the next matching
  /// hotkey fire inside the window consumes it instead of dispatching,
  /// breaking the loop. Genuine user presses beyond the noted count still
  /// dispatch normally.
  private var syntheticEchoes: [UInt64: (count: Int, at: Date)] = [:]
  private static let syntheticEchoWindow: TimeInterval = 0.3

  func start(dispatch: @escaping (MappingCommand) -> Void) {
    mappingDispatch = dispatch
  }

  /// Record whether the session `KeyboardCaptureTap` is installed and owning
  /// scoped chord capture. Reconciles Carbon registrations asynchronously so
  /// scoped hotkeys are released once the tap takes over.
  func setTapActive(_ active: Bool) {
    guard active != tapActive else { return }
    tapActive = active
    scheduleRegistrationReconcile()
  }

  /// Swaps the table and bitset the tap reads (`hasMapping`, `handle`)
  /// synchronously and leaves the Carbon (un)registrations — a system
  /// round-trip per chord — to the next main turn, coalesced: a key-path app
  /// reconcile calls this from inside the synchronous tap callback, which must
  /// never wait on it.
  func apply(mode: Config.Mode) {
    configuredMode = mode
    scopeTables.removeAll(keepingCapacity: true)
    let current = tables(for: lastAppliedScope)
    activeMappings = current.active
    activeBitset = current.bitset
    scheduleRegistrationReconcile()
  }

  private var registrationReconcileQueued = false

  private func scheduleRegistrationReconcile() {
    guard !registrationReconcileQueued else { return }
    registrationReconcileQueued = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.registrationReconcileQueued = false
      self.reconcileAllMappings()
      self.reconcileScopedMappings(for: self.lastAppliedScope)
    }
  }

  /// All-mode Carbon registrations stay installed; callbacks resolve the
  /// current scope's winning action for their chord. Terminal input suspends
  /// both registration sets in favor of its local matcher. When the session
  /// tap is active (`tapActive`), scoped Carbon registrations stay empty so
  /// mode and text-field transitions swap the in-memory table/bitset in O(1)
  /// with zero Carbon IPC.
  func apply(scope: MappingScope) {
    guard scope != lastAppliedScope else { return }
    let wasTerminal = lastAppliedScope == .terminal
    lastAppliedScope = scope
    let current = tables(for: scope)
    activeMappings = current.active
    activeBitset = current.bitset
    if tapActive {
      if wasTerminal || scope == .terminal {
        scheduleRegistrationReconcile()
      }
      return
    }
    if wasTerminal || scope == .terminal { reconcileAllMappings() }
    reconcileScopedMappings(for: scope)
  }

  /// Release every chord to the focused app, or take the current scope's
  /// back. The scope keeps following the mode meanwhile.
  func setSuspended(_ suspended: Bool) {
    guard suspended != isSuspended else { return }
    isSuspended = suspended
    reconcileAllMappings()
    reconcileScopedMappings(for: lastAppliedScope)
  }

  private func reconcileAllMappings() {
    let desired =
      lastAppliedScope == .terminal || isSuspended
      ? [] : Config.Mode.resolveMappings(configuredMode.all)
    reconcile(desired, with: allHotkeys, label: "all")
  }

  private func reconcileScopedMappings(for mappingScope: MappingScope) {
    lastAppliedScope = mappingScope
    let tables = tables(for: mappingScope)
    activeMappings = tables.active
    activeBitset = tables.bitset
    reconcile(
      isSuspended || tapActive ? [] : tables.scoped,
      with: scopedHotkeys, label: mappingScope.name)
  }

  /// Mapping keys macOS refused to register, per registration set. A refused
  /// chord stays desired, so every reconcile retries it and this is the
  /// current set; `flash resident doctor` reports it.
  private var refusedKeys: [ObjectIdentifier: [String]] = [:]

  /// Mapping keys registered with macOS, per registration set: the chords
  /// Flash takes from every app until the scope changes.
  private var registeredKeys: [ObjectIdentifier: [String]] = [:]

  /// The scope whose chords are registered and whose table the tap reads.
  var appliedScope: MappingScope { lastAppliedScope }

  /// Every mapping key Flash holds as a system-wide hotkey right now.
  var registeredHotkeys: [String] {
    Array(Set(registeredKeys.values.joined())).sorted()
  }

  var refusedHotkeys: [String] {
    Array(Set(refusedKeys.values.joined())).sorted()
  }

  private func reconcile(_ mappings: [ModeMapping], with hotkeys: HotKeyManager, label: String) {
    var keysByChord: [ParsedHotkey: String] = [:]
    for mapping in mappings {
      if let chord = mapping.nativeHotkey { keysByChord[chord] = mapping.key }
    }
    let result = hotkeys.reconcile(desired: Set(keysByChord.keys)) { [weak self] chord in
      self?.handle(hotkey: chord, origin: .carbon)
    }
    refusedKeys[ObjectIdentifier(hotkeys)] = result.refused.map { keysByChord[$0] ?? "?" }
    registeredKeys[ObjectIdentifier(hotkeys)] = hotkeys.registeredChords.map {
      keysByChord[$0] ?? "?"
    }
    for chord in result.refused {
      FlashLog.warn(
        "[mappings] could not register \"\(keysByChord[chord] ?? "?")\" — "
          + "another app may already own this hotkey")
    }
    if result.added > 0 || result.removed > 0 {
      FlashLog.debug(
        "[mappings] \(label) registrations added=\(result.added) removed=\(result.removed) "
          + "active=\(hotkeys.registeredChords.count)")
    }
  }

  static func scopeIsActive(_ scope: ModeScope, for mappingScope: MappingScope) -> Bool {
    switch mappingScope {
    case .terminal: return false
    case .command: return scope == .all || scope == .command
    case .normal: return scope == .all || scope == .normal
    case .hold: return scope == .all || scope == .normal || scope == .hold
    case .text: return scope == .all || scope == .normal || scope == .text
    case .visual: return scope == .all || scope == .visual
    case .insert: return scope == .all || scope == .insert
    case .layer: return scope == .all
    }
  }

  static func activeMappingTable(in mode: Config.Mode, scope: MappingScope)
    -> [ParsedHotkey: ModeMapping]
  {
    Dictionary(
      uniqueKeysWithValues: nativeMappings(in: mode, scope: scope).compactMap { mapping in
        mapping.nativeHotkey.map { ($0, mapping) }
      })
  }

  static func nativeMappings(in mode: Config.Mode, scope: MappingScope) -> [ModeMapping] {
    // A held-button mode and a layer read the interpreter's own table: its
    // entries over the NORMAL or all-mode ones it leaves alone.
    switch scope {
    case .hold: return mode.heldMappings(.hold).filter { $0.nativeHotkey != nil }
    case .text: return mode.textMappings().filter { $0.nativeHotkey != nil }
    case .visual: return mode.visualMappings().filter { $0.nativeHotkey != nil }
    case .layer(let name): return mode.layerMappings(name).filter { $0.nativeHotkey != nil }
    case .normal, .insert, .command, .terminal: break
    }
    let scopes: [(ModeScope, [ModeMapping])] = [
      (.normal, mode.normal), (.insert, mode.insert), (.command, mode.command), (.all, mode.all),
    ]
    let mappings = scopes.filter { scopeIsActive($0.0, for: scope) }.flatMap(\.1)
    return Config.Mode.resolveMappings(mappings).filter { $0.nativeHotkey != nil }
  }

  /// All-scope chords already have a persistent Carbon registration, even
  /// when a mode-specific entry overrides the action or spells the key differently.
  static func scopedNativeMappings(in mode: Config.Mode, scope: MappingScope) -> [ModeMapping] {
    let allChords = Set(mode.all.compactMap(\.nativeHotkey))
    return nativeMappings(in: mode, scope: scope).filter {
      guard let chord = $0.nativeHotkey else { return false }
      return !allChords.contains(chord)
    }
  }

  // MARK: - Hot path

  /// Where a chord came from. The session tap and the key window hand over
  /// physical presses, already filtered of Flash's own tagged synthetic
  /// keys; only a Carbon hotkey can be an echo of a chord Flash posted, and
  /// only there do the echo window and the same-action debounce apply.
  enum FireOrigin {
    case carbon
    case event
  }

  func handle(event: NSEvent) -> Bool {
    handle(
      hotkey: ParsedHotkey(
        modifiers: Self.carbonModifiers(from: event.modifierFlags),
        virtualKey: UInt32(event.keyCode)),
      origin: .event)
  }

  /// The command a chord would fire, without firing it. EasyMotion uses this
  /// to tell a mode change from a chord that should stay inside the jump.
  func action(for event: NSEvent) -> MappingCommand? {
    activeMappings[
      ParsedHotkey(
        modifiers: Self.carbonModifiers(from: event.modifierFlags),
        virtualKey: UInt32(event.keyCode))
    ]?.action
  }

  /// Scope-specific chord lookup used alongside `hasMapping(virtualKey:cgFlags:in:)`
  /// during an in-flight synchronous NORMAL→INSERT transition.
  func action(for event: NSEvent, in scope: MappingScope) -> MappingCommand? {
    tables(for: scope).active[
      ParsedHotkey(
        modifiers: Self.carbonModifiers(from: event.modifierFlags),
        virtualKey: UInt32(event.keyCode))
    ]?.action
  }

  /// Whether a raw event matches the same resolved chord used by Carbon and
  /// panel dispatch, without allocating an NSEvent or hashing a dictionary
  /// on the tap hot path.
  func hasMapping(virtualKey: UInt32, cgFlags: CGEventFlags) -> Bool {
    if virtualKey < 128 {
      return activeBitset.contains(
        virtualKey: virtualKey,
        modifierNibble: MappingChordBitset.modifierNibble(fromCG: cgFlags))
    }
    guard activeBitset.hasOverflowKeys else { return false }
    return activeMappings[
      ParsedHotkey(
        modifiers: Self.carbonModifiers(fromCG: cgFlags), virtualKey: virtualKey)] != nil
  }

  /// Scope-specific O(1) bitset lookup used when the tap anticipates a
  /// synchronous NORMAL→INSERT transition before the deferred mode change runs.
  func hasMapping(virtualKey: UInt32, cgFlags: CGEventFlags, in scope: MappingScope) -> Bool {
    let target = tables(for: scope)
    if virtualKey < 128 {
      return target.bitset.contains(
        virtualKey: virtualKey,
        modifierNibble: MappingChordBitset.modifierNibble(fromCG: cgFlags))
    }
    guard target.bitset.hasOverflowKeys else { return false }
    return target.active[
      ParsedHotkey(
        modifiers: Self.carbonModifiers(fromCG: cgFlags), virtualKey: virtualKey)] != nil
  }

  @discardableResult
  private func handle(hotkey: ParsedHotkey, origin: FireOrigin) -> Bool {
    guard let mapping = activeMappings[hotkey] else { return false }
    fire(mapping, parsed: hotkey, origin: origin)
    return true
  }

  private func fire(_ mapping: ModeMapping, parsed: ParsedHotkey, origin: FireOrigin) {
    let action = mapping.action
    let now = Date()
    if origin == .carbon {
      if consumeSyntheticEcho(virtualKey: parsed.virtualKey, modifiers: parsed.modifiers, now: now)
      {
        FlashLog.debug(
          "[mappings] suppressed self-synthesized echo \(action.diagnosticDescription)")
        return
      }
      // A physical press never reaches here twice: the tap swallows before
      // Carbon dispatch. Two Carbon fires inside the window are a chord
      // echoed back; a held key's repeats on the tap path are the user's.
      if lastFiredAction == action, now.timeIntervalSince(lastFireAt) < 0.08 {
        return
      }
      lastFiredAction = action
      lastFireAt = now
    }
    Trace.ensure(.hotkey) {
      FlashLog.trace("[mappings] fired \(action.diagnosticDescription)")
      mappingDispatch?(action)
    }
  }

  private static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
    let independent = flags.intersection(.modifierKeys)
    var out: UInt32 = 0
    if independent.contains(.command) { out |= UInt32(cmdKey) }
    if independent.contains(.shift) { out |= UInt32(shiftKey) }
    if independent.contains(.control) { out |= UInt32(controlKey) }
    if independent.contains(.option) { out |= UInt32(optionKey) }
    return out
  }

  /// Record that Flash just synthesized `virtualKey`+`flags` into the
  /// focused app. Called by the normal-mode key senders immediately before
  /// the `postToPid`. See `syntheticEchoes` for why this exists.
  func noteSyntheticKey(virtualKey: UInt32, flags: CGEventFlags) {
    let key = Self.echoKey(virtualKey: virtualKey, modifiers: Self.carbonModifiers(fromCG: flags))
    let now = Date()
    let priorCount =
      syntheticEchoes[key].map {
        now.timeIntervalSince($0.at) < Self.syntheticEchoWindow ? $0.count : 0
      }
      ?? 0
    syntheticEchoes[key] = (count: priorCount + 1, at: now)
  }

  /// Consume one expected echo for this chord, if a fresh one is pending.
  /// Returns true when the fire should be suppressed as a self-echo.
  private func consumeSyntheticEcho(virtualKey: UInt32, modifiers: UInt32, now: Date) -> Bool {
    let key = Self.echoKey(virtualKey: virtualKey, modifiers: modifiers)
    guard let pending = syntheticEchoes[key],
      now.timeIntervalSince(pending.at) < Self.syntheticEchoWindow,
      pending.count > 0
    else {
      syntheticEchoes.removeValue(forKey: key)
      return false
    }
    if pending.count <= 1 {
      syntheticEchoes.removeValue(forKey: key)
    } else {
      syntheticEchoes[key] = (count: pending.count - 1, at: pending.at)
    }
    return true
  }

  private static func echoKey(virtualKey: UInt32, modifiers: UInt32) -> UInt64 {
    (UInt64(modifiers) << 32) | UInt64(virtualKey)
  }

  static func carbonModifiers(fromCG flags: CGEventFlags) -> UInt32 {
    var out: UInt32 = 0
    if flags.contains(.maskCommand) { out |= UInt32(cmdKey) }
    if flags.contains(.maskShift) { out |= UInt32(shiftKey) }
    if flags.contains(.maskControl) { out |= UInt32(controlKey) }
    if flags.contains(.maskAlternate) { out |= UInt32(optionKey) }
    return out
  }

}

import AppKit
import Darwin
import FlashCore
import Foundation

/// Sensitive host capabilities a plugin must explicitly request in its
/// `manifest.json` to receive. Default-deny: if the manifest doesn't list a
/// capability here, the host refuses every RPC gated by it. The registry is
/// frozen: additions are allowed, renames never (parity-tested against
/// `protocol.json`).
enum PluginCapability: String, Codable, CaseIterable, Equatable {
  /// Call the host's Accessibility broker (`host.ax_snapshot`,
  /// `host.ax_perform`, `host.ax_set`, `host.ax_select_child`) and the
  /// synthesized-input RPCs. The core owns the single AX permission grant
  /// and handle registry; plugins own app-specific interpretation of the
  /// returned nodes.
  case accessibility
  /// Make outbound network connections: composes `network-outbound` into the
  /// deny-default profile, which otherwise denies network so a compromised
  /// or buggy plugin can't exfiltrate. Only a sandboxed plugin declares it.
  case network
  /// Bind a loopback-only (`127.0.0.1`) TCP listener on the port named by
  /// `sandbox.loopback_listen_port_setting` while enabled. Composes `AF_INET`
  /// `network-bind` and `network-inbound` for `127.0.0.1` ONLY — zero outbound
  /// network and zero DNS.
  case networkListen = "network_listen"
  /// Fetch specific URLs through the host (`host.fetch`): the host performs
  /// the request itself against the manifest's `fetch_urls` and
  /// `fetch_settings` allowlist, within its `fetch_limits`, so the plugin
  /// needs no network access of its own and keeps a fully network-denied
  /// sandbox.
  case networkFetch = "network_fetch"
  /// Allow loopback HTTP(S) (`127.0.0.1`, `localhost`, `::1`) on `host.fetch`,
  /// `fetch_urls`, and `fetch_settings`. Requires `network_fetch`. Flash's own
  /// internal loopback servers (HTTP inspector, OTLP receiver) stay blocked.
  case fetchLoopback = "fetch_loopback"
  /// Read the host's current normal-mode target pid/bundle
  /// (`host.normal_mode_target`) and raise an app by pid (`host.activate`).
  case appControl = "app_control"
  /// Deliver user-initiated text into a non-sensitive desktop app composer via
  /// `host.input` (`borrow_paste_and_submit`), with host-owned NSPasteboard
  /// save/restore.
  case inputPaste = "input_paste"
  /// Open a URL or launch an app by bundle id through the host
  /// (`host.open`): LaunchServices runs host-side, so the plugin keeps a
  /// fork-free profile.
  case open
  /// Read the current Wi-Fi SSID through the host (`host.wifi_info`). The
  /// host owns the Location authorization prompt and CoreWLAN access.
  case wifiInfo = "wifi_info"
  /// Run fixed AppleScript operations in the resident (`host.applescript`) against the apps
  /// the manifest's `apple_events_targets` name. The host compiles and runs
  /// the script, so the plugin loads no AppleScript runtime, keeps its
  /// sandbox (macOS refuses Apple Events from a sandboxed sender), and macOS
  /// attributes the Automation request to Flash.
  case appleEvents = "apple_events"
  /// Read macOS hardware and system telemetry counters through the host (`host.hardware`).
  case hardwareMetrics = "hardware_metrics"
  /// Acquire/release host-owned IOKit keep-awake assertions (`host.power`),
  /// automatically released if the plugin stops or crashes.
  case powerAssertions = "power_assertions"
  /// Read the process parent tree and process resource snapshots via host libproc
  /// (`host.process_table`), without exposing arguments or environment.
  case processTable = "process_table"
  case systemActions = "system_actions"
  case audioDevices = "audio_devices"
  case appItems = "app_items"
  case calendar = "calendar"
  /// Subscribe to host-captured `core:clipboard.changed` events (concealed and
  /// transient pasteboard entries are stripped by the host before delivery).
  case clipboardRead = "clipboard_read"
  /// Write restored entries back to NSPasteboard (and optionally paste into a
  /// non-sensitive target app) via `host.clipboard` under an active user action.
  case clipboardWrite = "clipboard_write"
  case processSignal = "process_signal"
  /// Read screen/window topology, receive `core:windows.*` / `core:screens.changed`
  /// events, and move/park/raise windows through host-owned `host.windows`.
  case windows = "windows"
  /// Post or clear native macOS notifications through host-owned `host.notify`.
  case notify
  /// Present a centred Flash `StatusAlert` through `host.alert`.
  case statusAlert = "status_alert"
  /// Run an allowlisted typed Flash verb in-process through `host.command`.
  case hostCommand = "host_command"
  /// Batch-evaluate status-format templates through `host.status_eval`.
  case statusEval = "status_eval"
}

/// A macOS privacy grant a plugin's work depends on, declared in its
/// manifest `permissions` so `flash doctor` reports whether the resident
/// holds it. A declaration grants nothing and asks for nothing: macOS asks
/// when the plugin first uses the protected service. The set is closed; an
/// unknown name fails the load.
enum PluginPermission: String, Codable, CaseIterable, Equatable {
  /// Screen Recording, held by the resident a capturing child runs under.
  case screenRecording = "screen_recording"

  /// The grant as System Settings > Privacy & Security names it.
  var title: String {
    switch self {
    case .screenRecording: return "Screen Recording"
    }
  }

  /// Whether the resident holds the grant, read without prompting.
  var isGranted: Bool {
    switch self {
    case .screenRecording: return CGPreflightScreenCaptureAccess()
    }
  }
}

/// Glob matcher for event-name `listen` patterns; `*` is the only wildcard.
struct PluginPattern: Hashable, Equatable, Sendable {
  let raw: String
  private let parts: [String]
  private let hasLeadingWildcard: Bool
  private let hasTrailingWildcard: Bool

  init(_ raw: String) {
    let raw = raw.trimmed
    self.raw = raw
    self.parts = raw.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
    self.hasLeadingWildcard = raw.hasPrefix("*")
    self.hasTrailingWildcard = raw.hasSuffix("*")
  }

  static func matches(_ pattern: String, _ value: String) -> Bool {
    PluginPattern(pattern).matches(value)
  }

  func matches(_ value: String) -> Bool {
    guard !raw.isEmpty else { return false }
    if raw == "*" { return true }
    if !raw.contains("*") { return raw == value }

    var searchStart = value.startIndex
    var index = 0

    if !hasLeadingWildcard {
      let first = parts[0]
      guard value.hasPrefix(first) else { return false }
      searchStart = value.index(value.startIndex, offsetBy: first.count)
      index = 1
    }

    let endBefore = hasTrailingWildcard ? parts.count : max(parts.count - 1, index)
    while index < endBefore {
      let part = parts[index]
      index += 1
      guard !part.isEmpty else { continue }
      guard let range = value.range(of: part, range: searchStart..<value.endIndex) else {
        return false
      }
      searchStart = range.upperBound
    }

    if !hasTrailingWildcard, let last = parts.last, !last.isEmpty {
      return value[searchStart...].hasSuffix(last)
    }
    return true
  }
}

/// Decode-only active-window selector data: the manifest root and mapping
/// entries may scope with `only_bundle_ids` and/or `only_terminals` (the
/// declared `TerminalEmulators`, so a plugin never carries its own terminal
/// allowlist). All matching goes through ``CompiledPluginSelector``.
struct PluginSelector: Codable, Hashable, Equatable {
  var onlyBundleIDs: [String]
  var onlyTerminals: Bool

  init(onlyBundleIDs: [String] = [], onlyTerminals: Bool = false) {
    self.onlyBundleIDs = onlyBundleIDs
    self.onlyTerminals = onlyTerminals
  }

  var isEmpty: Bool {
    onlyBundleIDs.isEmpty && !onlyTerminals
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case onlyBundleIDs = "only_bundle_ids"
    case onlyTerminals = "only_terminals"
  }
}

struct PluginSelectorContext: Equatable {
  var bundleID: String?

  init(bundleID: String? = nil) {
    self.bundleID = bundleID
  }

  var cacheKey: String {
    bundleID ?? ""
  }
}

struct CompiledPluginSelector: Hashable, Equatable {
  private let onlyBundleIDs: Set<String>
  private let onlyTerminals: Bool

  init(_ selector: PluginSelector) {
    self.onlyBundleIDs = Set(selector.onlyBundleIDs)
    self.onlyTerminals = selector.onlyTerminals
  }

  var isEmpty: Bool {
    onlyBundleIDs.isEmpty && !onlyTerminals
  }

  func matches(_ context: PluginSelectorContext) -> Bool {
    if !onlyBundleIDs.isEmpty {
      guard let bundleID = context.bundleID, onlyBundleIDs.contains(bundleID) else {
        return false
      }
    }
    if onlyTerminals {
      guard TerminalEmulators.contains(context.bundleID) else { return false }
    }
    return true
  }

  /// Scoped-beats-unscoped: a matching scoped selector outranks an unscoped
  /// one; there is no finer gradient.
  func specificity(in context: PluginSelectorContext) -> Int? {
    guard matches(context) else { return nil }
    return isEmpty ? 0 : 1
  }
}

struct PluginSelectorStack: Hashable, Equatable {
  private var selectors: [CompiledPluginSelector]

  init(_ selectors: [PluginSelector] = []) {
    self.selectors = selectors.map(CompiledPluginSelector.init).filter { !$0.isEmpty }
  }

  func matches(_ context: PluginSelectorContext) -> Bool {
    selectors.allSatisfy { $0.matches(context) }
  }

  func specificity(in context: PluginSelectorContext) -> Int? {
    var score = 0
    for selector in selectors {
      guard let selectorScore = selector.specificity(in: context) else { return nil }
      score += selectorScore
    }
    return score
  }
}

/// One argument a plugin's own command declares (an entry of
/// `commands[].args`): `--name=value` of a closed set of types, or the one
/// bare word a command takes. The host holds every invocation to the
/// declaration before the command runs or its question is asked, and
/// completion and the catalog read it.
struct PluginCommandArgument: Codable, Hashable {
  var name: String
  /// `integer`, `string`, `enum` or `flag` (`PluginProtocol.commandArgTypes`).
  var type: String
  var description: String?
  var required: Bool
  /// A bare word instead of `--name=value`; a string, one per command.
  var positional: Bool
  /// Inclusive bounds of an `integer`.
  var min: Int?
  var max: Int?
  /// The words an `enum` accepts.
  var values: [String]?

  init(
    name: String, type: String, description: String? = nil, required: Bool = false,
    positional: Bool = false, min: Int? = nil, max: Int? = nil, values: [String]? = nil
  ) {
    self.name = name
    self.type = type
    self.description = description
    self.required = required
    self.positional = positional
    self.min = min
    self.max = max
    self.values = values
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case name, type, description, required, positional, min, max, values
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.name = try c.decode(String.self, forKey: .name)
    self.type = try c.decode(String.self, forKey: .type)
    self.description = try c.decodeIfPresent(String.self, forKey: .description)
    self.required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? false
    self.positional = try c.decodeIfPresent(Bool.self, forKey: .positional) ?? false
    self.min = try c.decodeIfPresent(Int.self, forKey: .min)
    self.max = try c.decodeIfPresent(Int.self, forKey: .max)
    self.values = try c.decodeIfPresent([String].self, forKey: .values)
  }

  /// Why the declaration is malformed, or nil. `protocol.json`
  /// `command_args` states the rules; the SDK's `plugin!` checks the same
  /// ones at build time.
  var validationError: String? {
    guard CommandName.isWord(name) else { return "name must be a word of [a-z][a-z0-9_]*" }
    guard PluginProtocol.commandArgTypes.contains(type) else {
      return "type must be \(PluginProtocol.commandArgTypes.joined(separator: ", "))"
    }
    if let description {
      guard !description.trimmed.isEmpty, !description.contains(where: \.isNewline),
        description.utf8.count <= PluginProtocol.maxCommandArgDescriptionBytes
      else {
        return "description must be one non-empty line of at most "
          + "\(PluginProtocol.maxCommandArgDescriptionBytes) bytes"
      }
    }
    if type != "integer", min != nil || max != nil { return "min and max come with an integer" }
    if let min, let max, min > max { return "min is above max" }
    if type == "enum" {
      guard let values, !values.isEmpty, values.count <= PluginProtocol.maxCommandArgValues,
        Set(values).count == values.count,
        values.allSatisfy({ value in
          !value.isEmpty && !value.hasPrefix("--") && !value.contains(where: \.isWhitespace)
        })
      else {
        return "an enum lists 1 to \(PluginProtocol.maxCommandArgValues) distinct values, each "
          + "one word that does not start with --"
      }
    } else if values != nil {
      return "values come with an enum"
    }
    if type == "flag", required { return "a flag is on or off: it cannot be required" }
    if positional, type != "string" { return "only a string can be positional" }
    return nil
  }

  /// The argument as the command grammar reads it.
  var parameter: CommandParameter {
    let kind: CommandParameter.Kind
    switch type {
    case "integer": kind = .integer(min: min, max: max)
    case "enum": kind = .choice(values ?? [])
    case "flag": kind = .flag
    default: kind = .text(name)
    }
    return CommandParameter(
      name: name, kind: kind, required: required, positional: positional,
      summary: description ?? "")
  }
}

/// One `commands[]` entry. Outside Flash's topics it is one of the plugin's
/// own **commands** (the first word the user types after `:`, e.g.
/// `spotify`) with one of its **subcommands** (e.g. `play`): the
/// denormalized pair the command-line completion engine and the dispatch
/// index are built from, with the `args` it takes. Under one of Flash's
/// topics (`tab close`) it is a core command the plugin performs where its
/// selector matches. `confirm` is the question the host asks first when
/// either is destructive.
struct PluginCommandRegistration: Codable, Hashable {
  var command: String
  var subcommand: String
  var description: String
  var confirm: String?
  /// The arguments of the plugin's own command. Without any, the command
  /// takes none.
  var args: [PluginCommandArgument]

  init(
    command: String, subcommand: String = "", description: String = "", confirm: String? = nil,
    args: [PluginCommandArgument] = []
  ) {
    self.command = command
    self.subcommand = subcommand
    self.description = description
    self.confirm = confirm
    self.args = args
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case command, subcommand, description, confirm, args
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
    self.subcommand = try c.decodeIfPresent(String.self, forKey: .subcommand) ?? ""
    self.description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    self.confirm = try c.decodeIfPresent(String.self, forKey: .confirm)
    self.args = try c.decodeIfPresent([PluginCommandArgument].self, forKey: .args) ?? []
  }

  /// Whether this entry declares a core command (a Flash topic) rather than
  /// one of the plugin's own.
  var isCoreCommand: Bool { URLEventHandler.isTopic(command) }

  /// `confirm` as the host asks it, or nil without one.
  var prompt: String? { confirm.flatMap(PluginProtocol.confirmPrompt) }

  var name: CommandName { CommandName(command, subcommand) }

  /// Whether the entry is the `*` wildcard, whose words are the plugin's.
  var isWildcard: Bool { subcommand == "*" }

  /// What the command accepts: its declared `args`, or nil for the `*`
  /// wildcard, which takes the words after the command as typed.
  var arguments: DeclaredArguments? {
    isWildcard ? nil : DeclaredArguments(parameters: args.map(\.parameter))
  }

  /// Why the entry's `args` are malformed, or nil.
  var argsValidationError: String? {
    guard !args.isEmpty else { return nil }
    if isCoreCommand { return "a core command's arguments are Flash's: remove args" }
    if isWildcard { return "the * wildcard takes its words as typed: remove args" }
    guard args.count <= PluginProtocol.maxCommandArgs else {
      return "declares more than \(PluginProtocol.maxCommandArgs) args"
    }
    for argument in args {
      if let error = argument.validationError { return "args \(argument.name): \(error)" }
    }
    guard Set(args.map(\.name)).count == args.count else { return "args repeat a name" }
    guard args.filter(\.positional).count <= 1 else { return "takes one positional at most" }
    return nil
  }
}

/// One flashlight bang a plugin registers (an entry of manifest `bangs`).
/// When a flashlight submission starts with `!<token>` (e.g. `!r cat`), core
/// routes the remainder to the owning plugin as `perform {kind: "command"}`
/// with the plugin id as the command and the bang token as the subcommand.
/// A `token` of `"*"` is a catch-all: the plugin claims every
/// otherwise-unclaimed bang and resolves it itself — how `searchproviders`
/// serves the DuckDuckGo and Kagi bang lists without enumerating thousands of
/// entries in the manifest.
struct PluginBangRegistration: Codable, Hashable, Sendable {
  var token: String
  var description: String
  /// Candidate source name this bang draws its selectable rows from. When
  /// the user confirms `!<token> `, the flashlight pool swaps to this
  /// source's candidates; Return on a row acts on the candidate. Empty means
  /// the bang either binds a resource `type` or submits the typed remainder.
  var source: String?
  /// Resource type this bang scopes to (`@<type>`), matching core bangs.
  /// Mutually exclusive with `source`.
  var type: String?
  /// Explicit declarative icon for this bang row in the `!` list.
  var icon: CandidateIcon?
  /// Whether confirming and submitting this bang may bypass the initial
  /// catalog gather barrier (e.g. instant-dispatch prompt bangs).
  var bypassesInitialBarrier: Bool

  init(
    token: String,
    description: String = "",
    source: String? = nil,
    type: String? = nil,
    icon: CandidateIcon? = nil,
    bypassesInitialBarrier: Bool = false
  ) {
    self.token = token
    self.description = description
    self.source = source
    self.type = type
    self.icon = icon
    self.bypassesInitialBarrier = bypassesInitialBarrier
  }

  /// Resolved scope when this bang narrows the candidate pool.
  var candidateScope: SourceScope? {
    if let source, !source.trimmed.isEmpty {
      return .source(source.trimmed)
    }
    if let type, !type.trimmed.isEmpty {
      return .type(type.trimmed.lowercased())
    }
    return nil
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case token, description, source, type, icon
    case bypassesInitialBarrier = "bypasses_initial_barrier"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.token = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
    self.description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    self.source = try c.decodeIfPresent(String.self, forKey: .source)
    self.type = try c.decodeIfPresent(String.self, forKey: .type)
    self.icon = try c.decodeIfPresent(CandidateIcon.self, forKey: .icon)
    self.bypassesInitialBarrier =
      try c.decodeIfPresent(Bool.self, forKey: .bypassesInitialBarrier) ?? false
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(token, forKey: .token)
    if !description.isEmpty { try c.encode(description, forKey: .description) }
    try c.encodeIfPresent(source, forKey: .source)
    try c.encodeIfPresent(type, forKey: .type)
    try c.encodeIfPresent(icon, forKey: .icon)
    if bypassesInitialBarrier { try c.encode(true, forKey: .bypassesInitialBarrier) }
  }
}

/// One key mapping a plugin registers. Mirrors a `[mode.<scope>.mappings]`
/// config entry plus an optional bundle selector. `priority` decides who
/// wins when several mappings claim the same key; selector specificity is
/// added at resolution time, so a bundle-scoped mapping beats an unscoped
/// mapping at the same declared priority. `command` is an argv array
/// matching the mapping syntax: `["flash", "<topic>", "<action>", "--k=v" ...]`
/// for in-process commands, anything else for argv exec.
struct PluginMappingRegistration: Codable, Hashable {
  var key: String
  var mode: String
  var command: [String]
  var selector: PluginSelector
  var priority: Int?
  /// Pressing the sequence's final key again repeats it, as `repeat = true`
  /// does for a config mapping.
  var repeatsOnFinalKey: Bool

  init(
    key: String,
    mode: String = "normal",
    command: [String],
    selector: PluginSelector = PluginSelector(),
    priority: Int? = nil,
    repeatsOnFinalKey: Bool = false
  ) {
    self.key = key
    self.mode = mode
    self.command = command
    self.selector = selector
    self.priority = priority
    self.repeatsOnFinalKey = repeatsOnFinalKey
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case key, mode, command
    case onlyBundleIDs = "only_bundle_ids"
    case onlyTerminals = "only_terminals"
    case priority
    case repeatsOnFinalKey = "repeat"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.key = try c.decode(String.self, forKey: .key)
    self.mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "normal"
    self.command = try c.decode([String].self, forKey: .command)
    self.selector = PluginSelector(
      onlyBundleIDs: try c.decodeIfPresent([String].self, forKey: .onlyBundleIDs) ?? [],
      onlyTerminals: try c.decodeIfPresent(Bool.self, forKey: .onlyTerminals) ?? false)
    self.priority = try c.decodeIfPresent(Int.self, forKey: .priority)
    self.repeatsOnFinalKey = try c.decodeIfPresent(Bool.self, forKey: .repeatsOnFinalKey) ?? false
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(key, forKey: .key)
    if mode != "normal" { try c.encode(mode, forKey: .mode) }
    try c.encode(command, forKey: .command)
    if !selector.onlyBundleIDs.isEmpty {
      try c.encode(selector.onlyBundleIDs, forKey: .onlyBundleIDs)
    }
    if selector.onlyTerminals { try c.encode(true, forKey: .onlyTerminals) }
    try c.encodeIfPresent(priority, forKey: .priority)
    if repeatsOnFinalKey { try c.encode(true, forKey: .repeatsOnFinalKey) }
  }

  /// `mode` string → `ModeScope`. Loaded manifests validate the value before
  /// registrations are exposed; the fallback only protects programmatic test
  /// construction from trapping.
  var scope: ModeScope { ModeScope(rawValue: mode) ?? .normal }
}

/// One help topic a plugin contributes to `:help`. Aggregated by
/// `HelpDocs.allTopics` alongside the host's own topics. The body is
/// rendered as Markdown.
struct PluginHelpTopic: Codable, Equatable {
  var name: String
  var title: String
  var summary: String
  var body: String

  init(name: String, title: String, summary: String, body: String) {
    self.name = name
    self.title = title
    self.summary = summary
    self.body = body
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case name, title, summary, body
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.name = try c.decode(String.self, forKey: .name)
    self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? name
    self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
    self.body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
  }
}

/// Plugin-declared help block. Each entry shows up in `:help` next to the
/// host's built-in topics.
struct PluginHelp: Codable, Equatable {
  var topics: [PluginHelpTopic]

  init(topics: [PluginHelpTopic] = []) {
    self.topics = topics
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case topics
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.topics = try c.decodeIfPresent([PluginHelpTopic].self, forKey: .topics) ?? []
  }
}

/// Opts the plugin in as a hint provider (always a live `hints` request;
/// there is no cached-discovery path).
struct PluginHints: Codable, Equatable {
  /// Empty means the plugin does not own the focused context, so the host may
  /// continue to the next lower-priority hints provider. This is for dynamic
  /// providers such as tmux, whose applicability comes from live process/PTY
  /// ancestry rather than a static bundle-id selector.
  var fallbackOnEmpty: Bool

  init(fallbackOnEmpty: Bool = false) {
    self.fallbackOnEmpty = fallbackOnEmpty
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case fallbackOnEmpty = "fallback_on_empty"
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.fallbackOnEmpty = try c.decodeIfPresent(Bool.self, forKey: .fallbackOnEmpty) ?? false
  }
}

/// Registers the per-input evaluator (`evaluate`). This is intentionally
/// only a surface registration: the plugin owns parsing and decides whether
/// an input matches. The host never executes plugin-supplied regular
/// expressions. Evaluator ordering is the manifest root `priority`, ties
/// broken by plugin id.
struct PluginQuery: Codable, Equatable {
  /// Exact literal markers (never regexes) that route matching flashlight
  /// input only to this evaluator; without one, evaluators are additive.
  var prefixes: [String]

  init(prefixes: [String] = []) {
    self.prefixes = prefixes
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case prefixes
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.prefixes = try c.decodeIfPresent([String].self, forKey: .prefixes) ?? []
  }
}

/// The allowances a plugin's deny-default seatbelt profile adds. Everything
/// else is denied except loading the binary, system reads, explicit `fs_read`
/// subpaths under `$HOME`, and writes inside the plugin's data dir. A manifest
/// without `sandbox` gets the empty spec.
struct PluginSandboxSpec: Codable, Equatable {
  /// Extra mach service names the plugin needs — e.g. IOPowerSources
  /// requires powerd's com.apple.PowerManagement.control. Explicit per
  /// plugin; the generator never widens mach-lookup beyond named services.
  var mach: [String]
  /// Explicit user-home subpaths the plugin is allowed to read (carved out of
  /// `$HOME` default-deny read, never overriding hardcoded secret paths).
  var fsRead: [String]
  /// Setting keys whose string path value is carved out of `$HOME` read-deny.
  var fsReadSettings: [String]
  /// Setting key whose integer port value scopes loopback-only `127.0.0.1`
  /// `network-bind` / `network-inbound` rules (requires `network_listen`).
  var loopbackListenPortSetting: String?
  /// Optional boolean setting key gating whether loopback bind/inbound rules
  /// are emitted at all (defaults to always enabled when `loopbackListenPortSetting` is set).
  var loopbackListenEnabledSetting: String?

  init(
    mach: [String] = [],
    fsRead: [String] = [],
    fsReadSettings: [String] = [],
    loopbackListenPortSetting: String? = nil,
    loopbackListenEnabledSetting: String? = nil
  ) {
    self.mach = mach
    self.fsRead = fsRead
    self.fsReadSettings = fsReadSettings
    self.loopbackListenPortSetting = loopbackListenPortSetting
    self.loopbackListenEnabledSetting = loopbackListenEnabledSetting
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.mach = try c.decodeIfPresent([String].self, forKey: .mach) ?? []
    self.fsRead = try c.decodeIfPresent([String].self, forKey: .fsRead) ?? []
    self.fsReadSettings = try c.decodeIfPresent([String].self, forKey: .fsReadSettings) ?? []
    self.loopbackListenPortSetting = try c.decodeIfPresent(
      String.self, forKey: .loopbackListenPortSetting)
    self.loopbackListenEnabledSetting = try c.decodeIfPresent(
      String.self, forKey: .loopbackListenEnabledSetting)
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case mach
    case fsRead = "fs_read"
    case fsReadSettings = "fs_read_settings"
    case loopbackListenPortSetting = "loopback_listen_port_setting"
    case loopbackListenEnabledSetting = "loopback_listen_enabled_setting"
  }
}

/// A manifest's `sandbox` field: an object of allowances for the
/// deny-default profile, or `false`, which runs the plugin unsandboxed — for
/// a plugin whose helpers or Apple Events no profile can carry.
enum PluginSandboxDeclaration: Codable, Equatable {
  case spec(PluginSandboxSpec)
  case disabled

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let enabled = try? container.decode(Bool.self) {
      guard !enabled else {
        throw PluginError.failure("manifest.json sandbox must be an object or false")
      }
      self = .disabled
    } else {
      self = .spec(try container.decode(PluginSandboxSpec.self))
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .disabled: try container.encode(false)
    case .spec(let spec): try container.encode(spec)
    }
  }
}

/// The manifest `lifecycle` key: how the child's run ends. Absent, the
/// surfaces decide (`PluginManifest.activation`); the default has no
/// spelling, so any other value is a typo.
enum PluginLifecycleDeclaration: String, CaseIterable, Codable {
  /// A catalog-only plugin whose run is `on_start`: it publishes and exits
  /// 0, the host keeps the catalog and runs it again only when its data
  /// can have changed.
  case publishThenExit = "publish_then_exit"

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard let raw = try? container.decode(String.self), let value = Self(rawValue: raw) else {
      throw PluginError.failure(
        "manifest.json lifecycle must be \"publish_then_exit\" (or absent: the surfaces decide)")
    }
    self = value
  }
}

struct PluginManifest: Codable, Equatable {
  var id: String
  var name: String
  var version: String
  var description: String
  /// Relative standalone Rust plugin binary filename inside the plugin root
  /// (e.g. `"flash-plugin-answers"`). Nil for zero-code declarative data packs.
  var binary: String?
  /// The declared `sandbox` field, nil when absent; ``sandboxSpec`` is what
  /// the process runs under.
  var sandbox: PluginSandboxDeclaration?
  /// HTTPS URL prefixes the plugin may request through `host.fetch`.
  /// Requires the `network_fetch` capability; the host rejects any request
  /// whose URL starts with neither one of these nor a `fetch_settings` URL.
  var fetchURLs: [String]
  /// `fetch_settings`: names of `[plugins.<id>]` string settings holding an
  /// HTTPS URL the user chose, which the plugin may request like a
  /// `fetch_urls` prefix. Requires the `network_fetch` capability.
  var fetchSettings: [String]
  /// `fetch_limits`: the bounds of a `host.fetch` response when they are not
  /// the standard ones; nil when the manifest declares none.
  var fetchLimits: PluginFetchLimitsDeclaration?
  /// Bundle ids of the apps the plugin's fixed operations may address through
  /// `host.ae`. Requires the `apple_events` capability; the host refuses a
  /// script naming any other app. Plugin-provided source code is never accepted.
  var appleEventsTargets: [String]
  /// Scoped Apple app-item stores (`notes`, `reminders`, `contacts`) the plugin
  /// may address through `host.app_items`. Requires the `app_items` capability.
  var appItemsKinds: [HostAppItemKind]
  /// Host event-name patterns this plugin listens to. `*` is the only
  /// wildcard. Declaring `listen` makes the plugin resident.
  var listen: [String]
  /// `lifecycle`: nil unless the manifest declares how the run ends.
  var lifecycle: PluginLifecycleDeclaration?
  /// `watch_settings`: names of `[plugins.<id>]` settings whose string
  /// value is a file path the host watches; a change runs a
  /// `publish_then_exit` plugin again. Needs that lifecycle.
  var watchSettings: [String]
  /// `settings`: every `[plugins.<id>]` key the plugin reads, by name. A key
  /// the manifest does not declare, or a value it does not take, is
  /// diagnosed and never delivered (`PluginSettings`).
  var settings: [String: PluginSettingDeclaration]
  var hints: PluginHints?
  var query: PluginQuery?
  /// Every `commands[]` entry: the plugin's own commands (``pluginCommands``)
  /// and the core commands it performs (``sourceCommands``).
  var commands: [PluginCommandRegistration]
  var mappings: [PluginMappingRegistration]
  /// Status-bar segment names fed by the `status` notification, rendered as
  /// `#{flash.<id>.<segment>}`.
  var status: [String]
  /// Flashlight bangs, each dispatched as `perform {kind: "command"}` with
  /// the plugin id as the command and the typed token as the subcommand.
  var bangs: [PluginBangRegistration]
  /// Fallback icon applied to bang rows from this plugin that do not set one.
  var defaultBangIcon: CandidateIcon?
  /// Durable route schemes restorable from movement history, dispatched as
  /// `perform {kind: "navigate"}`.
  var navigation: [String]
  /// What each app does for Flash's commands: binding key (`"tab new"`,
  /// `"app reload --force"`) → bundle id (`""` for every app the plugin's
  /// selector matches) → binding. The host dispatches the binding when no
  /// source performs the command in that app, so app knowledge lives in the
  /// plugin that knows the app, never in the host.
  var bindings: [CommandBindingKey: [String: CommandBindingSpec]]
  /// Bundle ids of apps this plugin declares as terminal emulators; the
  /// union across plugins is `TerminalEmulators`.
  var terminalEmulators: [String]
  /// Bundle ids of apps whose accessibility tree is too costly to warm in the
  /// background; the union across plugins is `OnDemandHintApps`.
  var onDemandHints: [String]
  /// Bundle ids of apps with their own modal editing or partial
  /// Accessibility text, which NORMAL never engages; the union across
  /// plugins is `OwnTextEditingApps`.
  var ownTextEditing: [String]
  /// The browsers this plugin declares, by engine; across plugins they are
  /// `BrowserEngines`, and a browser an earlier plugin declared keeps its
  /// engine.
  var browserEngines: BrowserEngineTable
  /// `query_aliases`: flashlight query tokens this plugin's rows are not
  /// indexed under, and the words scored in their place; across plugins they
  /// are `QueryAliases`, and a token an earlier plugin declared keeps its
  /// words.
  var queryAliases: QueryAliasTable
  var priority: Int
  /// Global active-window selector for this plugin, compounded with
  /// mapping-entry selectors.
  var selector: PluginSelector
  /// Candidate source descriptors this plugin contributes to `:flashlight`.
  /// `name` is the label rows carry in their first-class `source` field;
  /// `kind` is the semantic source class used for default ranking. A source
  /// is pushed, a complete catalog the plugin publishes, unless it declares
  /// `live`: the host then pulls it with `search` while a query is scoped
  /// to it. A manifest's sources are all pushed or all live, of one mode
  /// (``liveSources``).
  var sources: [CandidateSourceDescriptor]
  /// Sensitive host capabilities the plugin requests. Default-deny.
  var capabilities: Set<PluginCapability>
  /// macOS grants the plugin's work depends on, for the doctor's report.
  var permissions: Set<PluginPermission>
  /// Help topics this plugin contributes to `:help`.
  var help: PluginHelp
  /// Declarative system-audit predicate evaluated by `SystemPluginAuditor`.
  var detect: PluginDetectSpec?
  /// Optional sub-module demand & idle-eviction units inside this plugin.
  var modules: [PluginModuleDeclaration]
  /// Named reusable status-format modules referenced as `#{module:<id>.<name>}`.
  var statusModules: [String: String]
  /// Plugin-declared popup presets merged under user `[popup.<name>]` overrides.
  var popups: [String: PluginPopupPreset]
  /// Plugin-declared widget presets merged under user `[widgets.<name>]` overrides.
  var widgets: [String: PluginWidgetPreset]
  /// Plugin-declared monitor presets merged under user `[monitors.<name>]` overrides.
  var monitors: [String: PluginMonitorPreset]
  /// Host-mediated service interfaces exposed to `service.call`.
  var services: [PluginServiceDeclaration]
  /// Scoped custom event names this plugin may emit (`"<id>:<event>"`).
  var emits: [String]

  var onlyBundleIDs: [String] { selector.onlyBundleIDs }

  /// The core commands this plugin performs where its selector matches: the
  /// `commands[]` entries under one of Flash's topics, dispatched as
  /// `perform {kind: "command"}` with the focused app as `context`.
  var sourceCommands: Set<CommandName> {
    Set(commands.filter(\.isCoreCommand).map(\.name))
  }

  /// The plugin's own commands: every `commands[]` entry outside Flash's
  /// topics, the ones that register for dispatch and completion.
  var pluginCommands: [PluginCommandRegistration] {
    commands.filter { !$0.isCoreCommand }
  }

  /// The question the host asks before a core command this plugin performs
  /// destructively (`confirm` on the entry): command → prompt. The host
  /// shows it as a confirmation in the apps the plugin's selector matches,
  /// and dispatches the command only on `y`; the plugin then performs it
  /// without a prompt of its own. An own command's question rides its
  /// registration (`PluginManager.ownCommandConfirmation`).
  var confirmations: [CommandName: String] {
    commands.reduce(into: [:]) { table, entry in
      guard entry.isCoreCommand, let prompt = entry.prompt else { return }
      table[entry.name] = prompt
    }
  }

  /// Whether this plugin performs `name` in `context`: it declares the core
  /// command and its selector matches the app.
  func performs(_ name: CommandName, in context: PluginSelectorContext) -> Bool {
    sourceCommands.contains(name) && CompiledPluginSelector(selector).matches(context)
  }

  var navigationSchemes: [String] {
    var seen = Set<String>()
    var out: [String] = []
    for scheme in navigation {
      let trimmed = scheme.trimmed.lowercased()
      guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
      seen.insert(trimmed)
      out.append(trimmed)
    }
    return out
  }

  var candidateSources: [String] {
    sources.map(\.name)
  }

  /// How the flashlight pulls this plugin's live sources, or nil when all
  /// sources are pushed catalogs (or there are none). A plugin may mix pushed
  /// sources (`live == nil`) and live sources of one pull mode (`validate()`
  /// holds every live source to the same mode).
  var liveSources: CandidateSourceLive? { sources.compactMap(\.live).first }

  /// The names a `publish` may carry: the pushed sources. A live source's
  /// rows never enter the catalog store.
  var pushedSources: [String] {
    sources.filter { $0.live == nil }.map(\.name)
  }

  var candidateSourceDescriptors: [CandidateSourceDescriptor] {
    sources
  }

  var statusSegments: [String] { status }

  /// True when the manifest opts in as a hint provider. Hint selection is
  /// exclusive (highest-priority provider supporting the focused app wins,
  /// no fallback), so a plugin only advertises `.jumpTargets` when it
  /// declares `hints`.
  var providesHints: Bool {
    hints != nil
  }

  var providesQueryEvaluation: Bool {
    query != nil
  }

  /// True when the plugin contributes candidate sources to the flashlight.
  /// The candidates surface stays global+additive — plugins self-limit their
  /// published catalog via focus events — so this is a capability toggle,
  /// not an app/mode gate.
  var providesCandidates: Bool {
    !sources.isEmpty
  }

  /// True when this plugin executes out of process as a standalone Rust binary.
  var hasRuntimeProcess: Bool {
    binary != nil
  }

  /// True when the manifest declares no `binary`: a pure declarative data pack
  /// (mappings, bindings, app declarations, help, query aliases) that never
  /// spawns a process.
  var isDataPack: Bool {
    !hasRuntimeProcess
  }

  /// The allowances of the deny-default profile the plugin's process runs
  /// under, or nil when unsandboxed (`"sandbox": false`).
  var sandboxSpec: PluginSandboxSpec? {
    switch sandbox {
    case .spec(let spec): return spec
    case .disabled: return nil
    case nil: return PluginSandboxSpec()
    }
  }

  /// A plugin is resident — active at startup — iff its manifest declares
  /// pushed `sources`, `query`, `hints`, `status`, or `listen` without live
  /// sources. Pure declarative data packs (`!hasRuntimeProcess`) never spawn.
  var activation: PluginActivation {
    if !hasRuntimeProcess { return .manifestOnly }
    if lifecycle == .publishThenExit { return .publishThenExit }
    let resident =
      !pushedSources.isEmpty || query != nil || hints != nil || !status.isEmpty
      || (!listen.isEmpty && !isLiveBound)
    return resident ? .resident : .onDemand
  }

  /// A plugin whose sources are live and which declares no pushed source,
  /// `query`, `hints` or `status` — its `listen` subscriptions, if any, feed
  /// the rows of those sources. Nothing reads the rows until a query is
  /// scoped to them, so the events keep no process: such a plugin waits for
  /// its first `search` or `perform`, and hears its events from then on.
  var isLiveBound: Bool {
    pushedSources.isEmpty && liveSources != nil && query == nil && hints == nil && status.isEmpty
  }

  /// A plugin whose only resident surface is `status` — its `listen`
  /// subscriptions, if any, feed those segments. Nothing reads the segments
  /// unless the enabled bar, one of its text popups, a desktop widget or a
  /// monitor reads one, so such a plugin is resident only while read and
  /// otherwise waits for its first `perform` or `search` like an on-demand
  /// plugin, or is warmed like one when a configured mapping runs one of
  /// its commands.
  var isStatusBound: Bool {
    !status.isEmpty && pushedSources.isEmpty && query == nil && hints == nil && emits.isEmpty
      && services.isEmpty
  }

  /// `activation`, given whether a status surface shows this plugin's segments.
  func activation(statusObserved: Bool) -> PluginActivation {
    isStatusBound && !statusObserved ? .onDemand : activation
  }

  /// The surfaces a live child serves, which a `publish_then_exit` plugin
  /// cannot declare (`protocol.json` `lifecycle.publish_then_exit.forbids`),
  /// in the contract's order.
  static let publishThenExitForbiddenSurfaces = [
    "hints", "query", "status", "listen", "commands", "bangs", "navigation",
  ]

  /// Which of the forbidden surfaces this manifest declares.
  private var publishThenExitSurfacesDeclared: [String] {
    let declared: [String: Bool] = [
      "hints": hints != nil, "query": query != nil, "status": !status.isEmpty,
      "listen": !listen.isEmpty, "commands": !commands.isEmpty, "bangs": !bangs.isEmpty,
      "navigation": !navigation.isEmpty,
    ]
    return Self.publishThenExitForbiddenSurfaces.filter { declared[$0] == true }
  }

  enum CodingKeys: String, CodingKey, CaseIterable {
    case id, name, version, description, binary, sandbox, listen, priority,
      lifecycle
    case watchSettings = "watch_settings"
    case settings
    case fetchURLs = "fetch_urls"
    case fetchSettings = "fetch_settings"
    case fetchLimits = "fetch_limits"
    case appleEventsTargets = "apple_events_targets"
    case onlyBundleIDs = "only_bundle_ids"
    case onlyTerminals = "only_terminals"
    case capabilities, permissions, help
    case hints, query, commands, mappings, status, bangs
    case defaultBangIcon = "default_bang_icon"
    case sources
    case navigation
    case bindings
    case terminalEmulators = "terminal_emulators"
    case onDemandHints = "on_demand_hints"
    case ownTextEditing = "own_text_editing"
    case browserEngines = "browser_engines"
    case queryAliases = "query_aliases"
    case detect
    case modules
    case statusModules = "status_modules"
    case popups
    case widgets
    case monitors
    case services
    case emits
    case appItemsKinds = "app_items_kinds"
  }

  private enum ObsoleteKeys: String, CodingKey {
    case worker, dylib, exec, install, codec
  }

  init(
    id: String, name: String, version: String, description: String,
    binary: String? = nil,
    sandbox: PluginSandboxDeclaration? = nil,
    fetchURLs: [String] = [],
    fetchSettings: [String] = [],
    fetchLimits: PluginFetchLimitsDeclaration? = nil,
    appleEventsTargets: [String] = [],
    appItemsKinds: [HostAppItemKind] = [],
    listen: [String] = [],
    lifecycle: PluginLifecycleDeclaration? = nil,
    watchSettings: [String] = [],
    settings: [String: PluginSettingDeclaration] = [:],
    hints: PluginHints? = nil,
    query: PluginQuery? = nil,
    commands: [PluginCommandRegistration] = [],
    mappings: [PluginMappingRegistration] = [],
    status: [String] = [],
    bangs: [PluginBangRegistration] = [],
    defaultBangIcon: CandidateIcon? = nil,
    navigation: [String] = [],
    bindings: [CommandBindingKey: [String: CommandBindingSpec]] = [:],
    terminalEmulators: [String] = [],
    onDemandHints: [String] = [],
    ownTextEditing: [String] = [],
    browserEngines: BrowserEngineTable = BrowserEngineTable(),
    queryAliases: QueryAliasTable = QueryAliasTable(),
    priority: Int = 25,
    selector: PluginSelector = PluginSelector(),
    sources: [CandidateSourceDescriptor] = [],
    capabilities: Set<PluginCapability> = [],
    permissions: Set<PluginPermission> = [],
    help: PluginHelp = PluginHelp(),
    detect: PluginDetectSpec? = nil,
    modules: [PluginModuleDeclaration] = [],
    statusModules: [String: String] = [:],
    popups: [String: PluginPopupPreset] = [:],
    widgets: [String: PluginWidgetPreset] = [:],
    monitors: [String: PluginMonitorPreset] = [:],
    services: [PluginServiceDeclaration] = [],
    emits: [String] = []
  ) {
    self.id = id
    self.name = name
    self.version = version
    self.description = description
    self.binary = binary
    self.sandbox = sandbox
    self.fetchURLs = Self.uniqueTrimmed(fetchURLs)
    self.fetchSettings = Self.uniqueTrimmed(fetchSettings)
    self.fetchLimits = fetchLimits
    self.appleEventsTargets = Self.uniqueTrimmed(appleEventsTargets)
    self.listen = Self.uniqueTrimmed(listen)
    self.lifecycle = lifecycle
    self.watchSettings = Self.uniqueTrimmed(watchSettings)
    self.settings = PluginSettings.marking(
      fetchSettings: self.fetchSettings,
      allowLoopback: capabilities.contains(.fetchLoopback),
      in: settings)
    self.hints = hints
    self.query = query
    self.commands = commands
    self.mappings = mappings
    self.status = Self.uniqueTrimmed(status)
    self.bangs = bangs
    self.defaultBangIcon = defaultBangIcon
    self.navigation = navigation
    self.bindings = bindings
    self.terminalEmulators = Self.uniqueTrimmed(terminalEmulators)
    self.onDemandHints = Self.uniqueTrimmed(onDemandHints)
    self.ownTextEditing = Self.uniqueTrimmed(ownTextEditing)
    self.browserEngines = browserEngines
    self.queryAliases = queryAliases
    self.priority = priority
    self.selector = selector
    self.sources = Self.uniqueSourceDescriptors(sources)
    self.capabilities = capabilities
    self.permissions = permissions
    self.help = help
    self.detect = detect
    self.modules = modules
    self.statusModules = statusModules
    self.popups = popups
    self.widgets = widgets
    self.monitors = monitors
    self.services = services
    self.emits = Self.uniqueTrimmed(emits)
    self.appItemsKinds =
      Array(NSOrderedSet(array: appItemsKinds)) as? [HostAppItemKind] ?? appItemsKinds
  }

  init(from decoder: Decoder) throws {
    if let obsolete = try? decoder.container(keyedBy: ObsoleteKeys.self) {
      if obsolete.contains(.codec) {
        throw PluginError.failure(
          "manifest.json field codec was removed; Protocol v1 uses a single binary wire format")
      }
      for key in [ObsoleteKeys.worker, .dylib, .exec, .install] where obsolete.contains(key) {
        throw PluginError.failure(
          "manifest.json field \(key.rawValue) was removed; declare \"binary\" (e.g. \"flash-plugin-<id>\")"
        )
      }
    }
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try c.decode(String.self, forKey: .id)
    self.name = try c.decode(String.self, forKey: .name)
    self.version = try c.decode(String.self, forKey: .version)
    self.description = try c.decode(String.self, forKey: .description)
    self.binary = try c.decodeIfPresent(String.self, forKey: .binary)
    self.sandbox = try c.decodeIfPresent(PluginSandboxDeclaration.self, forKey: .sandbox)
    self.fetchURLs = Self.uniqueTrimmed(
      try c.decodeIfPresent([String].self, forKey: .fetchURLs) ?? [])
    self.fetchSettings = Self.uniqueTrimmed(
      try c.decodeIfPresent([String].self, forKey: .fetchSettings) ?? [])
    self.fetchLimits = try c.decodeIfPresent(
      PluginFetchLimitsDeclaration.self, forKey: .fetchLimits)
    let rawTargets = try c.decodeIfPresent([String].self, forKey: .appleEventsTargets) ?? []
    guard !rawTargets.contains(where: { $0.trimmed.isEmpty }) else {
      throw PluginError.failure("manifest.json apple_events_targets entries must be bundle ids")
    }
    self.appleEventsTargets = Self.uniqueTrimmed(rawTargets)
    let rawAppItemKinds = try c.decodeIfPresent([String].self, forKey: .appItemsKinds) ?? []
    var parsedKinds: [HostAppItemKind] = []
    for rawKind in rawAppItemKinds {
      guard let kind = HostAppItemKind(rawValue: rawKind.trimmed) else {
        throw PluginError.failure(
          "manifest.json app_items_kinds unknown kind \(rawKind) (expected notes, reminders, or contacts)"
        )
      }
      if !parsedKinds.contains(kind) { parsedKinds.append(kind) }
    }
    self.appItemsKinds = parsedKinds
    self.listen = Self.uniqueTrimmed(try c.decodeIfPresent([String].self, forKey: .listen) ?? [])
    self.lifecycle = try c.decodeIfPresent(PluginLifecycleDeclaration.self, forKey: .lifecycle)
    self.watchSettings = Self.uniqueTrimmed(
      try c.decodeIfPresent([String].self, forKey: .watchSettings) ?? [])
    let caps = try c.decodeIfPresent([PluginCapability].self, forKey: .capabilities) ?? []
    self.capabilities = Set(caps)
    self.settings = PluginSettings.marking(
      fetchSettings: fetchSettings,
      allowLoopback: self.capabilities.contains(.fetchLoopback),
      in: try c.decodeIfPresent([String: PluginSettingDeclaration].self, forKey: .settings) ?? [:]
    )
    self.hints = try c.decodeIfPresent(PluginHints.self, forKey: .hints)
    self.query = try c.decodeIfPresent(PluginQuery.self, forKey: .query)
    self.commands =
      try c.decodeIfPresent([PluginCommandRegistration].self, forKey: .commands) ?? []
    self.mappings =
      try c.decodeIfPresent([PluginMappingRegistration].self, forKey: .mappings) ?? []
    self.status = Self.uniqueTrimmed(try c.decodeIfPresent([String].self, forKey: .status) ?? [])
    self.bangs = try c.decodeIfPresent([PluginBangRegistration].self, forKey: .bangs) ?? []
    self.defaultBangIcon = try c.decodeIfPresent(CandidateIcon.self, forKey: .defaultBangIcon)
    self.navigation = try c.decodeIfPresent([String].self, forKey: .navigation) ?? []
    let bindings =
      try c.decodeIfPresent([String: [String: CommandBindingSpec]].self, forKey: .bindings) ?? [:]
    self.bindings = try bindings.reduce(into: [:]) { table, entry in
      // A key is the command line a mapping writes, with its bool flags:
      // the retired `tab_new` spelling, a value argument or a command Flash
      // performs itself is not one.
      guard let key = CommandBindingKey(entry.key), Self.bindableKeys.contains(key) else {
        throw PluginError.failure(
          "manifest.json bindings: \(entry.key) is not a command Flash asks of the focused app")
      }
      table[key] = entry.value
    }
    self.terminalEmulators = Self.uniqueTrimmed(
      try c.decodeIfPresent([String].self, forKey: .terminalEmulators) ?? [])
    self.onDemandHints = Self.uniqueTrimmed(
      try c.decodeIfPresent([String].self, forKey: .onDemandHints) ?? [])
    self.ownTextEditing = Self.uniqueTrimmed(
      try c.decodeIfPresent([String].self, forKey: .ownTextEditing) ?? [])
    self.browserEngines = try Self.browserEngines(
      try c.decodeIfPresent([String: [String]].self, forKey: .browserEngines) ?? [:])
    self.queryAliases = try Self.queryAliases(
      try c.decodeIfPresent([String: String].self, forKey: .queryAliases) ?? [:])
    self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 25
    self.selector = PluginSelector(
      onlyBundleIDs: try c.decodeIfPresent([String].self, forKey: .onlyBundleIDs) ?? [],
      onlyTerminals: try c.decodeIfPresent(Bool.self, forKey: .onlyTerminals) ?? false)
    do {
      self.sources =
        Self.uniqueSourceDescriptors(
          try c.decodeIfPresent([CandidateSourceDescriptor].self, forKey: .sources) ?? [])
    } catch DecodingError.dataCorrupted(let context)
      where context.codingPath.last?.stringValue
      == CandidateSourceDescriptor.CodingKeys.live.rawValue
    {
      // A `live` that is neither of its values, said in the manifest's terms.
      throw PluginError.failure("manifest.json \(context.debugDescription)")
    }
    self.permissions = Set(
      try c.decodeIfPresent([PluginPermission].self, forKey: .permissions) ?? [])
    self.help = try c.decodeIfPresent(PluginHelp.self, forKey: .help) ?? PluginHelp()
    self.detect = try c.decodeIfPresent(PluginDetectSpec.self, forKey: .detect)
    self.modules = try c.decodeIfPresent([PluginModuleDeclaration].self, forKey: .modules) ?? []
    self.statusModules =
      try c.decodeIfPresent([String: String].self, forKey: .statusModules) ?? [:]
    self.popups =
      try c.decodeIfPresent([String: PluginPopupPreset].self, forKey: .popups) ?? [:]
    self.widgets =
      try c.decodeIfPresent([String: PluginWidgetPreset].self, forKey: .widgets) ?? [:]
    self.monitors =
      try c.decodeIfPresent([String: PluginMonitorPreset].self, forKey: .monitors) ?? [:]
    self.services =
      try c.decodeIfPresent([PluginServiceDeclaration].self, forKey: .services) ?? []
    self.emits = Self.uniqueTrimmed(try c.decodeIfPresent([String].self, forKey: .emits) ?? [])
  }

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(name, forKey: .name)
    try c.encode(version, forKey: .version)
    try c.encode(description, forKey: .description)
    try c.encodeIfPresent(binary, forKey: .binary)
    try c.encodeIfPresent(sandbox, forKey: .sandbox)
    if !fetchURLs.isEmpty { try c.encode(fetchURLs, forKey: .fetchURLs) }
    if !fetchSettings.isEmpty { try c.encode(fetchSettings, forKey: .fetchSettings) }
    try c.encodeIfPresent(fetchLimits, forKey: .fetchLimits)
    if !appleEventsTargets.isEmpty {
      try c.encode(appleEventsTargets, forKey: .appleEventsTargets)
    }
    if !appItemsKinds.isEmpty {
      try c.encode(appItemsKinds.map(\.rawValue), forKey: .appItemsKinds)
    }
    if !listen.isEmpty { try c.encode(listen, forKey: .listen) }
    try c.encodeIfPresent(lifecycle, forKey: .lifecycle)
    if !watchSettings.isEmpty { try c.encode(watchSettings, forKey: .watchSettings) }
    if !settings.isEmpty { try c.encode(settings, forKey: .settings) }
    try c.encodeIfPresent(hints, forKey: .hints)
    try c.encodeIfPresent(query, forKey: .query)
    if !commands.isEmpty { try c.encode(commands, forKey: .commands) }
    if !mappings.isEmpty { try c.encode(mappings, forKey: .mappings) }
    if !status.isEmpty { try c.encode(status, forKey: .status) }
    if !bangs.isEmpty { try c.encode(bangs, forKey: .bangs) }
    try c.encodeIfPresent(defaultBangIcon, forKey: .defaultBangIcon)
    if !navigation.isEmpty { try c.encode(navigation, forKey: .navigation) }
    if !bindings.isEmpty {
      let encodedBindings = Dictionary(
        uniqueKeysWithValues: bindings.map { ($0.key.description, $0.value) })
      try c.encode(encodedBindings, forKey: .bindings)
    }
    if !terminalEmulators.isEmpty {
      try c.encode(terminalEmulators, forKey: .terminalEmulators)
    }
    if !onDemandHints.isEmpty { try c.encode(onDemandHints, forKey: .onDemandHints) }
    if !ownTextEditing.isEmpty { try c.encode(ownTextEditing, forKey: .ownTextEditing) }
    if !browserEngines.isEmpty {
      var byEngine: [String: [String]] = [:]
      for (bundleID, engine) in browserEngines.engines {
        byEngine[engine.rawValue, default: []].append(bundleID)
      }
      try c.encode(byEngine.mapValues { $0.sorted() }, forKey: .browserEngines)
    }
    if !queryAliases.isEmpty { try c.encode(queryAliases.aliases, forKey: .queryAliases) }
    if priority != 25 { try c.encode(priority, forKey: .priority) }
    if !selector.onlyBundleIDs.isEmpty {
      try c.encode(selector.onlyBundleIDs, forKey: .onlyBundleIDs)
    }
    if selector.onlyTerminals { try c.encode(true, forKey: .onlyTerminals) }
    if !sources.isEmpty { try c.encode(sources, forKey: .sources) }
    if !capabilities.isEmpty {
      try c.encode(capabilities.sorted { $0.rawValue < $1.rawValue }, forKey: .capabilities)
    }
    if !permissions.isEmpty {
      try c.encode(permissions.sorted { $0.rawValue < $1.rawValue }, forKey: .permissions)
    }
    if !help.topics.isEmpty { try c.encode(help, forKey: .help) }
    try c.encodeIfPresent(detect, forKey: .detect)
    if !modules.isEmpty { try c.encode(modules, forKey: .modules) }
    if !statusModules.isEmpty { try c.encode(statusModules, forKey: .statusModules) }
    if !popups.isEmpty { try c.encode(popups, forKey: .popups) }
    if !widgets.isEmpty { try c.encode(widgets, forKey: .widgets) }
    if !monitors.isEmpty { try c.encode(monitors, forKey: .monitors) }
    if !services.isEmpty { try c.encode(services, forKey: .services) }
    if !emits.isEmpty { try c.encode(emits, forKey: .emits) }
  }

  /// Every key a `bindings` entry may use.
  private static let bindableKeys = Set(URLEventHandler.sourceCommandBindingKeys)

  private static func uniqueTrimmed(_ values: [String]) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for value in values {
      let trimmed = value.trimmed
      guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
      out.append(trimmed)
    }
    return out
  }

  private static func uniqueSourceDescriptors(
    _ values: [CandidateSourceDescriptor]
  ) -> [CandidateSourceDescriptor] {
    var seen = Set<String>()
    var out: [CandidateSourceDescriptor] = []
    for value in values {
      var descriptor = value
      descriptor.name = descriptor.name.trimmed
      let key = descriptor.name.lowercased()
      guard !descriptor.name.isEmpty, seen.insert(key).inserted else { continue }
      out.append(descriptor)
    }
    return out
  }

  /// The most aliases one manifest declares, and the longest token and
  /// words, in UTF-8 bytes.
  static let maxQueryAliases = 256
  static let maxQueryAliasTokenBytes = 16
  static let maxQueryAliasWordsBytes = 64

  /// `query_aliases` as a table. A token is lowercase, without whitespace,
  /// and carries a character that is neither a letter nor a digit: a word
  /// the flashlight already scores stays that word. Its words are lowercase
  /// letters, digits and `_`.
  private static func queryAliases(_ declared: [String: String]) throws -> QueryAliasTable {
    guard declared.count <= maxQueryAliases else {
      throw PluginError.failure(
        "manifest.json query_aliases declares more than \(maxQueryAliases) tokens")
    }
    let words = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_")
    for token in declared.keys.sorted() {
      let scalars = token.unicodeScalars
      guard !token.isEmpty, token.utf8.count <= maxQueryAliasTokenBytes,
        token == token.lowercased(),
        !scalars.contains(where: { $0.properties.isWhitespace }),
        scalars.contains(where: { !CharacterSet.alphanumerics.contains($0) })
      else {
        throw PluginError.failure(
          "manifest.json query_aliases: \"\(token)\" is not a token (lowercase, no "
            + "whitespace, at most \(maxQueryAliasTokenBytes) bytes, with a character that "
            + "is neither a letter nor a digit)")
      }
      let value = declared[token] ?? ""
      guard !value.isEmpty, value.utf8.count <= maxQueryAliasWordsBytes,
        value.unicodeScalars.allSatisfy({ words.contains($0) })
      else {
        throw PluginError.failure(
          "manifest.json query_aliases.\(token): words are lowercase letters, digits and _ "
            + "(at most \(maxQueryAliasWordsBytes) bytes)")
      }
    }
    return QueryAliasTable(declared)
  }

  /// `browser_engines` as a table. An engine the host does not know, an id
  /// that is not a bundle id and a browser listed twice each fail the load.
  private static func browserEngines(_ declared: [String: [String]]) throws
    -> BrowserEngineTable
  {
    var engines: [String: BrowserEngine] = [:]
    for name in declared.keys.sorted() {
      guard let engine = BrowserEngine(rawValue: name) else {
        let known = BrowserEngine.allCases.map(\.rawValue).joined(separator: ", ")
        throw PluginError.failure(
          "manifest.json browser_engines: \(name) is not an engine (\(known))")
      }
      for bundleID in declared[name] ?? [] {
        guard SecureInputRelease.isBundleID(bundleID) else {
          throw PluginError.failure("manifest.json browser_engines.\(name): not a bundle id")
        }
        guard engines.updateValue(engine, forKey: bundleID) == nil else {
          throw PluginError.failure(
            "manifest.json browser_engines: \(bundleID) is declared twice")
        }
      }
    }
    return BrowserEngineTable(engines)
  }

  /// What `host.fetch` may reach for this plugin: the `fetch_urls` prefixes
  /// and the URL each `fetch_settings` setting holds. A value the host would
  /// not fetch adds nothing.
  func fetchAllowlist(settings: [String: PluginConfigValue]) -> [String] {
    let allowLoopback = capabilities.contains(.fetchLoopback)
    return fetchURLs
      + fetchSettings.compactMap { name in
        guard case .string(let url)? = settings[name],
          PluginHostFetch.isFetchable(url, allowLoopback: allowLoopback)
        else {
          return nil
        }
        return url
      }
  }

  /// The bounds of this plugin's `host.fetch` responses.
  var effectiveFetchLimits: PluginFetchLimits { fetchLimits?.limits ?? .standard }

  static func decode(data: Data) throws -> PluginManifest {
    try rejectUnknownManifestKeys(in: data)
    let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
    try manifest.validate()
    return manifest
  }

  static func load(from root: URL) throws -> PluginManifest {
    let url = root.appendingPathComponent("manifest.json")
    if FileManager.default.fileExists(atPath: url.path) {
      let data = try Data(contentsOf: url)
      return try decode(data: data)
    }
    if let embedded = try? BinaryMetadataReader.readManifest(fromDirectory: root) {
      return embedded
    }
    let data = try Data(contentsOf: url)
    return try decode(data: data)
  }

  /// Strict unknown-key rejection, derived uniformly from each schema type's
  /// `CodingKeys` — new manifest surface only ever arrives together with a
  /// protocol change, so "unknown key" always means "typo or stale host",
  /// never ambiguity.
  private static func rejectUnknownManifestKeys(in data: Data) throws {
    let object = try JSONSerialization.jsonObject(with: data)
    guard let dictionary = object as? [String: Any] else { return }

    func keys<K: CodingKey & CaseIterable>(_ type: K.Type) -> Set<String> {
      Set(K.allCases.map(\.stringValue))
    }

    if dictionary["codec"] != nil {
      throw PluginError.failure(
        "manifest.json field codec was removed; Protocol v1 uses a single binary wire format")
    }
    for retired in ["worker", "dylib", "exec", "install"] where dictionary[retired] != nil {
      throw PluginError.failure(
        "manifest.json field \(retired) was removed; declare \"binary\" (e.g. \"flash-plugin-<id>\")"
      )
    }
    try rejectUnknownKeys(
      in: dictionary, allowed: keys(CodingKeys.self), path: "manifest.json")
    try rejectObject(
      dictionary["sandbox"], allowed: keys(PluginSandboxSpec.CodingKeys.self),
      path: "manifest.json sandbox")
    try rejectObject(
      dictionary["fetch_limits"], allowed: keys(PluginFetchLimitsDeclaration.CodingKeys.self),
      path: "manifest.json fetch_limits")
    try rejectObject(
      dictionary["hints"], allowed: keys(PluginHints.CodingKeys.self),
      path: "manifest.json hints")
    try rejectObject(
      dictionary["query"], allowed: keys(PluginQuery.CodingKeys.self),
      path: "manifest.json query")
    if let settings = dictionary["settings"] as? [String: Any] {
      for name in settings.keys.sorted() {
        try rejectObject(
          settings[name], allowed: keys(PluginSettingDeclaration.CodingKeys.self),
          path: "manifest.json settings.\(name)")
      }
    }
    try rejectArrayObjects(
      dictionary["commands"], allowed: keys(PluginCommandRegistration.CodingKeys.self),
      path: "manifest.json commands")
    for (index, command) in ((dictionary["commands"] as? [[String: Any]]) ?? []).enumerated() {
      try rejectArrayObjects(
        command["args"], allowed: keys(PluginCommandArgument.CodingKeys.self),
        path: "manifest.json commands[\(index)].args")
    }
    try rejectArrayObjects(
      dictionary["mappings"], allowed: keys(PluginMappingRegistration.CodingKeys.self),
      path: "manifest.json mappings")
    try rejectArrayObjects(
      dictionary["sources"], allowed: keys(CandidateSourceDescriptor.CodingKeys.self),
      path: "manifest.json sources")
    try rejectArrayObjects(
      dictionary["bangs"], allowed: keys(PluginBangRegistration.CodingKeys.self),
      path: "manifest.json bangs")
    if let help = dictionary["help"] as? [String: Any] {
      try rejectUnknownKeys(
        in: help, allowed: keys(PluginHelp.CodingKeys.self), path: "manifest.json help")
      try rejectArrayObjects(
        help["topics"], allowed: keys(PluginHelpTopic.CodingKeys.self),
        path: "manifest.json help.topics")
    }
    try rejectArrayObjects(
      dictionary["modules"], allowed: keys(PluginModuleDeclaration.CodingKeys.self),
      path: "manifest.json modules")
    if let popups = dictionary["popups"] as? [String: Any] {
      for name in popups.keys.sorted() {
        try rejectObject(
          popups[name], allowed: keys(PluginPopupPreset.CodingKeys.self),
          path: "manifest.json popups.\(name)")
      }
    }
    if let widgets = dictionary["widgets"] as? [String: Any] {
      for name in widgets.keys.sorted() {
        try rejectObject(
          widgets[name], allowed: keys(PluginWidgetPreset.CodingKeys.self),
          path: "manifest.json widgets.\(name)")
      }
    }
    if let monitors = dictionary["monitors"] as? [String: Any] {
      for name in monitors.keys.sorted() {
        try rejectObject(
          monitors[name], allowed: keys(PluginMonitorPreset.CodingKeys.self),
          path: "manifest.json monitors.\(name)")
      }
    }
    try rejectArrayObjects(
      dictionary["services"], allowed: keys(PluginServiceDeclaration.CodingKeys.self),
      path: "manifest.json services")
    if let detect = dictionary["detect"] {
      try rejectDetect(detect, path: "manifest.json detect")
    }
  }

  private static func rejectDetect(_ value: Any, path: String) throws {
    guard let object = value as? [String: Any] else { return }
    let allowed = Set(PluginDetectSpec.CodingKeys.allCases.map(\.stringValue))
    try rejectUnknownKeys(in: object, allowed: allowed, path: path)
    if let children = object["any"] as? [Any] {
      for (index, child) in children.enumerated() {
        try rejectDetect(child, path: "\(path).any[\(index)]")
      }
    }
    if let children = object["all"] as? [Any] {
      for (index, child) in children.enumerated() {
        try rejectDetect(child, path: "\(path).all[\(index)]")
      }
    }
  }

  private static func rejectObject(
    _ value: Any?,
    allowed: Set<String>,
    path: String
  ) throws {
    guard let object = value as? [String: Any] else { return }
    try rejectUnknownKeys(in: object, allowed: allowed, path: path)
  }

  private static func rejectArrayObjects(
    _ value: Any?,
    allowed: Set<String>,
    path: String
  ) throws {
    guard let objects = value as? [[String: Any]] else { return }
    for (index, object) in objects.enumerated() {
      try rejectUnknownKeys(
        in: object,
        allowed: allowed,
        path: "\(path)[\(index)]")
    }
  }

  private static func rejectUnknownKeys(
    in object: [String: Any],
    allowed: Set<String>,
    path: String
  ) throws {
    let unknown = object.keys.filter { !allowed.contains($0) }.sorted()
    if !unknown.isEmpty {
      // All of them at once — an author with three typos fixes three typos,
      // not one per load attempt.
      throw PluginError.failure(
        "\(path) unknown field\(unknown.count == 1 ? "" : "s") \(unknown.joined(separator: ", "))")
    }
  }

  func validate() throws {
    let required = [
      ("id", id),
      ("name", name),
      ("version", version),
      ("description", description),
    ]
    for (field, value) in required {
      if value.trimmed.isEmpty {
        throw PluginError.failure("manifest.json field \(field) must not be empty")
      }
    }
    for (key, bindings) in self.bindings {
      for (bundle, binding) in bindings {
        if let error = binding.validationError(for: key) {
          throw PluginError.failure("manifest.json bindings \(key) for \"\(bundle)\": \(error)")
        }
      }
    }
    for name in settings.keys.sorted() {
      if let error = settings[name]?.validationError(name: name) {
        throw PluginError.failure("manifest.json settings.\(name) \(error)")
      }
    }
    for name in watchSettings where settings[name]?.type != .string {
      throw PluginError.failure(
        "manifest.json watch_settings names \(name), which settings does not declare as a string")
    }
    for name in fetchSettings where settings[name]?.type != .string {
      throw PluginError.failure(
        "manifest.json fetch_settings names \(name), which settings does not declare as a string")
    }
    if lifecycle == .publishThenExit {
      guard hasRuntimeProcess else {
        throw PluginError.failure("manifest.json lifecycle publish_then_exit needs binary")
      }
      guard !sources.isEmpty else {
        throw PluginError.failure("manifest.json lifecycle publish_then_exit needs sources")
      }
      guard liveSources == nil else {
        throw PluginError.failure(
          "manifest.json lifecycle publish_then_exit publishes its catalog and exits: its "
            + "sources cannot be live")
      }
      let declared = publishThenExitSurfacesDeclared
      if !declared.isEmpty {
        throw PluginError.failure(
          "manifest.json lifecycle publish_then_exit allows sources alone: remove "
            + declared.joined(separator: ", "))
      }
    } else if !watchSettings.isEmpty, !hasRuntimeProcess {
      throw PluginError.failure(
        "manifest.json watch_settings requires a runtime process (binary)")
    }
    for source in sources {
      if let catalogFile = source.catalogFile {
        guard !catalogFile.isEmpty, catalogFile == catalogFile.trimmed, catalogFile != ".",
          !catalogFile.hasPrefix("/"), !catalogFile.contains("/"), !catalogFile.contains("\\"),
          !catalogFile.contains(".."), !catalogFile.contains("\0")
        else {
          throw PluginError.failure(
            "manifest.json source \(source.name) catalog_file must be a relative filename without path separators or \"..\""
          )
        }
        guard source.live == nil else {
          throw PluginError.failure(
            "manifest.json source \(source.name) cannot combine catalog_file with live")
        }
      }
    }
    if let binary {
      guard !binary.isEmpty, binary == binary.trimmed, binary != ".",
        !binary.hasPrefix("/"), !binary.contains("/"), !binary.contains("\\"),
        !binary.contains(".."), !binary.contains("\0")
      else {
        throw PluginError.failure(
          "manifest.json field binary must be a relative filename without path separators or \"..\""
        )
      }
    } else {
      // Pure declarative data pack: no child process ever runs, so any surface
      // that would need RPC into (or events delivered to) the plugin is
      // invalid. Mappings, help topics, bindings, app declarations, query
      // aliases, and static catalog_file sources are the complete allowed
      // surface.
      let hasDynamicSources = sources.contains { $0.catalogFile == nil }
      let processBound: [(String, Bool)] = [
        ("listen", !listen.isEmpty),
        ("hints", hints != nil),
        ("query", query != nil),
        ("commands", !commands.isEmpty),
        ("status", !status.isEmpty),
        ("bangs", !bangs.isEmpty),
        ("navigation", !navigation.isEmpty),
        ("sources", hasDynamicSources),
        ("capabilities", !capabilities.isEmpty),
        ("permissions", !permissions.isEmpty),
        ("settings", !settings.isEmpty),
        ("sandbox", sandbox != nil),
        ("fetch_urls", !fetchURLs.isEmpty),
        ("fetch_settings", !fetchSettings.isEmpty),
        ("fetch_limits", fetchLimits != nil),
        ("apple_events_targets", !appleEventsTargets.isEmpty),
        ("app_items_kinds", !appItemsKinds.isEmpty),
        ("modules", !modules.isEmpty),
        ("services", !services.isEmpty),
        ("emits", !emits.isEmpty),
      ]
      if let field = processBound.first(where: { $0.1 })?.0 {
        throw PluginError.failure(
          "manifest.json without binary cannot declare \(field) — it requires a plugin process"
        )
      }
    }
    // A host-performed capability comes with the allowlist it is checked
    // against, and only with it.
    if capabilities.contains(.fetchLoopback), !capabilities.contains(.networkFetch) {
      throw PluginError.failure(
        "manifest.json fetch_loopback capability requires the network_fetch capability")
    }
    if capabilities.contains(.networkFetch) == (fetchURLs.isEmpty && fetchSettings.isEmpty) {
      throw PluginError.failure(
        "manifest.json network_fetch capability comes with fetch_urls or fetch_settings, "
          + "and only with them")
    }
    if let fetchLimits {
      guard capabilities.contains(.networkFetch) else {
        throw PluginError.failure("manifest.json fetch_limits needs the network_fetch capability")
      }
      if let error = fetchLimits.validationError {
        throw PluginError.failure("manifest.json \(error)")
      }
    }
    let allowLoopback = capabilities.contains(.fetchLoopback)
    for prefix in fetchURLs
    where !PluginHostFetch.isFetchable(prefix, allowLoopback: allowLoopback) {
      if allowLoopback {
        throw PluginError.failure(
          "manifest.json fetch_urls entries must be https:// or loopback http(s):// prefixes: \(prefix)"
        )
      } else {
        throw PluginError.failure(
          "manifest.json fetch_urls entries must be https:// prefixes: \(prefix)")
      }
    }
    if capabilities.contains(.appleEvents) != !appleEventsTargets.isEmpty {
      throw PluginError.failure(
        "manifest.json apple_events capability and apple_events_targets must be declared together"
      )
    }
    for target in appleEventsTargets where !ConfigLoader.isValidBundleID(target) {
      throw PluginError.failure(
        "manifest.json apple_events_targets entries must be bundle ids: \(target)")
    }
    if capabilities.contains(.appItems) != !appItemsKinds.isEmpty {
      throw PluginError.failure(
        "manifest.json app_items capability and app_items_kinds must be declared together"
      )
    }
    if listen.contains(HostEvent.calendarChanged.rawValue), !capabilities.contains(.calendar) {
      throw PluginError.failure(
        "manifest.json listen \(HostEvent.calendarChanged.rawValue) requires the calendar capability"
      )
    }
    if listen.contains(HostEvent.clipboardChanged.rawValue), !capabilities.contains(.clipboardRead)
    {
      throw PluginError.failure(
        "manifest.json listen \(HostEvent.clipboardChanged.rawValue) requires the clipboard_read capability"
      )
    }
    for pattern in listen
    where pattern.hasPrefix("core:windows") || pattern.hasPrefix("core:screens") {
      if !capabilities.contains(.windows) {
        throw PluginError.failure(
          "manifest.json listen \(pattern) requires the windows capability")
      }
    }
    if let spec = sandboxSpec {
      for service in spec.mach where !PluginSandbox.isValidMachServiceName(service) {
        throw PluginError.failure(
          "manifest.json sandbox.mach entry must be a valid mach service name: \(service)")
      }
      for path in spec.fsRead where !PluginSandbox.isValidFSReadPath(path) {
        throw PluginError.failure(
          "manifest.json sandbox.fs_read entry must be an allowed ~/ or absolute path: \(path)")
      }
      for key in spec.fsReadSettings where settings[key]?.type != .string {
        throw PluginError.failure(
          "manifest.json sandbox.fs_read_settings names \(key), which settings does not declare as a string"
        )
      }
      if let portKey = spec.loopbackListenPortSetting {
        guard capabilities.contains(.networkListen) else {
          throw PluginError.failure(
            "manifest.json sandbox.loopback_listen_port_setting requires the network_listen capability"
          )
        }
        guard settings[portKey]?.type == .integer else {
          throw PluginError.failure(
            "manifest.json sandbox.loopback_listen_port_setting names \(portKey), which settings does not declare as an integer"
          )
        }
      }
      if let enabledKey = spec.loopbackListenEnabledSetting {
        guard spec.loopbackListenPortSetting != nil else {
          throw PluginError.failure(
            "manifest.json sandbox.loopback_listen_enabled_setting requires loopback_listen_port_setting"
          )
        }
        guard settings[enabledKey]?.type == .boolean else {
          throw PluginError.failure(
            "manifest.json sandbox.loopback_listen_enabled_setting names \(enabledKey), which settings does not declare as a boolean"
          )
        }
      }
    }
    // `network` composes `network-outbound` into the deny-default profile and
    // grants nothing else; an unsandboxed process has no profile to widen.
    if capabilities.contains(.network), sandboxSpec == nil {
      throw PluginError.failure(
        "manifest.json network capability only composes the sandbox profile; an unsandboxed "
          + "plugin cannot declare it")
    }
    if capabilities.contains(.networkListen) {
      guard let spec = sandboxSpec, spec.loopbackListenPortSetting != nil else {
        throw PluginError.failure(
          "manifest.json network_listen capability requires sandbox.loopback_listen_port_setting")
      }
    }
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")
    // Reject `.`/`..`/anything containing `..`: the id becomes the plugin's
    // FLASH_PLUGIN_DATA_DIR component (baseDataDir/<id>), so `..` would escape
    // the data root. Only reachable via a `file:` plugin, but cheap to close.
    guard id.lowercased() == id, id != ".", id != "..", !id.contains(".."),
      id.unicodeScalars.allSatisfy({ allowed.contains($0) })
    else {
      throw PluginError.failure(
        "manifest.json id must be lowercase [a-z0-9._-] and not contain \"..\"")
    }
    // `[plugins.<id>]` holds a plugin's settings beside `[plugins]`' own.
    guard !ConfigLoader.pluginsSettingKeys.contains(id) else {
      throw PluginError.failure("manifest.json id \(id) is a [plugins] setting")
    }
    guard !NamespaceLedger.reservedStatusNamespaces.contains(id) else {
      throw PluginError.failure(
        "manifest.json id \(id) collides with a reserved Flash status namespace")
    }
    // A plugin command is always `flash <command> <subcommand>`, two words of
    // `[a-z][a-z0-9_]*` like every Flash command (`*` is the wildcard
    // subcommand). A command with no subcommand is rejected here so it cannot
    // be registered. An entry under one of Flash's topics is a core command
    // the plugin performs, so it must name one Flash asks of the focused app.
    for command in commands {
      if command.command.trimmed.isEmpty {
        throw PluginError.failure("plugin command must not be empty")
      }
      let subcommand = command.subcommand
      if subcommand.trimmed.isEmpty {
        throw PluginError.commandConflict(
          "plugin \(id) failed to load: flash \(command.command) requires a subcommand "
            + "(flash \(command.command) <subcommand>)")
      }
      if subcommand != subcommand.trimmed || subcommand.contains(where: { $0.isWhitespace }) {
        throw PluginError.failure(
          "plugin command \(command.command) subcommand must be a single token")
      }
      guard CommandName.isWord(command.command),
        subcommand == "*" || CommandName.isWord(subcommand)
      else {
        throw PluginError.commandConflict(
          "plugin \(id) failed to load: flash \(command.command) \(subcommand) must be two "
            + "words of [a-z][a-z0-9_]* (or the * subcommand)")
      }
      if command.isCoreCommand {
        guard subcommand != "*",
          URLEventHandler.sourceCommandNames.contains(CommandName(command.command, subcommand))
        else {
          throw PluginError.failure(
            "plugin \(id) failed to load: flash \(command.command) \(subcommand) is not a command "
              + "Flash asks of the focused app")
        }
      } else if command.confirm != nil, subcommand == "*" {
        // The question names what it gates: one command, not whatever
        // words follow the wildcard.
        throw PluginError.failure(
          "manifest.json commands \(command.command) *: confirm needs a named subcommand")
      }
      if let confirm = command.confirm, PluginProtocol.confirmPrompt(confirm) == nil {
        throw PluginError.failure(
          "manifest.json commands \(command.command) \(subcommand) confirm needs a non-empty "
            + "prompt of at most \(PluginProtocol.maxConfirmBytes) bytes")
      }
      if let error = command.argsValidationError {
        throw PluginError.failure(
          "manifest.json commands \(command.command) \(subcommand) \(error)")
      }
    }
    if let conflict = Self.commandClaimFailures([self])[id] {
      throw PluginError.commandConflict(conflict)
    }
    // Every source declares one resource type, the word `@<type>` filters by
    // (`ResourceTypes`): not one Flash feeds, and of its contract's kind.
    // Plugins share the same per-descriptor live/kind granularity as core sources.
    for source in sources {
      if let reason = ResourceTypes.pluginRejection(type: source.type, kind: source.kind) {
        throw PluginError.failure("plugin source \(source.name) \(reason)")
      }
    }
    for bang in bangs {
      if bang.token.trimmed.isEmpty {
        throw PluginError.failure("plugin bang token must not be empty")
      }
      if CoreBangs.bang(token: bang.token) != nil {
        throw PluginError.failure("plugin bang \(bang.token) is one of Flash's own bangs")
      }
      let hasSource = !(bang.source?.trimmed.isEmpty ?? true)
      let hasType = !(bang.type?.trimmed.isEmpty ?? true)
      if hasSource && hasType {
        throw PluginError.failure(
          "plugin bang \(bang.token) must specify at most one of source or type")
      }
      // A bang's completion source must be one this plugin actually serves —
      // a typo here would silently swap the pool to nothing.
      if let source = bang.source, !source.isEmpty, !candidateSources.contains(source) {
        throw PluginError.failure(
          "plugin bang \(bang.token) source \(source) must name a declared sources[] entry")
      }
      if let rawType = bang.type {
        let trimmedType = rawType.trimmed.lowercased()
        guard !trimmedType.isEmpty, ResourceTypes.isValidName(trimmedType) else {
          throw PluginError.failure(
            "plugin bang \(bang.token) type \(rawType) must be a valid resource type")
        }
      }
    }
    for mapping in mappings {
      guard let scope = ModeScope(rawValue: mapping.mode) else {
        throw PluginError.failure(
          "plugin mapping mode \(mapping.mode) must be all, normal, insert, terminal, command, "
            + "hyper, hold, text or visual")
      }
      // Security invariant: plugins may bind keys ONLY to typed Flash commands,
      // never to arbitrary unsandboxed external shell commands.
      guard mapping.command.first == "flash", mapping.command.count >= 2 else {
        throw PluginError.failure(
          "plugin mapping \(mapping.key) must invoke a flash command, never an external shell command"
        )
      }
      // The config's rule: the command line reads only native chords.
      if scope == .command, ModeMapping.parseNativeHotkey(mapping.key) == nil {
        throw PluginError.failure(
          "plugin mapping \(mapping.key) in command mode must be a single modified key")
      }
    }
    for prefix in query?.prefixes ?? [] {
      guard !prefix.isEmpty, prefix.trimmed == prefix,
        !prefix.contains(where: { $0.isWhitespace })
      else {
        throw PluginError.failure(
          "plugin query prefix must be a non-whitespace literal")
      }
    }
    let statusAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-")
    for segment in statusSegments {
      guard segment.lowercased() == segment,
        segment.unicodeScalars.allSatisfy({ statusAllowed.contains($0) })
      else {
        throw PluginError.failure(
          "plugin status segment \(segment) must be lowercase [a-z0-9_-]")
      }
    }
    for prefix in query?.prefixes ?? [] where NamespaceLedger.reservedQuerySigils.contains(prefix) {
      throw PluginError.failure(
        "plugin query prefix \"\(prefix)\" collides with a reserved flashlight sigil")
    }
    for command in pluginCommands {
      let word = command.command.trimmed.lowercased()
      if NamespaceLedger.reservedBuiltinCommands.contains(word) {
        throw PluginError.commandConflict(
          "plugin \(id) failed to load: command \"\(word)\" collides with Flash command-line builtin"
        )
      }
      if NamespaceLedger.reservedExCommands.contains(word) {
        throw PluginError.commandConflict(
          "plugin \(id) failed to load: command \"\(word)\" collides with Flash command-line ex command"
        )
      }
    }
    for bundleID in terminalEmulators where !SecureInputRelease.isBundleID(bundleID) {
      throw PluginError.failure(
        "manifest.json terminal_emulators entry \"\(bundleID)\" is not a valid bundle identifier")
    }
    for name in statusModules.keys.sorted() where !NamespaceLedger.isValidPresetKey(name) {
      throw PluginError.failure(
        "manifest.json status_modules key \"\(name)\" must be lowercase [a-z0-9_-]")
    }
    for name in popups.keys.sorted() where !NamespaceLedger.isValidPresetKey(name) {
      throw PluginError.failure(
        "manifest.json popups key \"\(name)\" must be lowercase [a-z0-9_-]")
    }
    for name in widgets.keys.sorted() where !NamespaceLedger.isValidPresetKey(name) {
      throw PluginError.failure(
        "manifest.json widgets key \"\(name)\" must be lowercase [a-z0-9_-]")
    }
    for name in monitors.keys.sorted() where !NamespaceLedger.isValidPresetKey(name) {
      throw PluginError.failure(
        "manifest.json monitors key \"\(name)\" must be lowercase [a-z0-9_-]")
    }
    var seenModuleIDs = Set<String>()
    for module in modules {
      guard NamespaceLedger.isValidPresetKey(module.id) else {
        throw PluginError.failure(
          "manifest.json modules id \"\(module.id)\" must be lowercase [a-z0-9_-]")
      }
      guard seenModuleIDs.insert(module.id).inserted else {
        throw PluginError.failure("manifest.json modules repeats id \"\(module.id)\"")
      }
      if let ttl = module.idleTTLMs, ttl <= 0 {
        throw PluginError.failure(
          "manifest.json modules.\(module.id) idle_ttl_ms must be > 0")
      }
    }
    var seenServices = Set<String>()
    for service in services {
      guard NamespaceLedger.isValidServiceInterface(service.interface) else {
        throw PluginError.failure(
          "manifest.json services interface \"\(service.interface)\" must match <name>.v<N>")
      }
      guard seenServices.insert(service.interface).inserted else {
        throw PluginError.failure(
          "manifest.json services repeats interface \"\(service.interface)\"")
      }
      if let confirm = service.confirm, PluginProtocol.confirmPrompt(confirm) == nil {
        throw PluginError.failure(
          "manifest.json services.\(service.interface) confirm needs a non-empty prompt of at most \(PluginProtocol.maxConfirmBytes) bytes"
        )
      }
    }
    let emitPrefix = "\(id):"
    for eventName in emits {
      guard eventName.hasPrefix(emitPrefix), eventName.count > emitPrefix.count else {
        throw PluginError.failure(
          "manifest.json emits entry \"\(eventName)\" must start with \"\(emitPrefix)\"")
      }
    }
  }

  /// Plugin command names that cannot be shared. A plugin command is
  /// `flash <command> <subcommand>`; a command name another plugin's own
  /// command uses fails every plugin that claims it. An entry under one of
  /// Flash's topics declares a core command and claims no name: `validate()`
  /// holds it to the commands Flash asks of the focused app.
  static func commandClaimFailures(_ manifests: [PluginManifest]) -> [String: String] {
    struct Claim {
      var pluginID: String
    }
    var owners: [String: [Claim]] = [:]
    var failures: [String: String] = [:]
    func note(_ id: String, _ message: String) {
      if let existing = failures[id] {
        failures[id] = existing + "; " + message
      } else {
        failures[id] = message
      }
    }
    for manifest in manifests {
      var commandNames = Set<String>()
      var pairs = Set<String>()
      for command in manifest.commands {
        let name = command.command.trimmed.lowercased()
        guard !name.isEmpty else { continue }
        let subcommand = command.subcommand.trimmed.lowercased()
        if !pairs.insert(name + "\u{1f}" + subcommand).inserted {
          note(
            manifest.id,
            "plugin \(manifest.id) failed to load: flash \(name) \(subcommand) conflicts — "
              + "declared more than once")
        }
        guard !URLEventHandler.isTopic(name) else { continue }
        if commandNames.insert(name).inserted {
          owners[name, default: []].append(Claim(pluginID: manifest.id))
        }
      }
    }
    for (token, claims) in owners {
      let plugins = Array(Set(claims.map(\.pluginID))).sorted()
      guard plugins.count > 1 else { continue }
      for id in plugins {
        note(
          id,
          "plugin \(id) failed to load: flash \(token) conflicts — \(token) is declared by "
            + plugins.joined(separator: ", "))
      }
    }
    return failures
  }
}

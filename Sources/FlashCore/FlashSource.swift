import AppKit

public enum FlashSourceReadinessPolicy: Sendable {
  /// Safe to keep prepared from AX/workspace invalidation while the app
  /// is focused.
  case continuous
  /// Run only when the user activates Flash.
  case activationOnly
  /// Results depend on external state Flash cannot observe reliably.
  case volatile
}

public enum FlashSourceActivationPolicy: Equatable, Sendable {
  /// Source is always available. Used by the generic AX and application
  /// sources.
  case always
  /// Source is enabled when at least one matching bundle id is running.
  case bundleIDs(Set<String>)
  /// Source is enabled when at least one known terminal app is running.
  case terminalBundles
}

public struct FlashSourceCapabilities: OptionSet, Sendable {
  public let rawValue: Int

  public init(rawValue: Int) {
    self.rawValue = rawValue
  }

  public static let jumpTargets = FlashSourceCapabilities(rawValue: 1 << 0)
  public static let candidates = FlashSourceCapabilities(rawValue: 1 << 1)
  public static let documentURL = FlashSourceCapabilities(rawValue: 1 << 2)
  public static let appActivation = FlashSourceCapabilities(rawValue: 1 << 3)
  /// Source can restore movement-history entries addressed by URL-like
  /// schemes it registered, e.g. `tmux://window/<target>`.
  public static let navigationRoutes = FlashSourceCapabilities(rawValue: 1 << 4)

  /// Human-readable list of the flags this set carries, for trace logs.
  /// Order is stable so log lines diff cleanly between runs.
  public var traceDescription: String {
    var names: [String] = []
    if contains(.jumpTargets) { names.append("jumpTargets") }
    if contains(.candidates) { names.append("candidates") }
    if contains(.documentURL) { names.append("documentURL") }
    if contains(.appActivation) { names.append("appActivation") }
    if contains(.navigationRoutes) { names.append("navigationRoutes") }
    return names.isEmpty ? "none" : names.joined(separator: "|")
  }
}

public enum CandidateScope: Sendable {
  case running
  case all
}

public enum CandidateKind: Sendable, Equatable {
  case app
  /// Any non-app candidate, tagged by its source's wire-kind string
  /// (e.g. "browser_tab", "note", "tmux_window"). Both native
  /// sources and stdio plugins funnel through this single case so the
  /// runtime carries no per-integration kinds.
  case plugin(String)
}

public enum CandidateSourceKind: String, Codable, Sendable, Equatable, Hashable {
  /// Ordinary candidate source. Joins bare flashlight results ranked below
  /// locations within the same match tier and on an empty prompt.
  case standard = "default"
  /// Navigable locations surfaced in the default flashlight pool's top band
  /// and suitable for movement-history traversal. Apps, tabs, tmux windows,
  /// and third-party plugin destinations all use this shared source kind.
  case locations
}

/// How the flashlight pulls a live source (a manifest's `sources[].live`): one
/// that keeps no host catalog and answers `search` pulls directly.
public enum CandidateSourceLive: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
  /// Pulled on every change of the query text while explicitly scoped to it
  /// (`@<type>` or a bound `!bang`), so bare typing stays synchronous.
  case perQuery = "per_query"
  /// Pulled once on bare flashlight open (frozen into the initial snapshot)
  /// and once per explicit scope: the rows are the same for every query, and
  /// the flashlight filters them synchronously.
  case perScope = "per_scope"
}

/// A modified Return in the command line (Shift-Return or Option-Return).
/// Core sources, native plugins, and wire plugins receive the same variant and
/// may declare per-variant confirmation prompts, effects, or payloads on rows.
public enum CommandLineSubmitVariant: String, Codable, Hashable, Sendable, CaseIterable {
  case shift
  case option
}

/// Declarative icon specification for a Flashlight row or bang.
public enum CandidateIcon: Codable, Hashable, Sendable {
  case bundle(String, fallbackScheme: String? = nil)
  case bundles([String], fallbackScheme: String? = nil)
  case pid(pid_t, guiOnly: Bool = false)
  case file(String)
  case scheme(String)
  case terminal
  case hidden

  private enum CodingKeys: String, CodingKey {
    case kind
    case bundleID = "bundle_id"
    case bundleIDs = "bundle_ids"
    case fallbackScheme = "fallback_scheme"
    case pid
    case guiOnly = "gui_only"
    case path
    case scheme
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let tag = try c.decode(String.self, forKey: .kind)
    switch tag {
    case "bundle":
      let bundleID = try c.decode(String.self, forKey: .bundleID)
      let fallback = try c.decodeIfPresent(String.self, forKey: .fallbackScheme)
      self = .bundle(bundleID, fallbackScheme: fallback)
    case "bundles":
      let bundleIDs = try c.decode([String].self, forKey: .bundleIDs)
      let fallback = try c.decodeIfPresent(String.self, forKey: .fallbackScheme)
      self = .bundles(bundleIDs, fallbackScheme: fallback)
    case "pid":
      let pid = try c.decode(Int32.self, forKey: .pid)
      let guiOnly = try c.decodeIfPresent(Bool.self, forKey: .guiOnly) ?? false
      self = .pid(pid, guiOnly: guiOnly)
    case "file":
      let path = try c.decode(String.self, forKey: .path)
      self = .file(path)
    case "scheme":
      let scheme = try c.decode(String.self, forKey: .scheme)
      self = .scheme(scheme)
    case "terminal":
      self = .terminal
    case "hidden":
      self = .hidden
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .kind, in: c,
        debugDescription: "icon kind must be bundle, bundles, pid, file, scheme, terminal or hidden"
      )
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .bundle(let bundleID, let fallback):
      try c.encode("bundle", forKey: .kind)
      try c.encode(bundleID, forKey: .bundleID)
      try c.encodeIfPresent(fallback, forKey: .fallbackScheme)
    case .bundles(let bundleIDs, let fallback):
      try c.encode("bundles", forKey: .kind)
      try c.encode(bundleIDs, forKey: .bundleIDs)
      try c.encodeIfPresent(fallback, forKey: .fallbackScheme)
    case .pid(let pid, let guiOnly):
      try c.encode("pid", forKey: .kind)
      try c.encode(pid, forKey: .pid)
      if guiOnly { try c.encode(true, forKey: .guiOnly) }
    case .file(let path):
      try c.encode("file", forKey: .kind)
      try c.encode(path, forKey: .path)
    case .scheme(let scheme):
      try c.encode("scheme", forKey: .kind)
      try c.encode(scheme, forKey: .scheme)
    case .terminal:
      try c.encode("terminal", forKey: .kind)
    case .hidden:
      try c.encode("hidden", forKey: .kind)
    }
  }
}

/// Per-submit-variant override declared on a Flashlight row.
public struct CandidateVariant: Equatable, Sendable {
  public var confirm: String?
  public var effect: CandidateEffect?
  public var payload: String?

  public init(
    confirm: String? = nil,
    effect: CandidateEffect? = nil,
    payload: String? = nil
  ) {
    self.confirm = confirm
    self.effect = effect
    self.payload = payload
  }
}

/// Structured-query normalization/matching options declared on a source
/// descriptor so plugins and core sources share identical matching semantics.
public enum CandidateMatchingOption: String, Codable, Hashable, Sendable, CaseIterable {
  /// Preserve `@` inside alias and query tokens (e.g. email addresses).
  case preserveEmails = "preserve_emails"
  /// Compact phone/number punctuation (`+-()./`) into digit-only aliases and queries.
  case compactDigits = "compact_digits"
}

/// In-place keyboard actions a source may handle on its selected Flashlight row
/// without closing the surface (e.g. `⌘P` pin/unpin).
public enum CandidateRowAction: String, Codable, Hashable, Sendable, CaseIterable {
  case togglePin = "toggle_pin"
}

/// Outcome of an in-place row action handled by a `FlashSource`.
public enum CandidateRowActionResult: Equatable, Sendable {
  case unhandled
  case handled(followPayload: String? = nil, followSource: String? = nil)
  case alert(String)
}

/// Context forwarded uniformly to `FlashSource.resolveCandidate` for core
/// sources, native plugins, and wire plugins.
public struct CandidateResolutionRequest: Equatable, Sendable {
  public var confirmed: Bool
  public var variant: CommandLineSubmitVariant?
  public var targetPID: pid_t?

  public init(
    confirmed: Bool = false,
    variant: CommandLineSubmitVariant? = nil,
    targetPID: pid_t? = nil
  ) {
    self.confirmed = confirmed
    self.variant = variant
    self.targetPID = targetPID
  }
}

/// One flashlight source: its internal `name` (the label its rows carry, for
/// routing, ranking and bang bindings) and the one-word resource `type` users
/// filter by with `@<type>` (`tabs`, `history`, `emojis`). Every source of a
/// type yields rows of that type's shape; see the flash module's
/// `ResourceTypes` for the rules a type follows.
public struct CandidateSourceDescriptor: Codable, Hashable, Sendable {
  public var name: String
  /// The resource type. Empty only for a manifest that omitted it, which
  /// plugin validation rejects.
  public var type: String
  public var kind: CandidateSourceKind
  public var priority: FlashPriority
  /// Nil for a catalog the source keeps warm; else how its rows are pulled.
  public var live: CandidateSourceLive?
  /// Whether this source joins bare (unscoped) flashlight results. Defaults to
  /// `true` for warm and `per_scope` sources, `false` for `per_query` sources;
  /// scoped-only sources (like `@menus` or bang catalogs) explicitly set `false`.
  public var defaultPool: Bool
  /// When true, catalog and live items without an explicit `order` keep their
  /// emitted array index as `Candidate.sourceOrder`.
  public var preserveOrder: Bool
  /// Structured matching behaviors (`preserve_emails`, `compact_digits`).
  public var matching: Set<CandidateMatchingOption>
  /// Whether selecting rows from this source records frecency.
  public var frecency: Bool
  /// Fallback icon applied to rows from this source that do not specify one.
  public var defaultIcon: CandidateIcon?
  /// In-place row actions supported by this source (e.g. `toggle_pin`).
  public var rowActions: Set<CandidateRowAction>
  /// Optional relative JSON catalog file shipped beside `manifest.json` for
  /// declarative zero-process data packs (e.g. `emojis.json`).
  public var catalogFile: String?

  public init(
    name: String,
    type: String,
    kind: CandidateSourceKind = .standard,
    priority: FlashPriority = .normal,
    live: CandidateSourceLive? = nil,
    defaultPool: Bool? = nil,
    preserveOrder: Bool = false,
    matching: Set<CandidateMatchingOption> = [],
    frecency: Bool = true,
    defaultIcon: CandidateIcon? = nil,
    rowActions: Set<CandidateRowAction> = [],
    catalogFile: String? = nil
  ) {
    self.name = name
    self.type = type
    self.kind = kind
    self.priority = priority
    self.live = live
    self.defaultPool = defaultPool ?? (live != .perQuery)
    self.preserveOrder = preserveOrder
    self.matching = matching
    self.frecency = frecency
    self.defaultIcon = defaultIcon
    self.rowActions = rowActions
    self.catalogFile = catalogFile
  }

  public enum CodingKeys: String, CodingKey, CaseIterable {
    case name, type, kind, priority, live
    case defaultPool = "default_pool"
    case preserveOrder = "preserve_order"
    case matching, frecency
    case defaultIcon = "default_icon"
    case rowActions = "row_actions"
    case catalogFile = "catalog_file"
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.name = try c.decode(String.self, forKey: .name)
    // Decoded leniently so validation can name the source missing it.
    self.type = try c.decodeIfPresent(String.self, forKey: .type) ?? ""
    self.kind = try c.decodeIfPresent(CandidateSourceKind.self, forKey: .kind) ?? .standard
    self.priority = try c.decodeIfPresent(FlashPriority.self, forKey: .priority) ?? .normal
    // A key that is present names one of the two values: `null`, another
    // word or another type is a typo, never a pushed catalog.
    if c.contains(.live) {
      guard let raw = try? c.decode(String.self, forKey: .live),
        let live = CandidateSourceLive(rawValue: raw)
      else {
        let values = CandidateSourceLive.allCases.map { "\"\($0.rawValue)\"" }
          .joined(separator: " or ")
        throw DecodingError.dataCorruptedError(
          forKey: .live, in: c,
          debugDescription: "source \(name) live must be \(values) (or absent: a pushed catalog)")
      }
      self.live = live
    } else {
      self.live = nil
    }
    self.defaultPool =
      try c.decodeIfPresent(Bool.self, forKey: .defaultPool) ?? (self.live != .perQuery)
    self.preserveOrder = try c.decodeIfPresent(Bool.self, forKey: .preserveOrder) ?? false
    if let rawMatching = try c.decodeIfPresent([CandidateMatchingOption].self, forKey: .matching) {
      self.matching = Set(rawMatching)
    } else {
      self.matching = []
    }
    self.frecency = try c.decodeIfPresent(Bool.self, forKey: .frecency) ?? true
    self.defaultIcon = try c.decodeIfPresent(CandidateIcon.self, forKey: .defaultIcon)
    if let rawActions = try c.decodeIfPresent([CandidateRowAction].self, forKey: .rowActions) {
      self.rowActions = Set(rawActions)
    } else {
      self.rowActions = []
    }
    self.catalogFile = try c.decodeIfPresent(String.self, forKey: .catalogFile)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(name, forKey: .name)
    try c.encode(type, forKey: .type)
    if kind != .standard {
      try c.encode(kind, forKey: .kind)
    }
    if priority != .normal {
      try c.encode(priority, forKey: .priority)
    }
    try c.encodeIfPresent(live, forKey: .live)
    if defaultPool != (live != .perQuery) {
      try c.encode(defaultPool, forKey: .defaultPool)
    }
    if preserveOrder {
      try c.encode(true, forKey: .preserveOrder)
    }
    if !matching.isEmpty {
      try c.encode(matching.map(\.rawValue).sorted(), forKey: .matching)
    }
    if !frecency {
      try c.encode(false, forKey: .frecency)
    }
    try c.encodeIfPresent(defaultIcon, forKey: .defaultIcon)
    if !rowActions.isEmpty {
      try c.encode(rowActions.map(\.rawValue).sorted(), forKey: .rowActions)
    }
    try c.encodeIfPresent(catalogFile, forKey: .catalogFile)
  }
}

// @unchecked Sendable: All stored fields are value types or `URL` (Sendable).
// `Candidate` is built once on the source's queue and read from
// `CandidateFinder`'s ranking queue; consumers treat it as immutable for the
// lifetime of a flashlight query.
//
// Schema is intentionally small: a primary `title` (the highest-precedence
// ranking field), an openable `url`, a free-form `metadata` map, and an optional
// closed `effect` union validated and executed by the host only after explicit
// selection. The matcher indexes metadata at a low tier for fuzzy search.
public struct Candidate: @unchecked Sendable {
  public var title: String
  public var url: URL?
  public var metadata: [String: String]
  /// A host-owned, explicitly user-triggered effect. Plugins describe the
  /// effect; the resident validates and performs it when this row is selected.
  /// Merely evaluating or rendering a candidate never executes the effect.
  public var effect: CandidateEffect?
  /// The question the host asks before it acts on this row: its effect runs,
  /// or its source resolves it, only once the user answered yes. A plugin
  /// row declares it for a selection nothing undoes.
  public var confirm: String?
  // Derived ranking caches populated by `CandidateFinder.prepare`; not part of
  // the public per-candidate contract.
  public var displayTitle: String
  public var normalizedSearchText: String
  public var normalizedScoringFields: NormalizedScoringFields
  public var sortKey: String
  public var scoringMask: UInt64
  public var wordStartMask: UInt64
  /// `source` lowercased, for the precedence table's per-match lookups.
  public var loweredSource: String
  /// The frecency item key, or "" when the row has none; "" also while the
  /// row is unprepared (`sortKey` empty).
  public var frecencyKey: String
  /// The row's place in its source's own order, lowest first: the last
  /// ranking tie-break before the stable key, so a source that lists newest
  /// first (clipboard history) keeps that order among equal matches and for
  /// an empty query. `Int.max` for a source without an order of its own.
  public var sourceOrder: Int
  /// Explicit declarative icon for this row (or nil to infer from pid/bundle/url
  /// or fall back to its source descriptor's `defaultIcon`).
  public var icon: CandidateIcon?
  /// Per-submit-variant overrides (`Shift-Return` / `Option-Return`), usable
  /// identically by core sources, native plugins, and wire plugins.
  public var variants: [CommandLineSubmitVariant: CandidateVariant]

  public init(
    title: String,
    url: URL? = nil,
    metadata: [String: String] = [:],
    effect: CandidateEffect? = nil,
    confirm: String? = nil,
    displayTitle: String = "",
    normalizedSearchText: String = "",
    normalizedScoringFields: NormalizedScoringFields = NormalizedScoringFields(),
    sortKey: String = "",
    scoringMask: UInt64 = 0,
    wordStartMask: UInt64 = 0,
    loweredSource: String = "",
    frecencyKey: String = "",
    sourceOrder: Int = .max,
    icon: CandidateIcon? = nil,
    variants: [CommandLineSubmitVariant: CandidateVariant] = [:]
  ) {
    self.title = title
    self.url = url
    self.metadata = metadata
    self.effect = effect
    self.confirm = confirm
    self.displayTitle = displayTitle
    self.normalizedSearchText = normalizedSearchText
    self.normalizedScoringFields = normalizedScoringFields
    self.sortKey = sortKey
    self.scoringMask = scoringMask
    self.wordStartMask = wordStartMask
    self.loweredSource = loweredSource
    self.frecencyKey = frecencyKey
    self.sourceOrder = sourceOrder
    self.icon = icon
    self.variants = variants
  }

  /// Return this candidate with any matching `variants[variant]` confirmation,
  /// effect, or payload override applied.
  public func applying(variant: CommandLineSubmitVariant?) -> Candidate {
    guard let variant, let override = variants[variant] else { return self }
    var copy = self
    if let confirm = override.confirm { copy.confirm = confirm }
    if let effect = override.effect { copy.effect = effect }
    if let payload = override.payload { copy.metadata["payload"] = payload }
    return copy
  }
}

public enum CandidateEffect: Sendable, Equatable {
  /// Replace the system clipboard with `text`.
  case copyText(String)
  /// Type `text` into the focused app after selection. The host performs the
  /// insertion; the plugin never posts keystrokes.
  case insertText(String)
  /// Hand a URL to LaunchServices after selection.
  case openURL(String)
  /// Launch/activate the application with this bundle identifier after
  /// selection.
  case openApplication(String)
}

/// Byte slice and a–z0–9 presence bitmask for one pre-normalized field stored
/// inside `ScoringByteSlab`.
public struct ScoringFieldSpan: Sendable, Equatable {
  /// Byte offset into `ScoringByteSlab.bytes`, `-1` when the field is empty,
  /// or `-2` when non-empty and containing non-ASCII / CR bytes (requiring the
  /// `String` fallback path).
  public let offset: Int32
  /// Byte count when `offset >= 0`, else `0`.
  public let length: Int32
  /// a–z0–9 presence bitmask of the field (valid for both ASCII and non-ASCII).
  public let mask: UInt64

  public static let empty = ScoringFieldSpan(offset: -1, length: 0, mask: 0)

  @inlinable
  public static func nonASCII(mask: UInt64) -> ScoringFieldSpan {
    ScoringFieldSpan(offset: -2, length: 0, mask: mask)
  }

  @inlinable
  public var isEmpty: Bool { offset == -1 }

  @inlinable
  public var isASCII: Bool { offset >= 0 }

  public init(offset: Int32, length: Int32, mask: UInt64) {
    self.offset = offset
    self.length = length
    self.mask = mask
  }
}

/// Immutable per-candidate pre-folded ASCII UTF-8 byte buffer, per-field/entry
/// presence masks, and pre-split `secondary`/`source` tokens. Held behind one
/// reference inside `NormalizedScoringFields` so value copies of `Candidate`
/// stay cheap.
public final class ScoringByteSlab: Sendable {
  public let bytes: ContiguousArray<UInt8>
  public let title: ScoringFieldSpan
  public let secondary: ScoringFieldSpan
  public let source: ScoringFieldSpan
  public let sourceTitle: ScoringFieldSpan
  public let url: ScoringFieldSpan
  public let displayTitle: ScoringFieldSpan
  public let searchText: ScoringFieldSpan
  public let aliases: ContiguousArray<ScoringFieldSpan>
  public let keywords: ContiguousArray<ScoringFieldSpan>
  public let secondaryTokens: [String]
  public let sourceTokens: [String]
  /// True when `displayTitle == sourceTitle` (so scoring `displayTitle` at a
  /// lower base can never improve score or tier).
  public let displayTitleEqualsSourceTitle: Bool
  /// True when `url == secondary` (same base and tier, so `url` is redundant).
  public let urlEqualsSecondary: Bool

  public init(
    bytes: ContiguousArray<UInt8>,
    title: ScoringFieldSpan,
    secondary: ScoringFieldSpan,
    source: ScoringFieldSpan,
    sourceTitle: ScoringFieldSpan,
    url: ScoringFieldSpan,
    displayTitle: ScoringFieldSpan,
    searchText: ScoringFieldSpan,
    aliases: ContiguousArray<ScoringFieldSpan>,
    keywords: ContiguousArray<ScoringFieldSpan>,
    secondaryTokens: [String],
    sourceTokens: [String],
    displayTitleEqualsSourceTitle: Bool = false,
    urlEqualsSecondary: Bool = false
  ) {
    self.bytes = bytes
    self.title = title
    self.secondary = secondary
    self.source = source
    self.sourceTitle = sourceTitle
    self.url = url
    self.displayTitle = displayTitle
    self.searchText = searchText
    self.aliases = aliases
    self.keywords = keywords
    self.secondaryTokens = secondaryTokens
    self.sourceTokens = sourceTokens
    self.displayTitleEqualsSourceTitle = displayTitleEqualsSourceTitle
    self.urlEqualsSecondary = urlEqualsSecondary
  }
}

public struct NormalizedScoringFields: Sendable {
  public var title: String
  /// Pre-tokenized title words, each entry already normalized. Used by
  /// source-specific fast paths that need token-level typo checks
  /// without splitting the same title on every keystroke.
  public var titleTokens: [String]
  /// Secondary searchable text such as browser URLs or source-provided
  /// subtitles. Ranked below the primary title.
  public var secondary: String
  /// Canonical source label only, e.g. `tmux.windows` or `firefox.tabs`.
  /// Ranked above secondary/url fields so a source-name query surfaces
  /// that source's rows before unrelated fuzzy hits.
  public var source: String
  public var sourceTitle: String
  public var url: String
  public var displayTitle: String
  /// Pre-tokenized alias phrases, each entry already normalized. Underscore
  /// shortcodes stay intact (`red_heart` → `"red heart"`) so a single word
  /// like `heart` hits `❤️`'s literal `"heart"` at `.exact` rather than tying
  /// with every `*_heart` compound.
  public var aliases: [String]
  /// Deduplicated individual words across `aliases`, for order-free multi-word
  /// queries (`tokensCover`) and short-query word-start gating.
  public var aliasWords: [String]
  /// Normalized semantic keywords/phrases (synonyms, emotions, concepts).
  /// Scored on `.keyword` — below title/alias name hits and above mid-word
  /// `.contains` substrings — so rich semantic tags broaden recall without
  /// outranking rows named by the query.
  public var keywords: [String]
  /// Deduplicated individual words across `keywords`, for multi-word semantic
  /// queries (`sad cat` → `😿`) and short-query word-start gating.
  public var keywordWords: [String]
  /// Per-field a–z0–9 presence bitmasks computed once at prepare time so
  /// per-keystroke scoring skips non-matching fields in one bit-test.
  public var titleMask: UInt64
  public var aliasMask: UInt64
  public var keywordMask: UInt64
  public var urlMask: UInt64
  public var secondaryMask: UInt64
  public var sourceMask: UInt64
  public var sourceTitleMask: UInt64
  public var displayTitleMask: UInt64
  public var searchTextMask: UInt64
  /// Whether the command bar's emoji font can draw this candidate's glyph.
  /// Computed once at prepare time instead of re-checking on main per session.
  public var emojiRenderable: Bool
  /// Whether `candidate.kind == CandidateFinder.bangKind`, cached at prepare.
  public var isBang: Bool
  /// Precomputed sort/ranking metadata cached at prepare so `sortedMatches`
  /// avoids repeated `metadata` dictionary lookups per candidate.
  public var isAlive: Bool
  public var isLocation: Bool
  public var isApp: Bool
  public var hasDigitAliases: Bool
  public var priority: FlashPriority
  /// Pre-folded ASCII UTF-8 bytes, per-entry spans/masks, and pre-split
  /// `secondary`/`source` tokens. Nil only for unprepared/hand-built values.
  public var slab: ScoringByteSlab?

  public var secondaryTokens: [String] { slab?.secondaryTokens ?? [] }
  public var sourceTokens: [String] { slab?.sourceTokens ?? [] }

  public init(
    title: String = "",
    titleTokens: [String] = [],
    secondary: String = "",
    source: String = "",
    sourceTitle: String = "",
    url: String = "",
    displayTitle: String = "",
    aliases: [String] = [],
    aliasWords: [String] = [],
    keywords: [String] = [],
    keywordWords: [String] = [],
    titleMask: UInt64 = 0,
    aliasMask: UInt64 = 0,
    keywordMask: UInt64 = 0,
    urlMask: UInt64 = 0,
    secondaryMask: UInt64 = 0,
    sourceMask: UInt64 = 0,
    sourceTitleMask: UInt64 = 0,
    displayTitleMask: UInt64 = 0,
    searchTextMask: UInt64 = 0,
    emojiRenderable: Bool = true,
    isBang: Bool = false,
    isAlive: Bool = false,
    isLocation: Bool = false,
    isApp: Bool = false,
    hasDigitAliases: Bool = false,
    priority: FlashPriority = .normal,
    slab: ScoringByteSlab? = nil
  ) {
    self.title = title
    self.titleTokens = titleTokens
    self.secondary = secondary
    self.source = source
    self.sourceTitle = sourceTitle
    self.url = url
    self.displayTitle = displayTitle
    self.aliases = aliases
    self.aliasWords = aliasWords
    self.keywords = keywords
    self.keywordWords = keywordWords
    self.titleMask = titleMask
    self.aliasMask = aliasMask
    self.keywordMask = keywordMask
    self.urlMask = urlMask
    self.secondaryMask = secondaryMask
    self.sourceMask = sourceMask
    self.sourceTitleMask = sourceTitleMask
    self.displayTitleMask = displayTitleMask
    self.searchTextMask = searchTextMask
    self.emojiRenderable = emojiRenderable
    self.isBang = isBang
    self.isAlive = isAlive
    self.isLocation = isLocation
    self.isApp = isApp
    self.hasDigitAliases = hasDigitAliases
    self.priority = priority
    self.slab = slab
  }
}

public struct FlashSourceEnvironment {
  public let runningApplications: [NSRunningApplication]

  public init(runningApplications: [NSRunningApplication]) {
    self.runningApplications = runningApplications
  }
}

public struct CandidateResolution: Sendable {
  public let targetPID: pid_t?
  public let didResolve: Bool
  public let navigationURL: URL?
  /// Optional short status confirmation returned by the source (e.g. a
  /// terminated process summary from `!pkill`).
  public let message: String?
  /// Why the source could not resolve a row it owns, in its own words; nil
  /// for a row that resolved, and for one it does not own.
  public let failureReason: String?

  public init(
    targetPID: pid_t?, didResolve: Bool, navigationURL: URL? = nil, message: String? = nil,
    failureReason: String? = nil
  ) {
    self.targetPID = targetPID
    self.didResolve = didResolve
    self.navigationURL = navigationURL
    self.message = message
    self.failureReason = failureReason
  }

  public static let unresolved = CandidateResolution(targetPID: nil, didResolve: false)
  /// The row is the source's and acting on it failed, for this reason.
  public static func failed(reason: String) -> CandidateResolution {
    CandidateResolution(targetPID: nil, didResolve: false, failureReason: reason)
  }
  public static func resolved(
    pid: pid_t?, navigationURL: URL? = nil, message: String? = nil
  ) -> CandidateResolution {
    CandidateResolution(
      targetPID: pid, didResolve: true, navigationURL: navigationURL, message: message)
  }
}

/// A command Flash asks the focused app to perform, dispatched through
/// ``FlashSource`` to the sources that declare it and otherwise to the app's
/// plugin-declared binding. The words are exactly what a mapping writes after
/// `flash <topic> <action>`: value arguments `--key=value`, bool flags
/// `--flag`, nothing else. `app reload --force` is the `app reload` command
/// with its flag in `arguments`; only its binding key keeps the flag.
public struct SourceCommand: Hashable, Sendable, CustomStringConvertible {
  public let name: CommandName
  /// The words after the two command words, as a mapping writes them:
  /// `["--index=3"]`, `["--force"]`, `[]`.
  public let arguments: [String]
  /// Whether the user already answered a destructive confirmation prompt for
  /// this command. Carried through to the owning plugin's `perform` frame.
  public var confirmed: Bool

  public init(name: CommandName, arguments: [String] = [], confirmed: Bool = false) {
    self.name = name
    self.arguments = arguments
    self.confirmed = confirmed
  }

  /// The value of `--<key>=<value>` among the arguments (`"--index=3"` →
  /// `"3"`), or nil.
  public func argument(_ key: String) -> String? {
    let prefix = "--\(key)="
    for word in arguments where word.hasPrefix(prefix) {
      return String(word.dropFirst(prefix.count))
    }
    return nil
  }

  /// Whether the bare flag `--<key>` is among the arguments.
  public func flag(_ key: String) -> Bool {
    arguments.contains("--\(key)")
  }

  /// The bare flags among the arguments, sorted, without their dashes.
  public var flags: [String] {
    arguments.compactMap { word in
      guard word.hasPrefix("--"), !word.contains("=") else { return nil }
      return String(word.dropFirst(2))
    }.sorted()
  }

  /// The key a manifest `bindings` entry uses for this command: the name plus
  /// its bool flags, value arguments dropped (`"tab select"`,
  /// `"app reload --force"`).
  public var bindingKey: String {
    ([name.description] + flags.map { "--\($0)" }).joined(separator: " ")
  }

  /// The command line: `tab select --index=3`.
  public var description: String {
    ([name.description] + arguments).joined(separator: " ")
  }
}

public struct SourceCommandResult: Sendable {
  public enum Disposition: Sendable {
    /// The source performed the command.
    case performed
    /// The source owns this command for the context but could not complete
    /// it (command error, plugin crash, RPC timeout). Callers must not run
    /// a generic keystroke fallback after this — if the claim was a
    /// timeout the real command may still land, and the synthesized key
    /// would double-fire (e.g. tmux `new-window` *and* ⌘N).
    case failed
    /// No source claim: the next source in the chain (or the caller's
    /// keystroke fallback) may run.
    case unhandled
  }

  public let targetPID: pid_t?
  public let disposition: Disposition
  public let navigationURL: URL?
  /// Why a claimed command failed, as the source reported it (content-free).
  public let failureReason: String?
  /// The source that performed or failed the command, set by the registry.
  public private(set) var source: String?

  public init(
    targetPID: pid_t?, disposition: Disposition, navigationURL: URL? = nil,
    failureReason: String? = nil
  ) {
    self.targetPID = targetPID
    self.disposition = disposition
    self.navigationURL = navigationURL
    self.failureReason = failureReason
  }

  /// This result, attributed to the source that produced it.
  public func attributed(to source: String) -> SourceCommandResult {
    var result = self
    result.source = source
    return result
  }

  public static let unhandled = SourceCommandResult(targetPID: nil, disposition: .unhandled)
  public static func failed(reason: String?) -> SourceCommandResult {
    SourceCommandResult(targetPID: nil, disposition: .failed, failureReason: reason)
  }
  public static func performed(pid: pid_t?, navigationURL: URL? = nil) -> SourceCommandResult {
    SourceCommandResult(targetPID: pid, disposition: .performed, navigationURL: navigationURL)
  }
}

public protocol FlashSource: AnyObject {
  var identifier: String { get }
  var displayName: String { get }
  var priority: Int { get }
  /// Contextual priority for focused-window chains. Defaults to ``priority``;
  /// sources with active-window selectors can add selector specificity here.
  func priority(in context: AppContext) -> Int
  /// Capabilities this source contributes. A source can expose hints,
  /// flashlight items, document URL resolution, app activation, or any
  /// combination of those without separate registration paths.
  var capabilities: FlashSourceCapabilities { get }
  /// The core commands this source performs in a context it owns (`tab
  /// select` for the Accessibility tab strip, a plugin's core `commands[]`
  /// entries). The registry's chain asks only the sources declaring the
  /// command. Default: none.
  var commands: Set<CommandName> { get }
  /// Cheap process-level activation gate. The registry instantiates and
  /// refreshes non-`always` sources only while this matches the current
  /// running application snapshot.
  var activationPolicy: FlashSourceActivationPolicy { get }
  /// How AppMonitor is allowed to prepare this source's jump targets.
  var readinessPolicy: FlashSourceReadinessPolicy { get }
  /// When true, this source's jump targets depend on state that isn't
  /// observable via `AXObserver` notifications, so caching them would
  /// silently serve stale hints. Activation skips prepared-model lookup
  /// and writes for any focused-app context where a volatile provider
  /// applies. Default: false.
  ///
  /// Set this on providers that read external state — e.g.,
  /// `TmuxSource` shells out to `tmux capture-pane`, whose content
  /// changes from terminal output and async tmux activity that the
  /// host terminal doesn't expose to AX at all.
  var resultsAreVolatile: Bool { get }
  /// When true, an empty discovery result means "this provider does not own
  /// the focused context" and the next lower-priority hint provider may run.
  /// Keep this false for authoritative providers where an empty result really
  /// means that `f` should stay silent.
  var fallsBackOnEmptyDiscovery: Bool { get }
  /// The flashlight sources this provider owns: each one's internal name
  /// (matched against `Candidate.source` for ranking and bang bindings), its
  /// resource type (what `@<type>` filters by), and its `kind`, the semantic
  /// category the host ranks by without hardcoding plugin ids or browsers.
  var candidateSourceDescriptors: [CandidateSourceDescriptor] { get }
  /// URL schemes this source can restore for movement history. Schemes are
  /// case-insensitive and should be short stable identifiers such as `tmux`.
  var navigationSchemes: Set<String> { get }
  func supports(_ context: AppContext) -> Bool
  /// Return a complete deterministic target set for the current UI state.
  /// Providers must not deadline-truncate results; a slow complete walk is
  /// preferable to serving a partial, activation-dependent hint set.
  func discover(in context: AppContext) throws -> [JumpTarget]
  /// Return complete, deterministic flashlight/search items for this source's
  /// current enabled environment. The command bar freezes this synchronous
  /// snapshot when `:flashlight` opens; keep it warm in memory and
  /// never rely on a visible session to fetch candidates later.
  func candidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) -> [Candidate]
  /// Pull this source's complete warm snapshot. The command bar may call this
  /// only while its initial candidate barrier is hidden, then reveals one
  /// frozen aggregate. It must never merge a reply into an already-displayed
  /// list. Implementations perform no I/O on this path. A source may await an
  /// already-running startup prewarm, but this call must never initiate one.
  func snapshotCandidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    completion: @escaping ([Candidate]) -> Void
  )
  /// Synchronous in-memory candidates already available on the main thread
  /// without IPC, disk I/O, or timers. Used to paint bare flashlight
  /// suggestions immediately on the first frame while slower async sources
  /// settle. Returning `nil` means this source only answers asynchronously.
  func immediateCandidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) -> [Candidate]?
  /// Whether this source answers `liveCandidates` pulls instead of keeping a
  /// warm host catalog: catalogs that cannot be kept warm, such as file search,
  /// and a plugin's sources declared `live`. `per_scope` live sources join
  /// bare flashlight's initial one-publish snapshot on open (frozen so typing
  /// stays synchronous); `per_query` live sources run only when explicitly
  /// scoped (`@<type>` or a bound `!bang`).
  var servesLiveCandidates: Bool { get }
  /// Whether `liveCandidates` reads its `text`. A source that answers every
  /// query with the same in-memory rows returns false: the flashlight then
  /// pulls it once per scope (or bare session) rather than on every keystroke,
  /// so its rows stay on screen, and the ranker's caches stay warm, while the
  /// user types. Default: true.
  var liveCandidatesDependOnText: Bool { get }
  /// Fetch candidates for one flashlight query against this source. The source
  /// bounds its own work; the aggregator drops replies to superseded queries.
  /// Implementations complete on the main queue.
  func liveCandidates(
    matching text: String,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    completion: @escaping ([Candidate]) -> Void
  )
  /// Fetch live candidates, saying whether the query explicitly named this
  /// source (`@<type>` or a bound `!bang`) or is pulling it for bare
  /// flashlight. Permission-gated sources check access silently and never
  /// prompt macOS when `explicitlyScoped` is false.
  func liveCandidates(
    matching text: String,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    explicitlyScoped: Bool,
    completion: @escaping ([Candidate]) -> Void
  )
  /// Resolve a previously returned candidate. The completion must be
  /// called on the main queue.
  func resolveCandidate(
    _ candidate: Candidate,
    in environment: FlashSourceEnvironment,
    completion: @escaping (CandidateResolution) -> Void
  )
  /// Resolve a candidate, saying whether the user answered its `confirm`
  /// first. Default: the plain resolve, for a source that reads no consent.
  func resolveCandidate(
    _ candidate: Candidate,
    in environment: FlashSourceEnvironment,
    confirmed: Bool,
    completion: @escaping (CandidateResolution) -> Void
  )
  /// Whether this source owns a catch-all (`!*`) bang catalog.
  var answersEveryBang: Bool { get }
  /// Whether `immediateCandidates(in:scope:)` is already authoritative for the
  /// current snapshot so open-time fan-in can use it directly without pulling
  /// the same source a second time asynchronously.
  var immediateCandidatesAreAuthoritative: Bool { get }
  /// Fetch live candidates, optionally restricted to specific declared source
  /// names within this provider so multi-source providers never over-pull
  /// unrelated sources.
  func liveCandidates(
    matching text: String,
    sources sourceNames: [String]?,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    explicitlyScoped: Bool,
    completion: @escaping ([Candidate]) -> Void
  )
  /// Speculatively warm this source (or specific declared sub-sources) in the
  /// background ahead of an explicit scope or bang confirmation. Must never
  /// prompt macOS permissions or block the main thread.
  func prewarm(
    sources sourceNames: [String]?,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  )
  /// Resolve a candidate with full confirmation, submit variant, and target
  /// process context. Uniform across core sources, native plugins, and wire plugins.
  func resolveCandidate(
    _ candidate: Candidate,
    request: CandidateResolutionRequest,
    in environment: FlashSourceEnvironment,
    completion: @escaping (CandidateResolution) -> Void
  )
  /// Handle an in-place row action (e.g. `⌘P` pin toggle) while keeping
  /// Flashlight open.
  func performRowAction(
    _ action: CandidateRowAction,
    on candidate: Candidate,
    in environment: FlashSourceEnvironment
  ) -> CandidateRowActionResult
  /// Resolve a candidate representing the running process `pid`, when this
  /// source models applications or process-backed locations.
  func candidate(
    forProcessID pid: pid_t,
    in environment: FlashSourceEnvironment
  ) -> Candidate?
  /// Resolve a user-provided target, such as `app open --name=`.
  func candidate(
    matching target: String,
    in environment: FlashSourceEnvironment
  ) -> Candidate?
  /// Resolve a document URL for the supplied focused context.
  func documentURL(in context: AppContext) -> String?
  /// Perform a core command (tab navigation, a scroll edge, a reorder, …)
  /// against the focused app. The registry's chain walk asks only the
  /// sources whose ``commands`` declare the command's name. A source that
  /// does not own the command in this context returns
  /// ``SourceCommandResult/unhandled`` so the next source (or the host's
  /// binding fallback) can run.
  func perform(
    _ command: SourceCommand,
    in context: AppContext,
    environment: FlashSourceEnvironment,
    completion: @escaping (SourceCommandResult) -> Void
  )
  /// Restore a movement-history route whose scheme this source registered.
  func restoreNavigation(
    to url: URL,
    environment: FlashSourceEnvironment,
    completion: @escaping (SourceCommandResult) -> Void
  )
}

extension FlashSource {
  public var displayName: String { identifier }
  public func priority(in context: AppContext) -> Int { priority }
  public var capabilities: FlashSourceCapabilities { [.jumpTargets] }
  public var commands: Set<CommandName> { [] }
  public var activationPolicy: FlashSourceActivationPolicy { .always }
  public var readinessPolicy: FlashSourceReadinessPolicy { .activationOnly }
  public var resultsAreVolatile: Bool { readinessPolicy == .volatile }
  public var fallsBackOnEmptyDiscovery: Bool { false }
  public var candidateSourceDescriptors: [CandidateSourceDescriptor] { [] }
  public var navigationSchemes: Set<String> { [] }
  public func candidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) -> [Candidate] {
    []
  }
  public func snapshotCandidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    completion: @escaping ([Candidate]) -> Void
  ) {
    completion(candidates(in: environment, scope: scope))
  }
  public func immediateCandidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) -> [Candidate]? {
    nil
  }
  public var servesLiveCandidates: Bool { false }
  public var liveCandidatesDependOnText: Bool { true }
  public func liveCandidates(
    matching text: String,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    completion: @escaping ([Candidate]) -> Void
  ) {
    MainQueueCompletion(completion).deliver { [] }
  }
  public func liveCandidates(
    matching text: String,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    explicitlyScoped: Bool,
    completion: @escaping ([Candidate]) -> Void
  ) {
    _ = explicitlyScoped
    liveCandidates(matching: text, in: environment, scope: scope, completion: completion)
  }
  public func resolveCandidate(
    _ candidate: Candidate,
    in environment: FlashSourceEnvironment,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    MainQueueCompletion(completion).deliver { .unresolved }
  }
  public func resolveCandidate(
    _ candidate: Candidate,
    in environment: FlashSourceEnvironment,
    confirmed: Bool,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    resolveCandidate(candidate, in: environment, completion: completion)
  }
  public var answersEveryBang: Bool { false }
  public var immediateCandidatesAreAuthoritative: Bool { false }
  public func liveCandidates(
    matching text: String,
    sources sourceNames: [String]?,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    explicitlyScoped: Bool,
    completion: @escaping ([Candidate]) -> Void
  ) {
    _ = sourceNames
    liveCandidates(
      matching: text, in: environment, scope: scope, explicitlyScoped: explicitlyScoped,
      completion: completion)
  }
  public func prewarm(
    sources sourceNames: [String]?,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) {
    _ = (sourceNames, environment, scope)
  }
  public func resolveCandidate(
    _ candidate: Candidate,
    request: CandidateResolutionRequest,
    in environment: FlashSourceEnvironment,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    resolveCandidate(
      candidate, in: environment, confirmed: request.confirmed, completion: completion)
  }
  public func performRowAction(
    _ action: CandidateRowAction,
    on candidate: Candidate,
    in environment: FlashSourceEnvironment
  ) -> CandidateRowActionResult {
    _ = (action, candidate, environment)
    return .unhandled
  }
  public func candidate(
    forProcessID pid: pid_t,
    in environment: FlashSourceEnvironment
  ) -> Candidate? {
    _ = (pid, environment)
    return nil
  }
  public func candidate(
    matching target: String,
    in environment: FlashSourceEnvironment
  ) -> Candidate? {
    nil
  }
  public func documentURL(in context: AppContext) -> String? { nil }
  public func perform(
    _ command: SourceCommand,
    in context: AppContext,
    environment: FlashSourceEnvironment,
    completion: @escaping (SourceCommandResult) -> Void
  ) {
    MainQueueCompletion(completion).deliver { .unhandled }
  }
  public func restoreNavigation(
    to url: URL,
    environment: FlashSourceEnvironment,
    completion: @escaping (SourceCommandResult) -> Void
  ) {
    MainQueueCompletion(completion).deliver { .unhandled }
  }
}

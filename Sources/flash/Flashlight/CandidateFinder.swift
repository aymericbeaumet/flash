import FlashCore
import Foundation

struct CandidateMatch {
  var candidate: Candidate
  var score: Int
  /// How the query hit the candidate's own name. Compared before every other
  /// signal in `CandidateFinder.sortedMatches`, so an exact tab title beats a
  /// partial app match whatever their sources weigh.
  var tier: CandidateFinder.MatchTier = .none
}

struct CommandLineCompletionMatch {
  var completion: NormalModeDispatcher.CommandLineCompletion
  var score: Int
}

/// The highlighted command-line completion row and why: the row the resolver
/// picked for the typed words (`implied`, shown but not what Return runs),
/// the row the user moved or tabbed to (`chosen`, which Return runs), or none
/// (an ambiguous or unknown word, the empty prompt).
enum CommandLineCompletionSelection: Equatable {
  case none
  case implied(Int)
  case chosen(Int)

  var index: Int? {
    switch self {
    case .none: return nil
    case .implied(let index), .chosen(let index): return index
    }
  }

  var isChosen: Bool {
    if case .chosen = self { return true }
    return false
  }

  /// `delta` rows on over `count` rows: from no row the first move down lands
  /// on the first one, and the selection stays within the list.
  func moved(by delta: Int, count: Int) -> Self {
    guard count > 0 else { return .none }
    return .chosen(min(max((index ?? -1) + delta, 0), count - 1))
  }

  /// Tab inserts the highlighted row, or the first one when none is.
  func tabbed(count: Int) -> Self {
    guard count > 0 else { return .none }
    return .chosen(min(index ?? 0, count - 1))
  }

  /// Whether up from here leaves the list for history: at the top row, or
  /// with none highlighted.
  func entersHistory(movingBy delta: Int) -> Bool {
    NormalModeDispatcher.commandLineListTopEntersHistory(delta: delta, selectedIndex: index ?? 0)
  }
}

enum CandidateFinder {
  /// Coarse match quality against the candidate's own name (title and
  /// aliases) or its source label. Strictly ordered ahead of source
  /// precedence and score: a row whose name is what the user typed is the
  /// deliberate hit, whichever category it belongs to.
  enum MatchTier: Int, Comparable, Sendable {
    /// Matched only through secondary text (URL, subtitle, display label) or
    /// the typo-tolerant fuzzy ladder; also the empty query.
    case none = 0
    /// The query appears inside the name, not at a word start.
    case contains
    /// Matched a semantic keyword (exact, prefix, word-prefix, or multi-word
    /// cover using keywords). Ranked strictly below name/alias matches and
    /// strictly above mid-word `.contains` substrings.
    case keyword
    /// The query starts a word inside the name, or every query word starts a
    /// word of the name/aliases (any order).
    case word
    /// The name, or an alias, starts with the query.
    case prefix
    /// The name or an alias equals the query, or the query names the source
    /// (`tmux` for `tmux.windows`).
    case exact

    static func < (lhs: MatchTier, rhs: MatchTier) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  static func displayTitle(source: String, name: String) -> String {
    "[\(source)] \(name)"
  }

  /// An evaluator's answer, stamped by the host when it decodes one.
  static let answerKind = CandidateKind.plugin("query_answer")
  /// Synthetic flashlight rows for registered plugin bangs (`!<token>`);
  /// selecting one dispatches the bang instead of resolving a candidate.
  static let bangKind = CandidateKind.plugin("bang")
  /// Synthetic flashlight rows for `@<type>` completion. Selecting one
  /// rewrites the buffer with the `@type ` token; it never "opens" anything
  /// on its own.
  static let sourceKind = CandidateKind.plugin("source")

  /// Inserted text of one character (an emoji, a symbol) is typed as a key
  /// event, which leaves the clipboard alone; anything longer is pasted.
  static func insertionTypesDirectly(_ text: String) -> Bool {
    text.count == 1
  }

  /// The line an insert-first row writes. A row is scoped by the resource
  /// type its source feeds, the word `@` filters by; `types` maps lowered
  /// source names to it (`SourceRegistry.resourceTypesBySource`). A source's
  /// own name is no scope, so a row of no known type writes its title alone.
  static func commandInsertionText(_ candidate: Candidate, types: [String: String] = [:])
    -> String
  {
    if candidate.kind == bangKind, let token = candidate.sourcePayload, !token.isEmpty {
      return "!\(token) "
    }
    if candidate.kind == sourceKind, let source = candidate.sourcePayload, !source.isEmpty {
      return "@\(source) "
    }
    let name = candidate.title.trimmed
    let type =
      candidate.kind == .app
      ? "apps"
      : types[candidate.source.trimmed.lowercased()] ?? ""
    if !type.isEmpty, !name.isEmpty {
      return "@\(type) \(name) "
    }
    if !name.isEmpty {
      return "\(name) "
    }
    return candidate.displayTitle.trimmed
  }

  static func selectionFinishes(
    _ candidate: Candidate,
    query: String,
    normalize: (String) -> String = NormalModeDispatcher.normalizedSearchText
  ) -> Bool {
    if candidate.kind == sourceKind { return false }
    if isFinalDestination(candidate) { return true }
    if candidate.finishesCommand { return true }
    let parsed = NormalModeDispatcher.candidateFinderQuery(query)
    let normalizedQuery = normalize(parsed.text.trimmed)
    guard !normalizedQuery.isEmpty else { return false }
    return normalizedQuery == normalize(candidate.title)
  }

  static func selectionSubmits(
    _ candidate: Candidate,
    query: String,
    submit: Bool,
    allowFinisher: Bool = true,
    submitFinalDestinations: Bool = false
  ) -> Bool {
    submit
      || (submitFinalDestinations && isFinalDestination(candidate))
      || (allowFinisher && selectionFinishes(candidate, query: query))
  }

  static func isFinalDestination(_ candidate: Candidate) -> Bool {
    candidate.isLocation || candidate.effect != nil
  }

  static func isDefaultFlashlightCandidate(
    _ candidate: Candidate,
    precedence: PrecedenceTable = .default
  ) -> Bool {
    precedence.isDefaultFlashlightSource(candidate)
  }

  /// The half-open slice of `count` matches a display surface shows: at most
  /// `windowSize` rows, following the selection (kept centred once it scrolls
  /// past the middle) and clamped at both ends. Shared by the flashlight
  /// finder and the `:` completion list so arrow keys scroll both the same
  /// way.
  static func displayWindow(count: Int, selectedIndex: Int, windowSize: Int) -> Range<Int> {
    guard count > 0, windowSize > 0 else { return 0..<0 }
    let maxStart = max(0, count - windowSize)
    let start = min(max(0, selectedIndex - windowSize / 2), maxStart)
    let end = min(count, start + windowSize)
    return start..<end
  }

  static func displayTitle(_ candidate: Candidate) -> String {
    // An answer and a `menu choose` row are the line as given, nothing more.
    if candidate.kind == answerKind || candidate.kind == MenuChoice.kind {
      return candidate.title
    }
    if candidate.kind == bangKind {
      return bangDisplayTitle(candidate)
    }
    if candidate.kind == sourceKind {
      return displayTitle(source: candidate.source, name: candidate.title)
    }
    if isPluginLocation(candidate) {
      return locationDisplayTitle(candidate)
    }
    return displayTitle(source: candidate.source, name: candidate.title)
  }

  /// `[bang] !token (description)` — the description rides in `subtitle`
  /// and is purely cosmetic; the dispatchable token lives in
  /// `sourcePayload`.
  private static func bangDisplayTitle(_ candidate: Candidate) -> String {
    let description = candidate.subtitle.trimmed
    let name = description.isEmpty ? candidate.title : "\(candidate.title) (\(description))"
    return displayTitle(source: candidate.source, name: name)
  }

  /// Parse a flashlight query of the form `<...>!<token>[<...>]`. The
  /// first `!` anywhere in the (trimmed) query is the bang; the token
  /// is everything after that `!` up to the next whitespace OR the next
  /// `!`. Pre-bang text and post-token text both join the remainder so
  /// the dispatcher sees them as one query — the bang applies to the
  /// whole input regardless of where the user typed it.
  ///
  /// Returns nil when:
  ///   * the query has no `!`, OR
  ///   * the first character after the first `!` is whitespace or
  ///     another `!` (a bare `!`, `! foo`, `!!foo` — empty token).
  ///
  /// Examples:
  ///   `!cla rust` → ("cla", "rust")
  ///   `foo !bar baz` → ("bar", "foo baz")   — bang anywhere
  ///   `!cla foo bar` → ("cla", "foo bar")
  ///   `!cla!u` → ("cla", "!u")              — second `!` literal
  ///   `!cla !test query` → ("cla", "!test query")
  ///   `!cla\tfoo` → ("cla", "foo")
  ///   `!` → nil
  ///   `! foo` → nil
  ///   `!!foo` → nil
  static func parseBang(_ query: String) -> (token: String, remainder: String)? {
    let trimmed = query.trimmingCharacters(in: .whitespaces)
    guard let bangIndex = trimmed.firstIndex(of: "!") else { return nil }
    let afterBang = trimmed.index(after: bangIndex)
    guard afterBang < trimmed.endIndex else { return nil }
    var tokenEnd = afterBang
    while tokenEnd < trimmed.endIndex {
      let ch = trimmed[tokenEnd]
      if ch.isWhitespace || ch == "!" { break }
      tokenEnd = trimmed.index(after: tokenEnd)
    }
    let token = String(trimmed[afterBang..<tokenEnd])
    guard !token.isEmpty else { return nil }
    // Stitch the remainder from the parts around the bang:
    //   pre-bang text + post-token text, each trimmed, joined by a
    //   single space. A `!` immediately after the token is preserved
    //   (so `!cla!u` keeps `!u` as literal text in the remainder).
    let preBang = String(trimmed[..<bangIndex]).trimmingCharacters(in: .whitespaces)
    let postStart: String.Index
    if tokenEnd < trimmed.endIndex, trimmed[tokenEnd].isWhitespace {
      postStart = trimmed.index(after: tokenEnd)
    } else {
      postStart = tokenEnd
    }
    let postToken = String(trimmed[postStart...]).trimmingCharacters(in: .whitespaces)
    let parts = [preBang, postToken].filter { !$0.isEmpty }
    return (token, parts.joined(separator: " "))
  }

  /// Like `parseBang`, plus a `confirmed` flag set when the user typed
  /// (or tab-completed) a whitespace right after the bang token. Once
  /// confirmed, the flashlight should stop offering candidates — the
  /// query semantically belongs to the chosen bang — and the UI should
  /// underline `!<token>` to acknowledge the lock-in.
  ///
  /// Detection works against the raw (un-trimmed) query because the
  /// trailing space is the signal we care about — `parseBang`'s trim
  /// erases it.
  static func parseBangState(_ query: String)
    -> (token: String, remainder: String, confirmed: Bool, bangRange: Range<String.Index>)?
  {
    guard let parsed = parseBang(query) else { return nil }
    guard let bangIndex = query.firstIndex(of: "!") else { return nil }
    var tokenEnd = query.index(after: bangIndex)
    while tokenEnd < query.endIndex {
      let ch = query[tokenEnd]
      if ch.isWhitespace || ch == "!" { break }
      tokenEnd = query.index(after: tokenEnd)
    }
    let confirmed = tokenEnd < query.endIndex && query[tokenEnd].isWhitespace
    return (parsed.token, parsed.remainder, confirmed, bangIndex..<tokenEnd)
  }

  /// A confirmed `!token ` whose bang lists candidates (`!f report`,
  /// `!clip `, as `scope` answers for the token): the scope it narrows the
  /// flashlight to, and the rest of the query. Read from the raw query, whose
  /// trailing space confirms the bang.
  static func boundBangScope(
    _ query: String, scope: (String) -> SourceScope?
  ) -> (scope: SourceScope, remainder: String)? {
    guard let bang = parseBangState(query), bang.confirmed, let bound = scope(bang.token)
    else { return nil }
    return (bound, bang.remainder)
  }

  /// Detect "in-progress `@<source>` completion": the last `@` in the
  /// query is not yet followed by whitespace, so the user is still
  /// typing the source token and wants completion suggestions. The
  /// caller swaps the candidate pool for a list of known sources. A
  /// confirmed `@type ` (trailing whitespace already present) is
  /// the normal source-filter case and falls through this check —
  /// the existing filter parser applies it to the data candidates.
  static func parseAtSourceCompletion(_ query: String)
    -> (token: String, atRange: Range<String.Index>)?
  {
    guard let atIndex = query.lastIndex(of: "@") else { return nil }
    // A `@<type>` token starts a word; an `@` inside an email address
    // (`ada@example.com`) is plain search text, not a source completion.
    if atIndex > query.startIndex, !query[query.index(before: atIndex)].isWhitespace {
      return nil
    }
    var tokenEnd = query.index(after: atIndex)
    while tokenEnd < query.endIndex,
      !query[tokenEnd].isWhitespace, query[tokenEnd] != "@", query[tokenEnd] != "!"
    {
      tokenEnd = query.index(after: tokenEnd)
    }
    // Already confirmed (whitespace or another sigil follows) — not a
    // completion state.
    if tokenEnd < query.endIndex { return nil }
    let token = String(query[query.index(after: atIndex)..<tokenEnd])
    return (token, atIndex..<tokenEnd)
  }

  static func sourceCompletionState(query: String)
    -> (token: String, atRange: Range<String.Index>)?
  {
    guard parseBang(query) == nil else { return nil }
    guard let completion = parseAtSourceCompletion(query) else { return nil }
    guard !completion.token.contains(":") else { return nil }
    return completion
  }

  /// Detect an in-progress `!<bang>` token, including a bare trailing
  /// `!`. `parseBang` intentionally rejects a bare bang because it
  /// cannot be dispatched; this state is only for the completion UI.
  static func bangCompletionState(query: String)
    -> (token: String, bangRange: Range<String.Index>)?
  {
    guard let bangIndex = query.firstIndex(of: "!") else { return nil }
    let tokenStart = query.index(after: bangIndex)
    if tokenStart == query.endIndex {
      return ("", bangIndex..<tokenStart)
    }
    guard !query[tokenStart].isWhitespace, query[tokenStart] != "!" else { return nil }
    var tokenEnd = tokenStart
    while tokenEnd < query.endIndex {
      let ch = query[tokenEnd]
      if ch.isWhitespace || ch == "!" { break }
      tokenEnd = query.index(after: tokenEnd)
    }
    guard tokenEnd == query.endIndex else { return nil }
    return (String(query[tokenStart..<tokenEnd]), bangIndex..<tokenEnd)
  }

  static func selectedBangMatchesTypedToken(query: String, selectedToken: String) -> Bool {
    guard let typed = parseBang(query) else { return false }
    return typed.token.localizedCaseInsensitiveCompare(selectedToken) == .orderedSame
  }

  /// A synthetic completion row for `@<type>`: `[type] @tabs`, with what
  /// feeds the type (`firefox, chrome, safari`) as its dimmed detail.
  static func sourceCompletionCandidate(type: String, providers: [String]) -> Candidate {
    Candidate(
      kind: sourceKind,
      sourceID: "source:\(type)",
      source: "type",
      title: "@\(type)",
      subtitle: providers.joined(separator: ", "),
      sourcePayload: type)
  }

  /// All `@<type>` completion rows for registered resource types,
  /// sorted alphabetically by type name.
  static func sourceCompletionCandidates(
    registered: [(type: String, providers: [String])]
  ) -> [Candidate] {
    var byType: [String: [String]] = [:]
    for entry in registered {
      byType[entry.type] = entry.providers
    }
    return byType.keys.sorted().map { type in
      sourceCompletionCandidate(type: type, providers: byType[type] ?? [])
    }
  }

  /// Expand a `[flashlight.aliases]` shorthand in the command-line
  /// buffer. Aliases match a full space-delimited word literally —
  /// the key carries any leading sigil the user wants (`!g`, `@ft`,
  /// even bare words). When the character at `cursorIndex - 1` is
  /// whitespace and the immediately-preceding word equals a
  /// registered alias key, the buffer is rewritten in place and the
  /// cursor is shifted by the length delta. Returns `nil` when no
  /// expansion fires.
  static func expandFlashlightAlias(
    text: String,
    cursorIndex: Int,
    aliases: [String: String]
  ) -> (text: String, cursorIndex: Int)? {
    guard !aliases.isEmpty, cursorIndex > 0 else { return nil }
    let chars = Array(text)
    guard cursorIndex <= chars.count else { return nil }
    guard chars[cursorIndex - 1].isWhitespace else { return nil }
    // Walk back to the previous word boundary. wordStart..<wordEnd
    // is the word immediately preceding the just-typed whitespace.
    var wordStart = cursorIndex - 1
    while wordStart > 0, !chars[wordStart - 1].isWhitespace {
      wordStart -= 1
    }
    let wordEnd = cursorIndex - 1
    guard wordStart < wordEnd else { return nil }
    let word = String(chars[wordStart..<wordEnd])
    guard let expansion = aliases[word], !expansion.isEmpty else { return nil }
    // No-op when the alias already resolves to itself (lets users
    // re-type a canonical token without it being rewritten again).
    if expansion == word { return nil }
    let prefix = String(chars[..<wordStart])
    let suffix = String(chars[wordEnd...])  // whitespace + everything after
    let newText = prefix + expansion + suffix
    let delta = expansion.count - word.count
    return (newText, cursorIndex + delta)
  }

  static func prepare(_ candidates: [Candidate]) -> [Candidate] {
    guard candidates.contains(where: { $0.sortKey.isEmpty }) else {
      return candidates
    }
    guard candidates.count >= parallelPrepareThreshold else {
      return candidates.map { candidate in
        candidate.sortKey.isEmpty ? prepare(candidate) : candidate
      }
    }
    // Preparation is pure and each output slot depends on exactly one input.
    // Large immutable catalogs (installed apps, emoji) spend most of their
    // first-paint time normalizing independent strings, so preserve input order
    // while distributing that CPU work across cores in coarse chunks.
    let count = candidates.count
    let chunkCount = min(
      max(ProcessInfo.processInfo.activeProcessorCount * 2, 4), (count + 31) / 32)
    let chunkSize = (count + chunkCount - 1) / chunkCount
    return [Candidate](unsafeUninitializedCapacity: count) { buffer, initializedCount in
      let base = buffer.baseAddress!
      DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
        let start = chunk * chunkSize
        let end = min(start + chunkSize, count)
        guard start < end else { return }
        for index in start..<end {
          let candidate = candidates[index]
          let prepared = candidate.sortKey.isEmpty ? prepare(candidate) : candidate
          base.advanced(by: index).initialize(to: prepared)
        }
      }
      initializedCount = count
    }
  }

  private static let parallelPrepareThreshold = 64

  static func prepare(
    _ candidate: Candidate,
    normalize: (String) -> String = NormalModeDispatcher.normalizedSearchText
  ) -> Candidate {
    var prepared = candidate
    prepared.loweredSource = candidate.source.lowercased()
    prepared.frecencyKey = FrecencyMapper.itemKey(for: candidate) ?? ""
    let display = displayTitle(candidate)
    prepared.displayTitle = display
    // A bang is named by its trigger and described by its site: every bang
    // row shares the source label and the `[source] !trigger (site)` display,
    // so scoring them would only let every query letter of the label pass the
    // prefilter for all ten thousand rows (`!goo` scored the whole list).
    let isBang = candidate.kind == bangKind
    let normalizedSearchText = normalize(isBang ? bangSearchText(candidate) : searchText(candidate))
    prepared.normalizedSearchText = normalizedSearchText
    let normalizedTitle = normalize(candidate.title)
    let titleTokens: [String] =
      normalizedTitle.isEmpty
      ? []
      : normalizedTitle.split(separator: " ").map(String.init)
    let normalizedSource = isBang ? "" : normalize(candidate.source)
    let normalizedSourceTitle =
      isBang ? "" : normalize("\(candidate.source) \(candidate.title)")
    let normalizedURL = normalize(urlSearchText(candidate))
    let normalizedSecondary = normalize(secondarySearchText(candidate))
    let normalizedDisplay = isBang ? "" : normalize(display)
    let secondaryTokens: [String] =
      normalizedSecondary.isEmpty
      ? []
      : normalizedSecondary.split(separator: " ").map(String.init)
    let sourceTokens: [String] =
      normalizedSource.isEmpty
      ? []
      : normalizedSource.split(separator: " ").map(String.init)
    // Split aliases on whitespace before normalizing so compound shortcodes
    // (`orange_heart` → `"orange heart"`, `no_good` → `"no good"`) stay intact
    // as phrases instead of promoting every inner word to a standalone exact
    // alias. Individual words still join `aliasWords` for `tokensCover` and
    // short-query word-start gating.
    var aliasTokens: [String] = []
    var aliasWords: [String] = []
    var seenAliasTokens = Set<String>()
    var seenAliasWords = Set<String>()
    for rawEntry in candidate.searchAliases.split(whereSeparator: \.isWhitespace) {
      let normalizedEntry = normalize(String(rawEntry))
      guard !normalizedEntry.isEmpty else { continue }
      if seenAliasTokens.insert(normalizedEntry).inserted {
        aliasTokens.append(normalizedEntry)
      }
      if normalizedEntry.contains(" ") {
        for part in normalizedEntry.split(separator: " ") {
          let word = String(part)
          if seenAliasWords.insert(word).inserted { aliasWords.append(word) }
        }
      } else if seenAliasWords.insert(normalizedEntry).inserted {
        aliasWords.append(normalizedEntry)
      }
    }
    // Keep verbatim email-shaped aliases intact across all sources (core and
    // plugins alike) so an exact address outranks a loose domain/name hit.
    for rawEntry in candidate.searchAliases.split(whereSeparator: \.isWhitespace)
    where rawEntry.contains("@") && !rawEntry.hasPrefix("@") {
      let email = rawEntry.lowercased()
      if seenAliasTokens.insert(email).inserted { aliasTokens.append(email) }
    }
    let hasDigitAliases = aliasTokens.contains { token in
      token.utf8.count >= 4 && token.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
    var keywordPhrases: [String] = []
    var keywordWords: [String] = []
    var seenKeywordPhrases = Set<String>()
    var seenKeywordWords = Set<String>()
    for rawKeyword in candidate.searchKeywords.split(separator: "|") {
      let normalizedKeyword = normalize(String(rawKeyword))
      guard !normalizedKeyword.isEmpty else { continue }
      if seenKeywordPhrases.insert(normalizedKeyword).inserted {
        keywordPhrases.append(normalizedKeyword)
      }
      if normalizedKeyword.contains(" ") {
        for part in normalizedKeyword.split(separator: " ") {
          let word = String(part)
          if seenKeywordWords.insert(word).inserted { keywordWords.append(word) }
        }
      } else if seenKeywordWords.insert(normalizedKeyword).inserted {
        keywordWords.append(normalizedKeyword)
      }
    }
    // Pack every ASCII scoring field into one contiguous byte slab while
    // computing its per-field a–z0–9 presence mask in a single pass.
    var slabBytes = ContiguousArray<UInt8>()
    let estimatedBytes =
      normalizedTitle.utf8.count
      + normalizedSecondary.utf8.count
      + normalizedSource.utf8.count
      + normalizedSourceTitle.utf8.count
      + normalizedURL.utf8.count
      + normalizedDisplay.utf8.count
      + normalizedSearchText.utf8.count
    slabBytes.reserveCapacity(estimatedBytes)
    func appendSpan(_ value: String) -> ScoringFieldSpan {
      guard !value.isEmpty else { return .empty }
      let start = slabBytes.count
      var mask: UInt64 = 0
      var fastASCII = true
      for byte in value.utf8 {
        if byte >= 128 || byte == 13 {
          fastASCII = false
          break
        }
        if byte >= 97, byte <= 122 {
          mask |= 1 << UInt64(byte - 97)
        } else if byte >= 48, byte <= 57 {
          mask |= 1 << UInt64(byte - 48 + 26)
        }
        slabBytes.append(byte)
      }
      if !fastASCII {
        // Fold non-ASCII strings one byte per Swift `Character`:
        //   - `< 128` (≠ 13): single-scalar ASCII character
        //   - `0xFE`: non-ASCII whitespace cluster (e.g. `U+0020+U+FE0F`)
        //   - `0xFF`: non-ASCII non-whitespace cluster (e.g. flag, `é`)
        // Preserves exact 1:1 `Character` length, segment boundaries, and
        // equality for all ASCII queries while non-ASCII queries still take
        // the Unicode `String` fallback path.
        if slabBytes.count > start {
          slabBytes.removeSubrange(start..<slabBytes.count)
        }
        mask = 0
        for ch in value {
          if let ascii = ch.asciiValue, ascii != 13 {
            slabBytes.append(ascii)
            if ascii >= 97, ascii <= 122 {
              mask |= 1 << UInt64(ascii - 97)
            } else if ascii >= 48, ascii <= 57 {
              mask |= 1 << UInt64(ascii - 48 + 26)
            }
          } else {
            for scalar in ch.unicodeScalars {
              let v = scalar.value
              if v >= 97, v <= 122 {
                mask |= 1 << UInt64(v - 97)
              } else if v >= 48, v <= 57 {
                mask |= 1 << UInt64(v - 48 + 26)
              }
            }
            slabBytes.append(ch.isWhitespace ? 0xFE : 0xFF)
          }
        }
      }
      let length = slabBytes.count - start
      if start <= Int(Int32.max), length <= Int(Int32.max) {
        return ScoringFieldSpan(offset: Int32(start), length: Int32(length), mask: mask)
      }
      if slabBytes.count > start {
        slabBytes.removeSubrange(start..<slabBytes.count)
      }
      return .nonASCII(mask: mask)
    }

    let titleSpan = appendSpan(normalizedTitle)
    let secondarySpan = appendSpan(normalizedSecondary)
    let sourceSpan = appendSpan(normalizedSource)
    let sourceTitleSpan = appendSpan(normalizedSourceTitle)
    let urlSpan = appendSpan(normalizedURL)
    let displaySpan = appendSpan(normalizedDisplay)
    let searchTextSpan = appendSpan(normalizedSearchText)
    var aliasSpans = ContiguousArray<ScoringFieldSpan>()
    aliasSpans.reserveCapacity(aliasTokens.count)
    var aliasMask: UInt64 = 0
    for alias in aliasTokens {
      let span = appendSpan(alias)
      aliasMask |= span.mask
      aliasSpans.append(span)
    }
    var keywordSpans = ContiguousArray<ScoringFieldSpan>()
    keywordSpans.reserveCapacity(keywordPhrases.count)
    var keywordMask: UInt64 = 0
    for keyword in keywordPhrases {
      let span = appendSpan(keyword)
      keywordMask |= span.mask
      keywordSpans.append(span)
    }
    let slab = ScoringByteSlab(
      bytes: slabBytes,
      title: titleSpan,
      secondary: secondarySpan,
      source: sourceSpan,
      sourceTitle: sourceTitleSpan,
      url: urlSpan,
      displayTitle: displaySpan,
      searchText: searchTextSpan,
      aliases: aliasSpans,
      keywords: keywordSpans,
      secondaryTokens: secondaryTokens,
      sourceTokens: sourceTokens,
      displayTitleEqualsSourceTitle: normalizedDisplay == normalizedSourceTitle,
      urlEqualsSecondary: normalizedURL == normalizedSecondary)
    let emojiRenderable = CandidateEmojiSupport.computeCanRenderInCommandBar(candidate)
    prepared.normalizedScoringFields = NormalizedScoringFields(
      title: normalizedTitle,
      titleTokens: titleTokens,
      secondary: normalizedSecondary,
      source: normalizedSource,
      sourceTitle: normalizedSourceTitle,
      url: normalizedURL,
      displayTitle: normalizedDisplay,
      aliases: aliasTokens,
      aliasWords: aliasWords,
      keywords: keywordPhrases,
      keywordWords: keywordWords,
      titleMask: titleSpan.mask,
      aliasMask: aliasMask,
      keywordMask: keywordMask,
      urlMask: urlSpan.mask,
      secondaryMask: secondarySpan.mask,
      sourceMask: sourceSpan.mask,
      sourceTitleMask: sourceTitleSpan.mask,
      displayTitleMask: displaySpan.mask,
      searchTextMask: searchTextSpan.mask,
      emojiRenderable: emojiRenderable,
      isBang: isBang,
      isAlive: candidate.pid != nil,
      isLocation: candidate.isLocation,
      isApp: candidate.kind == .app,
      hasDigitAliases: hasDigitAliases,
      priority: candidate.priority,
      slab: slab)
    // Union of the a–z0–9 presence bits across every field `score`
    // reads. Computed here, once, so the per-keystroke prefilter is a
    // few integer ops instead of re-scanning strings.
    prepared.scoringMask =
      titleSpan.mask
      | sourceTitleSpan.mask
      | sourceSpan.mask
      | urlSpan.mask
      | secondarySpan.mask
      | displaySpan.mask
      | aliasMask
      | keywordMask
      | searchTextSpan.mask
    // Algolia-style typeahead gate: bits for the first character of
    // every token across the user-searchable fields. A short query
    // (1–2 chars) whose first character is missing here can never
    // produce a useful early-typing match, so `scoreMatch` skips the
    // candidate without paying for the full fuzzy ladder. Long queries
    // bypass the gate so substring-only hits (`fox` → `Firefox`) still
    // land.
    var wordStarts: UInt64 = 0
    for token in titleTokens { wordStarts |= firstCharBit(token) }
    for token in aliasWords { wordStarts |= firstCharBit(token) }
    for token in keywordWords { wordStarts |= firstCharBit(token) }
    wordStarts |= wordStartBits(of: normalizedSource)
    wordStarts |= wordStartBits(of: normalizedSourceTitle)
    wordStarts |= wordStartBits(of: normalizedSecondary)
    wordStarts |= wordStartBits(of: normalizedDisplay)
    prepared.wordStartMask = wordStarts
    // Cheap, locale-free tie-break key. Mirrors the old comparator
    // chain (name → source → displayTitle → sourceID) but as one plain
    // string so `sortedMatches` avoids `localizedCaseInsensitiveCompare`
    // on every tied pair.
    prepared.sortKey = [
      normalizedTitle,
      candidate.source.lowercased(),
      display.lowercased(),
      candidate.sourceID.lowercased(),
    ].joined(separator: "\u{1f}")
    return prepared
  }

  /// a–z0–9 presence bitmask of a normalized (lowercased) string.
  /// Non-alphanumerics — spaces, `#`, any non-ASCII — set no bit, which
  /// keeps the prefilter conservative: an unmasked character can never
  /// trigger a false rejection.
  static func presenceMask(_ normalized: String) -> UInt64 {
    var mask: UInt64 = 0
    for scalar in normalized.unicodeScalars {
      let v = scalar.value
      if v >= 97, v <= 122 {  // a–z
        mask |= 1 << UInt64(v - 97)
      } else if v >= 48, v <= 57 {  // 0–9
        mask |= 1 << UInt64(v - 48 + 26)
      }
    }
    return mask
  }

  /// Single-character a–z0–9 bit. Returns 0 for the empty string or any
  /// leading non-alphanumeric (the `wordStartMask` gate then conservatively
  /// passes the candidate — no false rejection).
  static func firstCharBit(_ normalized: String) -> UInt64 {
    guard let scalar = normalized.unicodeScalars.first else { return 0 }
    let v = scalar.value
    if v >= 97, v <= 122 { return 1 << UInt64(v - 97) }
    if v >= 48, v <= 57 { return 1 << UInt64(v - 48 + 26) }
    return 0
  }

  /// First-character a–z0–9 bits of every space-separated word in a normalized
  /// string, computed in one UTF-8 pass without splitting or allocating.
  private static func wordStartBits(of normalized: String) -> UInt64 {
    var bits: UInt64 = 0
    var atStart = true
    for byte in normalized.utf8 {
      if byte == 32 {
        atStart = true
      } else if atStart {
        if byte >= 97, byte <= 122 {
          bits |= 1 << UInt64(byte - 97)
        } else if byte >= 48, byte <= 57 {
          bits |= 1 << UInt64(byte - 48 + 26)
        }
        atStart = false
      }
    }
    return bits
  }

  /// Whether `nextQuery` can safely reuse `previousQuery`'s match set as its
  /// scoring pool without missing newly eligible candidates.
  ///
  /// Scoring is non-monotonic across two transitions:
  ///   1. Leaving the 1–2 char short-query regime (`count <= 2` → `>= 3`): the
  ///      word-start gate disengages (allowing mid-word substrings like `"ire"`
  ///      → `"Firefox"`), the edit budget steps 0→1, and keyword typo recovery
  ///      engages.
  ///   2. Stepping the edit budget 1→2 (`<= 5` → `>= 6`, on either full
  ///      normalized length or compact non-space length).
  static func canReuseIncrementalCache(
    previousQuery: String,
    nextQuery: String
  ) -> Bool {
    guard !previousQuery.isEmpty,
      nextQuery.count > previousQuery.count,
      nextQuery.hasPrefix(previousQuery)
    else { return false }
    let prevCount = previousQuery.count
    let nextCount = nextQuery.count
    if prevCount <= 2, nextCount >= 3 { return false }
    if prevCount <= 5, nextCount >= 6 { return false }
    let prevCompact = compactNonSpaceCount(previousQuery)
    let nextCompact = compactNonSpaceCount(nextQuery)
    if allowedTypoCount(prevCompact) != allowedTypoCount(nextCompact) {
      return false
    }
    return true
  }

  private static func compactNonSpaceCount(_ normalized: String) -> Int {
    var count = 0
    for scalar in normalized.unicodeScalars where scalar.value != 32 {
      count += 1
    }
    return count
  }

  /// Per-keystroke prefilter key: the query's a–z0–9 presence mask plus
  /// the fuzzy matcher's edit budget for this query length. Computed
  /// once per query, then matched against each candidate's `scoringMask`
  /// via `passesPrefilter`.
  struct QueryPrefilter: Sendable {
    var mask: UInt64
    var maxEdits: Int
  }

  /// Short-query typeahead gate. Returns true when the candidate
  /// passes the word-start bitmap check — used by `scoreMatch` to skip
  /// the full fuzzy ladder on early keystrokes when the candidate
  /// can't possibly be a useful match. The gate engages only for
  /// 1–2 character queries; from 3 chars on, the existing fuzzy
  /// ladder runs unconditionally so substring-only hits (`fox` →
  /// `Firefox`) still surface.
  static func passesWordStartGate(
    normalizedQuery: String,
    wordStartMask: UInt64
  ) -> Bool {
    guard normalizedQuery.count <= 2 else { return true }
    let bit = firstCharBit(normalizedQuery)
    if bit == 0 { return true }  // Non-alphanumeric leader: don't gate.
    return wordStartMask & bit != 0
  }

  static func queryPrefilter(normalizedQuery: String) -> QueryPrefilter {
    var mask: UInt64 = 0
    var compactCount = 0
    for scalar in normalizedQuery.unicodeScalars {
      let v = scalar.value
      if v == 32 { continue }  // space — the matcher strips these before counting
      compactCount += 1
      if v >= 97, v <= 122 {
        mask |= 1 << UInt64(v - 97)
      } else if v >= 48, v <= 57 {
        mask |= 1 << UInt64(v - 48 + 26)
      }
      // Other searchable scalars (e.g. `#`) still count toward the edit
      // budget — matching the matcher — but set no mask bit. Omitting
      // them only makes the prefilter more permissive, never wrongly
      // rejecting.
    }
    return QueryPrefilter(mask: mask, maxEdits: allowedTypoCount(compactCount))
  }

  /// Sound rejection test: the number of *distinct* query characters
  /// absent from the candidate is a lower bound on the edits the fuzzy
  /// matcher would need, so a candidate missing more than the budget
  /// can never score. Exact/prefix/substring/subsequence matches leave
  /// zero query characters absent, so they always pass.
  @inline(__always)
  static func passesPrefilter(_ prefilter: QueryPrefilter, candidateMask: UInt64) -> Bool {
    (prefilter.mask & ~candidateMask).nonzeroBitCount <= prefilter.maxEdits
  }

  /// Mirror of `FuzzyMatcher.allowedTypoCount` (which is private). Kept
  /// in sync so the prefilter's budget never undershoots the matcher's,
  /// which would let it reject a candidate the matcher accepts.
  private static func allowedTypoCount(_ length: Int) -> Int {
    if length <= 2 { return 0 }
    if length <= 5 { return 1 }
    return 2
  }

  static func score(
    query: String,
    candidate: Candidate,
    normalize: (String) -> String = NormalModeDispatcher.normalizedSearchText,
    fuzzyScore: (String, String) -> Int? = NormalModeDispatcher.fuzzyScore(
      normalizedQuery:normalizedCandidate:)
  ) -> Int? {
    let normalizedQuery = normalize(query.trimmed)
    return score(normalizedQuery: normalizedQuery, candidate: candidate, fuzzyScore: fuzzyScore)
  }

  static func normalizedScoringQuery(
    _ text: String,
    scope: SourceScope?,
    matching: Set<CandidateMatchingOption>? = nil
  ) -> String {
    let expanded = QueryAliases.declared.table.expand(text)
    let preserveEmails =
      matching?.contains(.preserveEmails) ?? (scope == nil || scope == .type("contacts"))
    if preserveEmails,
      !expanded.hasPrefix("@"),
      expanded.contains("@"),
      !expanded.contains(where: \.isWhitespace)
    {
      return expanded.lowercased()
    }
    let compactDigits = matching?.contains(.compactDigits) ?? (scope == .type("contacts"))
    if compactDigits {
      let digits = expanded.filter(\.isNumber)
      let phonePunctuation = "+-()./"
      if !digits.isEmpty,
        expanded.allSatisfy({ $0.isNumber || $0.isWhitespace || phonePunctuation.contains($0) })
      {
        return digits
      }
    }
    return NormalModeDispatcher.normalizedSearchText(expanded)
  }

  static func tier(
    query: String,
    candidate: Candidate,
    normalize: (String) -> String = NormalModeDispatcher.normalizedSearchText,
    fuzzyScore: (String, String) -> Int? = NormalModeDispatcher.fuzzyScore(
      normalizedQuery:normalizedCandidate:)
  ) -> MatchTier? {
    evaluate(
      normalizedQuery: normalize(query.trimmed), candidate: candidate, fuzzyScore: fuzzyScore
    )?.tier
  }

  static func score(
    normalizedQuery: String,
    candidate: Candidate,
    fuzzyScore: (String, String) -> Int?
  ) -> Int? {
    evaluate(normalizedQuery: normalizedQuery, candidate: candidate, fuzzyScore: fuzzyScore)?.score
  }

  /// Hot path used by the live ranker. The caller pre-normalizes the
  /// query once and reuses the candidate's pre-normalized scoring
  /// fields (populated in `prepare`). Saves O(fields × candidates)
  /// `normalizedSearchText` calls per keystroke; matters at ~1k
  /// candidates with notes/contacts/reminders all in the pool.
  ///
  /// Returns the fine-grained score plus the coarse `MatchTier` of the best
  /// name-level hit. Only the title, its aliases and the source label can
  /// raise the tier; secondary fields (URL, subtitle, display label) and the
  /// fuzzy ladder stay at `.none` however well they score.
  /// Per-keystroke query state built once before scoring a pool: carries the
  /// prepared ASCII fuzzy query, presence-mask prefilter, word-start gate bit,
  /// split multi-word tokens, and optional compact-digit form for contact
  /// phone numbers.
  private struct PreparedScoringQuery: Sendable {
    struct CompactDigits: Sendable {
      let string: String
      let fuzzy: NormalModeDispatcher.PreparedFuzzyQuery
      let prefilter: QueryPrefilter
    }

    let normalized: String
    let queryCount: Int
    let fuzzy: NormalModeDispatcher.PreparedFuzzyQuery
    let prefilter: QueryPrefilter
    let hasSpace: Bool
    let tokens: [Substring]
    /// Byte `(offset, length)` ranges of space-delimited tokens inside
    /// `fuzzy.normalizedUTF8` when `hasSpace && fuzzy.isASCII`. Pinned into
    /// `PinnedScoringQuery` so multi-word parallel scoring has zero ARC traffic.
    let asciiTokenRanges: [(offset: Int, length: Int)]
    let shortQueryWordStartBit: UInt64
    let compactDigits: CompactDigits?

    init(normalizedQuery: String) {
      self.normalized = normalizedQuery
      let count = normalizedQuery.count
      self.queryCount = count
      let fuzzy = NormalModeDispatcher.PreparedFuzzyQuery(normalized: normalizedQuery)
      self.fuzzy = fuzzy
      self.prefilter = CandidateFinder.queryPrefilter(normalizedQuery: normalizedQuery)
      let hasSpace = normalizedQuery.contains(" ")
      self.hasSpace = hasSpace
      self.tokens = hasSpace ? normalizedQuery.split(separator: " ") : []
      if hasSpace, fuzzy.isASCII {
        var ranges: [(offset: Int, length: Int)] = []
        let bytes = fuzzy.normalizedUTF8
        var i = 0
        while i < bytes.count {
          while i < bytes.count, bytes[i] == 32 { i += 1 }
          let start = i
          while i < bytes.count, bytes[i] != 32 { i += 1 }
          if i > start { ranges.append((start, i - start)) }
        }
        self.asciiTokenRanges = ranges
      } else {
        self.asciiTokenRanges = []
      }
      self.shortQueryWordStartBit = count <= 2 ? CandidateFinder.firstCharBit(normalizedQuery) : 0
      if hasSpace, normalizedQuery.allSatisfy({ $0 == " " || $0.isNumber }) {
        let digits = normalizedQuery.filter(\.isNumber)
        if !digits.isEmpty {
          self.compactDigits = CompactDigits(
            string: digits,
            fuzzy: NormalModeDispatcher.PreparedFuzzyQuery(normalized: digits),
            prefilter: CandidateFinder.queryPrefilter(normalizedQuery: digits))
        } else {
          self.compactDigits = nil
        }
      } else {
        self.compactDigits = nil
      }
    }
  }

  /// Zero-ARC POD view of `PreparedScoringQuery` pinned once per scoring pass
  /// so parallel `concurrentPerform` chunks never contend on shared `String` /
  /// `[UInt8]` ARC refcounts.
  private struct PinnedScoringQuery {
    let queryPtr: UnsafePointer<PreparedScoringQuery>
    let ascii: NormalModeDispatcher.PreparedASCIIQueryView
    let asciiTokenRanges: UnsafeBufferPointer<(offset: Int, length: Int)>
    let queryCount: Int
    let queryMask: UInt64
    let maxEdits: Int
    let shortQueryWordStartBit: UInt64
    let hasSpace: Bool
    let isASCII: Bool
    let hasCompactDigits: Bool
  }

  static func evaluate(
    normalizedQuery: String,
    candidate: Candidate,
    fuzzyScore: (String, String) -> Int?
  ) -> (score: Int, tier: MatchTier)? {
    let query = PreparedScoringQuery(normalizedQuery: normalizedQuery)
    return withPinnedQuery(query) { pinned in
      withUnsafePointer(to: candidate) { candidatePtr in
        evaluate(pinned: pinned, candidatePtr: candidatePtr, fuzzyScore: fuzzyScore)
      }
    }
  }

  private static func withPinnedQuery<R>(
    _ query: PreparedScoringQuery,
    _ body: (PinnedScoringQuery) -> R
  ) -> R {
    withUnsafePointer(to: query) { queryPtr in
      query.fuzzy.normalizedUTF8.withUnsafeBufferPointer { nBuf in
        query.fuzzy.compactUTF8.withUnsafeBufferPointer { cBuf in
          query.asciiTokenRanges.withUnsafeBufferPointer { tokenBuf in
            let pinned = PinnedScoringQuery(
              queryPtr: queryPtr,
              ascii: NormalModeDispatcher.PreparedASCIIQueryView(
                normalized: nBuf, compact: cBuf, maxEdits: query.fuzzy.maxEdits,
                mask: query.fuzzy.mask),
              asciiTokenRanges: tokenBuf,
              queryCount: query.queryCount,
              queryMask: query.prefilter.mask,
              maxEdits: query.prefilter.maxEdits,
              shortQueryWordStartBit: query.shortQueryWordStartBit,
              hasSpace: query.hasSpace,
              isASCII: query.fuzzy.isASCII,
              hasCompactDigits: query.compactDigits != nil)
            return body(pinned)
          }
        }
      }
    }
  }

  /// Borrow-only evaluator operating through `UnsafePointer<Candidate>` and
  /// `PinnedScoringQuery`. On the common ASCII slab path it reads ONLY POD
  /// masks and `ScoringByteSlab` byte slices — never copying `Candidate`,
  /// `NormalizedScoringFields`, or contending on shared `String`/`[UInt8]` ARC
  /// refcounts across parallel worker threads.
  private static func evaluate(
    pinned: PinnedScoringQuery,
    candidatePtr: UnsafePointer<Candidate>,
    fuzzyScore: (String, String) -> Int?
  ) -> (score: Int, tier: MatchTier)? {
    if pinned.queryCount == 0 { return (0, .none) }
    // Algolia-style typeahead gate (1–2 char queries only). When the
    // user has barely started typing, prune candidates that don't have
    // a word starting with the query's first character — they can't
    // produce a useful match at this length. Long queries fall through
    // so substring-only hits (`fox` → `Firefox`) still surface.
    if pinned.shortQueryWordStartBit != 0,
      candidatePtr.pointee.wordStartMask & pinned.shortQueryWordStartBit == 0
    {
      return nil
    }
    guard let slab = candidatePtr.pointee.normalizedScoringFields.slab else {
      return evaluateWithoutSlab(
        query: pinned.queryPtr.pointee, candidate: candidatePtr.pointee, fuzzyScore: fuzzyScore)
    }
    let titleMask = candidatePtr.pointee.normalizedScoringFields.titleMask
    let aliasMask = candidatePtr.pointee.normalizedScoringFields.aliasMask
    let keywordMask = candidatePtr.pointee.normalizedScoringFields.keywordMask
    let secondaryMask = candidatePtr.pointee.normalizedScoringFields.secondaryMask
    let sourceMask = candidatePtr.pointee.normalizedScoringFields.sourceMask
    return slab.bytes.withUnsafeBufferPointer { slabBuf in
      let slabBase = slabBuf.baseAddress
      let queryMask = pinned.queryMask
      let maxEdits = pinned.maxEdits
      let queryIsASCII = pinned.isASCII
      var best: Int?
      var tier = MatchTier.none
      @inline(__always)
      func consider(_ match: (score: Int, tier: MatchTier)?) {
        guard let match else { return }
        best = max(best ?? match.score, match.score)
        tier = max(tier, match.tier)
      }

      if !slab.title.isEmpty {
        if queryIsASCII, slab.title.isASCII {
          consider(
            fieldMatchASCII(
              pinned: pinned, span: slab.title, slabBase: slabBase, base: 10_000,
              currentBest: best))
        } else {
          consider(
            fieldMatchFallback(
              query: pinned.queryPtr.pointee, span: slab.title,
              normalized: candidatePtr.pointee.normalizedScoringFields.title,
              base: 10_000, currentBest: best, fuzzyScore: fuzzyScore))
        }
      }
      // Aliases score on a dedicated tier above the title so a literal
      // shortcode hit (`pray` → `🙏`, `heart` → `❤️`) outranks longer names or
      // compounds (`prayer beads`, `orange heart`). Each entry stays a whole
      // normalized phrase so exact equality goes only to a literal alias.
      if !slab.aliases.isEmpty,
        (queryMask & ~aliasMask).nonzeroBitCount <= maxEdits
      {
        slab.aliases.withUnsafeBufferPointer { aliasBuf in
          let count = aliasBuf.count
          for i in 0..<count {
            let span = aliasBuf[i]
            if queryIsASCII, span.isASCII {
              consider(
                fieldMatchASCII(
                  pinned: pinned, span: span, slabBase: slabBase, base: 11_000, currentBest: best))
            } else if !span.isEmpty {
              consider(
                fieldMatchFallback(
                  query: pinned.queryPtr.pointee, span: span,
                  normalized: candidatePtr.pointee.normalizedScoringFields.aliases[i],
                  base: 11_000, currentBest: best, fuzzyScore: fuzzyScore))
            }
            if best == 16_000, tier == .exact { break }
          }
        }
      }
      // Formatted phone numbers (`+1 (415) 555-0123`, `415-555-0123`) normalize
      // to space-separated digit groups in bare flashlight so IP addresses and
      // dates keep their word structure; match their compact digits against
      // contact phone aliases here too.
      if pinned.hasCompactDigits,
        let digits = pinned.queryPtr.pointee.compactDigits,
        !slab.aliases.isEmpty,
        (digits.prefilter.mask & ~aliasMask).nonzeroBitCount <= digits.prefilter.maxEdits,
        candidatePtr.pointee.normalizedScoringFields.hasDigitAliases
      {
        let aliasSpans = slab.aliases
        let aliases = candidatePtr.pointee.normalizedScoringFields.aliases
        for i in aliasSpans.indices {
          consider(
            fieldMatchCompactDigits(
              digits: digits, span: aliasSpans[i], slabBase: slabBase, normalized: aliases[i],
              base: 11_000, currentBest: best, fuzzyScore: fuzzyScore))
          if best == 16_000, tier == .exact { break }
        }
      }
      // Semantic keywords (emotions, synonyms, concepts): scored on `.keyword`,
      // below title/alias name hits and above mid-word `.contains` substrings.
      // Exact, prefix, and word-prefix matches qualify — never mid-word
      // substrings (`unhappy` for `happy`, `breakfast` for `fast`).
      if !slab.keywords.isEmpty,
        !(tier >= .keyword && (best ?? Int.min) >= 14_000),
        (keywordMask & queryMask) == queryMask
      {
        slab.keywords.withUnsafeBufferPointer { keywordBuf in
          let count = keywordBuf.count
          for i in 0..<count {
            let span = keywordBuf[i]
            guard (span.mask & queryMask) == queryMask else { continue }
            if queryIsASCII, let buf = spanBuffer(span, slabBase: slabBase) {
              consider(
                asciiKeywordMatch(query: pinned.ascii.normalized, normalized: buf, base: 9_000))
            } else if !span.isEmpty {
              consider(
                keywordMatch(
                  query: pinned.queryPtr.pointee.normalized, queryUTF8: nil,
                  normalized: candidatePtr.pointee.normalizedScoringFields.keywords[i]))
            }
            if tier >= .keyword, (best ?? Int.min) >= 14_000 { break }
          }
        }
      }
      // Multi-word queries name the row by its words in any order: `flash
      // github` finds `GitHub - aymericbeaumet/flash`. Every query word starting
      // a title or alias word ranks as `.word`; combining words across title,
      // aliases and keywords (`sad cat` → `😿`) ranks as `.keyword`.
      if pinned.hasSpace, tier < .word {
        if queryIsASCII, pinned.asciiTokenRanges.count >= 2,
          let qBase = pinned.ascii.normalized.baseAddress
        {
          let nameMask = titleMask | aliasMask
          let titleCount =
            slab.title.isASCII
            ? Int(slab.title.length) : candidatePtr.pointee.normalizedScoringFields.title.count
          if (nameMask & queryMask) == queryMask,
            slabTokensCover(
              tokenRanges: pinned.asciiTokenRanges, queryBase: qBase, slabBase: slabBase,
              title: slab.title, aliases: slab.aliases, keywords: nil,
              secondary: .empty, source: .empty)
          {
            consider(
              (
                10_000 + 1_200 - min(300, max(0, titleCount - pinned.queryCount)),
                .word
              ))
          } else if !slab.keywords.isEmpty,
            ((nameMask | keywordMask) & queryMask) == queryMask,
            slabTokensCover(
              tokenRanges: pinned.asciiTokenRanges, queryBase: qBase, slabBase: slabBase,
              title: slab.title, aliases: slab.aliases, keywords: slab.keywords,
              secondary: .empty, source: .empty)
          {
            consider(
              (
                9_000 + 2_200 - min(300, max(0, titleCount - pinned.queryCount)),
                .keyword
              ))
          }
        } else if !queryIsASCII {
          let queryTokens = pinned.queryPtr.pointee.tokens
          if queryTokens.count >= 2 {
            let nameMask = titleMask | aliasMask
            let titleCount =
              slab.title.isASCII
              ? Int(slab.title.length) : candidatePtr.pointee.normalizedScoringFields.title.count
            if (nameMask & queryMask) == queryMask,
              tokensCover(
                queryTokens: queryTokens,
                candidatePtr.pointee.normalizedScoringFields.titleTokens,
                candidatePtr.pointee.normalizedScoringFields.aliasWords)
            {
              consider(
                (
                  10_000 + 1_200 - min(300, max(0, titleCount - pinned.queryCount)),
                  .word
                ))
            } else if ((nameMask | keywordMask) & queryMask) == queryMask,
              !candidatePtr.pointee.normalizedScoringFields.keywordWords.isEmpty,
              tokensCover(
                queryTokens: queryTokens,
                candidatePtr.pointee.normalizedScoringFields.titleTokens,
                candidatePtr.pointee.normalizedScoringFields.aliasWords,
                candidatePtr.pointee.normalizedScoringFields.keywordWords)
            {
              consider(
                (
                  9_000 + 2_200 - min(300, max(0, titleCount - pinned.queryCount)),
                  .keyword
                ))
            }
          }
        }
      }
      if !slab.source.isEmpty {
        if queryIsASCII, slab.source.isASCII {
          consider(
            sourceMatchASCII(
              pinned: pinned, span: slab.source, slabBase: slabBase, currentBest: best))
        } else {
          consider(
            sourceMatchFallback(
              query: pinned.queryPtr.pointee, span: slab.source,
              normalizedSource: candidatePtr.pointee.normalizedScoringFields.source,
              currentBest: best, fuzzyScore: fuzzyScore))
        }
      }
      // Secondary fields (`sourceTitle`, `secondary`, `url`, `displayTitle`) cap
      // at score 9_000 / tier `.none`, and `normalizedSearchText` fuzzy scores
      // stay well below 2_000 / tier `.none`. Once the row already has a
      // `.keyword` (or higher) hit or a score >= 9_000 (e.g. a title/alias fuzzy
      // hit), none of them can improve either `tier` or `best`.
      if tier < .keyword, (best ?? -1) < 9_000 {
        if !slab.secondary.isEmpty {
          if queryIsASCII, slab.secondary.isASCII {
            consider(
              fieldMatchASCII(
                pinned: pinned, span: slab.secondary, slabBase: slabBase, base: 4_000,
                currentBest: best
              ).map { ($0.score, .none) })
          } else {
            consider(
              fieldMatchFallback(
                query: pinned.queryPtr.pointee, span: slab.secondary,
                normalized: candidatePtr.pointee.normalizedScoringFields.secondary,
                base: 4_000, currentBest: best, fuzzyScore: fuzzyScore
              ).map { ($0.score, .none) })
          }
        }
        if (best ?? -1) < 9_000, !slab.urlEqualsSecondary, !slab.url.isEmpty {
          if queryIsASCII, slab.url.isASCII {
            consider(
              fieldMatchASCII(
                pinned: pinned, span: slab.url, slabBase: slabBase, base: 4_000, currentBest: best
              ).map { ($0.score, .none) })
          } else {
            consider(
              fieldMatchFallback(
                query: pinned.queryPtr.pointee, span: slab.url,
                normalized: candidatePtr.pointee.normalizedScoringFields.url,
                base: 4_000, currentBest: best, fuzzyScore: fuzzyScore
              ).map { ($0.score, .none) })
          }
        }
        if (best ?? -1) < 8_000, !slab.sourceTitle.isEmpty {
          if queryIsASCII, slab.sourceTitle.isASCII {
            consider(
              fieldMatchASCII(
                pinned: pinned, span: slab.sourceTitle, slabBase: slabBase, base: 3_000,
                currentBest: best
              ).map { ($0.score, .none) })
          } else {
            consider(
              fieldMatchFallback(
                query: pinned.queryPtr.pointee, span: slab.sourceTitle,
                normalized: candidatePtr.pointee.normalizedScoringFields.sourceTitle,
                base: 3_000, currentBest: best, fuzzyScore: fuzzyScore
              ).map { ($0.score, .none) })
          }
        }
        if (best ?? -1) < 7_000, !slab.displayTitleEqualsSourceTitle, !slab.displayTitle.isEmpty {
          if queryIsASCII, slab.displayTitle.isASCII {
            consider(
              fieldMatchASCII(
                pinned: pinned, span: slab.displayTitle, slabBase: slabBase, base: 2_000,
                currentBest: best
              ).map { ($0.score, .none) })
          } else {
            consider(
              fieldMatchFallback(
                query: pinned.queryPtr.pointee, span: slab.displayTitle,
                normalized: candidatePtr.pointee.normalizedScoringFields.displayTitle,
                base: 2_000, currentBest: best, fuzzyScore: fuzzyScore
              ).map { ($0.score, .none) })
          }
        }
        if pinned.hasSpace, (best ?? -1) < 4_000 + 1_200 {
          let allMask = titleMask | aliasMask | keywordMask | secondaryMask | sourceMask
          if (allMask & queryMask) == queryMask {
            if queryIsASCII, pinned.asciiTokenRanges.count >= 2,
              let qBase = pinned.ascii.normalized.baseAddress
            {
              if slabTokensCover(
                tokenRanges: pinned.asciiTokenRanges, queryBase: qBase, slabBase: slabBase,
                title: slab.title, aliases: slab.aliases, keywords: slab.keywords,
                secondary: slab.secondary, source: slab.source)
              {
                consider((4_000 + 1_200, .none))
              }
            } else if !queryIsASCII {
              let queryTokens = pinned.queryPtr.pointee.tokens
              if queryTokens.count >= 2,
                tokensCover(
                  queryTokens: queryTokens,
                  candidatePtr.pointee.normalizedScoringFields.titleTokens,
                  candidatePtr.pointee.normalizedScoringFields.aliasWords,
                  candidatePtr.pointee.normalizedScoringFields.keywordWords,
                  slab.secondaryTokens, slab.sourceTokens)
              {
                consider((4_000 + 1_200, .none))
              }
            }
          }
        }
        if best == nil, !slab.searchText.isEmpty,
          (queryMask & ~slab.searchText.mask).nonzeroBitCount <= maxEdits
        {
          if queryIsASCII, let buf = spanBuffer(slab.searchText, slabBase: slabBase) {
            if let searchScore = NormalModeDispatcher.fuzzyScoreASCII(
              query: pinned.ascii, candidate: buf, knownMask: slab.searchText.mask,
              skipExactContainment: !pinned.hasSpace)
            {
              consider((searchScore, .none))
            }
          } else if let searchScore = fuzzyScore(
            pinned.queryPtr.pointee.normalized, candidatePtr.pointee.normalizedSearchText)
          {
            consider((searchScore, .none))
          }
        }
        if best == nil, pinned.queryCount >= 3, !slab.keywords.isEmpty,
          (queryMask & ~keywordMask).nonzeroBitCount <= maxEdits
        {
          // Typo recovery on individual semantic keywords (e.g. `embarased` →
          // `embarrassed`). Bounding by the edit budget keeps unrelated words and
          // mid-word substrings (`unhappy` for `happy`, `breakfast` for `fast`)
          // out of the fallback while avoiding O(keywords) fuzzy scans.
          let keywordMaxEdits = allowedTypoCount(pinned.queryCount)
          slab.keywords.withUnsafeBufferPointer { keywordBuf in
            let count = keywordBuf.count
            for i in 0..<count {
              let span = keywordBuf[i]
              guard (queryMask & ~span.mask).nonzeroBitCount <= maxEdits else { continue }
              if span.isASCII {
                guard abs(Int(span.length) - pinned.queryCount) <= keywordMaxEdits else {
                  continue
                }
                if queryIsASCII, let buf = spanBuffer(span, slabBase: slabBase) {
                  if let score = NormalModeDispatcher.fuzzyScoreASCII(
                    query: pinned.ascii, candidate: buf, knownMask: span.mask,
                    skipExactContainment: false)
                  {
                    consider((score, .none))
                  }
                  continue
                }
              } else {
                guard
                  abs(
                    candidatePtr.pointee.normalizedScoringFields.keywords[i].count
                      - pinned.queryCount) <= keywordMaxEdits
                else { continue }
              }
              if let score = fuzzyScore(
                pinned.queryPtr.pointee.normalized,
                candidatePtr.pointee.normalizedScoringFields.keywords[i])
              {
                consider((score, .none))
              }
            }
          }
        }
      }
      guard let best else { return nil }
      return (best, tier)
    }
  }

  /// Fallback scorer for hand-constructed `NormalizedScoringFields` that did
  /// not pass through `CandidateFinder.prepare` (no precomputed `slab`).
  private static func evaluateWithoutSlab(
    query: PreparedScoringQuery,
    candidate: Candidate,
    fuzzyScore: (String, String) -> Int?
  ) -> (score: Int, tier: MatchTier)? {
    let normalizedQuery = query.normalized
    let queryUTF8 = query.fuzzy.isASCII ? query.fuzzy.normalizedUTF8 : nil
    let fields = candidate.normalizedScoringFields
    var best: Int?
    var tier = MatchTier.none
    func consider(_ match: (score: Int, tier: MatchTier)?) {
      guard let match else { return }
      best = max(best ?? match.score, match.score)
      tier = max(tier, match.tier)
    }
    consider(
      fieldMatch(
        query: normalizedQuery, queryUTF8: queryUTF8, normalized: fields.title,
        base: 10_000, fuzzyScore: fuzzyScore))
    for token in fields.aliases {
      consider(
        fieldMatch(
          query: normalizedQuery, queryUTF8: queryUTF8, normalized: token,
          base: 11_000, fuzzyScore: fuzzyScore))
    }
    if let digits = query.compactDigits, candidate.normalizedScoringFields.hasDigitAliases {
      let compactBytes = digits.fuzzy.isASCII ? digits.fuzzy.normalizedUTF8 : nil
      for token in fields.aliases {
        consider(
          fieldMatch(
            query: digits.string, queryUTF8: compactBytes, normalized: token,
            base: 11_000, fuzzyScore: fuzzyScore))
      }
    }
    for keyword in fields.keywords {
      consider(keywordMatch(query: normalizedQuery, queryUTF8: queryUTF8, normalized: keyword))
    }
    let queryTokens = query.tokens
    if queryTokens.count >= 2, tier < .word {
      if tokensCover(queryTokens: queryTokens, fields.titleTokens, fields.aliasWords) {
        consider(
          (
            10_000 + 1_200 - min(300, max(0, fields.title.count - query.queryCount)),
            .word
          ))
      } else if !fields.keywordWords.isEmpty,
        tokensCover(
          queryTokens: queryTokens, fields.titleTokens, fields.aliasWords, fields.keywordWords)
      {
        consider(
          (
            9_000 + 2_200 - min(300, max(0, fields.title.count - query.queryCount)),
            .keyword
          ))
      }
    }
    consider(
      sourceMatch(
        query: normalizedQuery, queryUTF8: queryUTF8,
        normalizedSource: fields.source, fuzzyScore: fuzzyScore))
    if tier < .keyword, (best ?? -1) < 9_000 {
      consider(
        fieldMatch(
          query: normalizedQuery, queryUTF8: queryUTF8, normalized: fields.secondary,
          base: 4_000, fuzzyScore: fuzzyScore
        ).map { ($0.score, .none) })
      if (best ?? -1) < 9_000 {
        consider(
          fieldMatch(
            query: normalizedQuery, queryUTF8: queryUTF8, normalized: fields.url,
            base: 4_000, fuzzyScore: fuzzyScore
          ).map { ($0.score, .none) })
      }
      if (best ?? -1) < 8_000 {
        consider(
          fieldMatch(
            query: normalizedQuery, queryUTF8: queryUTF8, normalized: fields.sourceTitle,
            base: 3_000, fuzzyScore: fuzzyScore
          ).map { ($0.score, .none) })
      }
      if (best ?? -1) < 7_000 {
        consider(
          fieldMatch(
            query: normalizedQuery, queryUTF8: queryUTF8, normalized: fields.displayTitle,
            base: 2_000, fuzzyScore: fuzzyScore
          ).map { ($0.score, .none) })
      }
      if queryTokens.count >= 2, (best ?? -1) < 4_000 + 1_200 {
        let secondaryTokens = fields.secondary.split(separator: " ").map(String.init)
        let sourceTokens = fields.source.split(separator: " ").map(String.init)
        if tokensCover(
          queryTokens: queryTokens,
          fields.titleTokens, fields.aliasWords, fields.keywordWords,
          secondaryTokens, sourceTokens)
        {
          consider((4_000 + 1_200, .none))
        }
      }
      if best == nil,
        let searchScore = fuzzyScore(normalizedQuery, candidate.normalizedSearchText)
      {
        consider((searchScore, .none))
      }
      if best == nil, query.queryCount >= 3, !fields.keywords.isEmpty {
        let maxEdits = allowedTypoCount(query.queryCount)
        for keyword in fields.keywords
        where abs(keyword.count - query.queryCount) <= maxEdits {
          if let score = fuzzyScore(normalizedQuery, keyword) {
            consider((score, .none))
          }
        }
      }
    }
    guard let best else { return nil }
    return (best, tier)
  }

  /// True when every query token is a prefix of some token in `tokens`.
  /// Order-free: the user types the words they remember, not the title.
  static func tokensCover(queryTokens: [Substring], tokens: [String]) -> Bool {
    guard !queryTokens.isEmpty else { return false }
    for query in queryTokens {
      guard tokens.contains(where: { $0.hasPrefix(query) }) else { return false }
    }
    return true
  }

  @inline(__always)
  private static func tokensContainPrefix(_ query: Substring, in tokens: [String]) -> Bool {
    guard !tokens.isEmpty else { return false }
    let qUTF8 = query.utf8
    let qCount = qUTF8.count
    let qIsASCII = qUTF8.allSatisfy { $0 < 128 }
    if qIsASCII, qCount > 0 {
      for token in tokens {
        let tUTF8 = token.utf8
        guard tUTF8.count >= qCount else { continue }
        var qi = qUTF8.startIndex
        var ti = tUTF8.startIndex
        var matched = true
        while qi < qUTF8.endIndex {
          if tUTF8[ti] != qUTF8[qi] {
            matched = false
            break
          }
          qi = qUTF8.index(after: qi)
          ti = tUTF8.index(after: ti)
        }
        guard matched else { continue }
        // If the byte following the ASCII prefix is also ASCII (or end of token),
        // no combining mark can attach to the final matched ASCII scalar.
        if ti == tUTF8.endIndex || tUTF8[ti] < 128 { return true }
        if token.hasPrefix(query) { return true }
      }
      return false
    }
    for token in tokens where token.hasPrefix(query) { return true }
    return false
  }

  private static func tokensCover(
    queryTokens: [Substring], _ a: [String], _ b: [String]
  ) -> Bool {
    guard !queryTokens.isEmpty else { return false }
    for query in queryTokens {
      guard tokensContainPrefix(query, in: a) || tokensContainPrefix(query, in: b) else {
        return false
      }
    }
    return true
  }

  private static func tokensCover(
    queryTokens: [Substring], _ a: [String], _ b: [String], _ c: [String]
  ) -> Bool {
    guard !queryTokens.isEmpty else { return false }
    for query in queryTokens {
      guard
        tokensContainPrefix(query, in: a)
          || tokensContainPrefix(query, in: b)
          || tokensContainPrefix(query, in: c)
      else { return false }
    }
    return true
  }

  private static func tokensCover(
    queryTokens: [Substring],
    _ a: [String], _ b: [String], _ c: [String], _ d: [String], _ e: [String]
  ) -> Bool {
    guard !queryTokens.isEmpty else { return false }
    for query in queryTokens {
      guard
        tokensContainPrefix(query, in: a)
          || tokensContainPrefix(query, in: b)
          || tokensContainPrefix(query, in: c)
          || tokensContainPrefix(query, in: d)
          || tokensContainPrefix(query, in: e)
      else { return false }
    }
    return true
  }

  /// Zero-ARC multi-word prefix cover directly over `ScoringByteSlab` spans.
  /// Checks that every ASCII query token starts a space-delimited word inside
  /// one of the provided spans without retaining `[String]` / `[Substring]`.
  private static func slabTokensCover(
    tokenRanges: UnsafeBufferPointer<(offset: Int, length: Int)>,
    queryBase: UnsafePointer<UInt8>,
    slabBase: UnsafePointer<UInt8>?,
    title: ScoringFieldSpan,
    aliases: ContiguousArray<ScoringFieldSpan>,
    keywords: ContiguousArray<ScoringFieldSpan>?,
    secondary: ScoringFieldSpan,
    source: ScoringFieldSpan
  ) -> Bool {
    guard let slabBase, tokenRanges.count > 0 else { return false }
    for t in 0..<tokenRanges.count {
      let range = tokenRanges[t]
      let qPtr = queryBase.advanced(by: range.offset)
      let qLen = range.length
      let qFirst = qPtr[0]
      var matched = false
      if spanHasSpaceWordPrefix(
        qPtr: qPtr, qLen: qLen, qFirst: qFirst, span: title, slabBase: slabBase)
      {
        matched = true
      }
      if !matched, !aliases.isEmpty {
        aliases.withUnsafeBufferPointer { buf in
          for i in 0..<buf.count {
            if spanHasSpaceWordPrefix(
              qPtr: qPtr, qLen: qLen, qFirst: qFirst, span: buf[i], slabBase: slabBase)
            {
              matched = true
              break
            }
          }
        }
      }
      if !matched, let keywords, !keywords.isEmpty {
        keywords.withUnsafeBufferPointer { buf in
          for i in 0..<buf.count {
            if spanHasSpaceWordPrefix(
              qPtr: qPtr, qLen: qLen, qFirst: qFirst, span: buf[i], slabBase: slabBase)
            {
              matched = true
              break
            }
          }
        }
      }
      if !matched,
        spanHasSpaceWordPrefix(
          qPtr: qPtr, qLen: qLen, qFirst: qFirst, span: secondary, slabBase: slabBase)
      {
        matched = true
      }
      if !matched,
        spanHasSpaceWordPrefix(
          qPtr: qPtr, qLen: qLen, qFirst: qFirst, span: source, slabBase: slabBase)
      {
        matched = true
      }
      if !matched { return false }
    }
    return true
  }

  @inline(__always)
  private static func spanHasSpaceWordPrefix(
    qPtr: UnsafePointer<UInt8>,
    qLen: Int,
    qFirst: UInt8,
    span: ScoringFieldSpan,
    slabBase: UnsafePointer<UInt8>
  ) -> Bool {
    guard span.offset >= 0 else { return false }
    let nLen = Int(span.length)
    guard qLen <= nLen else { return false }
    let nBase = slabBase.advanced(by: Int(span.offset))
    // Check byte 0 (first word) and every byte immediately after an ASCII space.
    var i = 0
    let limit = nLen - qLen
    while i <= limit {
      if nBase[i] == qFirst {
        var j = 1
        while j < qLen, nBase[i + j] == qPtr[j] { j += 1 }
        if j == qLen { return true }
      }
      // Advance to the start of the next space-separated word.
      while i <= limit, nBase[i] != 32 { i += 1 }
      i += 1
    }
    return false
  }

  @inline(__always)
  private static func spanBuffer(
    _ span: ScoringFieldSpan,
    slabBase: UnsafePointer<UInt8>?
  ) -> UnsafeBufferPointer<UInt8>? {
    guard span.offset >= 0, let slabBase else { return nil }
    return UnsafeBufferPointer(
      start: slabBase.advanced(by: Int(span.offset)),
      count: Int(span.length))
  }

  @inline(__always)
  private static func bytesEqual(
    _ lhs: UnsafeBufferPointer<UInt8>,
    _ rhs: UnsafePointer<UInt8>,
    count: Int
  ) -> Bool {
    guard let base = lhs.baseAddress else { return count == 0 }
    for i in 0..<count {
      if base[i] != rhs[i] { return false }
    }
    return true
  }

  /// Pure-ASCII field scorer operating directly on `ScoringByteSlab` bytes and
  /// `PinnedScoringQuery` pointers with zero ARC retain/release traffic.
  @inline(__always)
  private static func fieldMatchASCII(
    pinned: PinnedScoringQuery,
    span: ScoringFieldSpan,
    slabBase: UnsafePointer<UInt8>?,
    base: Int,
    currentBest: Int?
  ) -> (score: Int, tier: MatchTier)? {
    let missing = (pinned.queryMask & ~span.mask).nonzeroBitCount
    guard missing <= pinned.maxEdits else { return nil }
    let allowFuzzy = (currentBest ?? Int.min) < base + 500
    if missing > 0, !allowFuzzy { return nil }
    guard let buf = spanBuffer(span, slabBase: slabBase) else { return nil }
    if missing == 0,
      let hit = asciiFieldExactOrSubstring(
        query: pinned.ascii.normalized, normalized: buf, base: base)
    {
      return hit
    }
    guard allowFuzzy else { return nil }
    guard
      let fuzzy = NormalModeDispatcher.fuzzyScoreASCII(
        query: pinned.ascii, candidate: buf, knownMask: span.mask,
        skipExactContainment: true)
    else { return nil }
    return (base + min(500, fuzzy), .none)
  }

  /// Non-ASCII fallback field scorer that still prunes by `span.mask` before
  /// touching Unicode `String` comparison or `fuzzyScore`.
  private static func fieldMatchFallback(
    query: PreparedScoringQuery,
    span: ScoringFieldSpan,
    normalized: String,
    base: Int,
    currentBest: Int?,
    fuzzyScore: (String, String) -> Int?
  ) -> (score: Int, tier: MatchTier)? {
    let missing = (query.prefilter.mask & ~span.mask).nonzeroBitCount
    guard missing <= query.prefilter.maxEdits else { return nil }
    let allowFuzzy = (currentBest ?? Int.min) < base + 500
    if missing > 0, !allowFuzzy { return nil }
    if missing == 0 {
      if normalized == query.normalized { return (base + 5_000, .exact) }
      if normalized.hasPrefix(query.normalized) {
        return (base + 3_000 - min(500, normalized.count - query.queryCount), .prefix)
      }
      if hasWordPrefix(normalized: normalized, query: query.normalized) {
        return (base + 1_500 - min(300, normalized.count - query.queryCount), .word)
      }
      if let range = normalized.range(of: query.normalized) {
        let offset = normalized.distance(from: normalized.startIndex, to: range.lowerBound)
        return (
          base + 800 - min(300, offset * 4) - min(120, normalized.count - query.queryCount),
          .contains
        )
      }
    }
    guard allowFuzzy else { return nil }
    guard let fuzzy = fuzzyScore(query.normalized, normalized) else { return nil }
    return (base + min(500, fuzzy), .none)
  }

  private static func fieldMatchCompactDigits(
    digits: PreparedScoringQuery.CompactDigits,
    span: ScoringFieldSpan,
    slabBase: UnsafePointer<UInt8>?,
    normalized: String,
    base: Int,
    currentBest: Int?,
    fuzzyScore: (String, String) -> Int?
  ) -> (score: Int, tier: MatchTier)? {
    let missing = (digits.prefilter.mask & ~span.mask).nonzeroBitCount
    guard missing <= digits.prefilter.maxEdits else { return nil }
    let allowFuzzy = (currentBest ?? Int.min) < base + 500
    if missing > 0, !allowFuzzy { return nil }

    if digits.fuzzy.isASCII, let buf = spanBuffer(span, slabBase: slabBase) {
      if missing == 0,
        let hit = digits.fuzzy.normalizedUTF8.withUnsafeBufferPointer({ qBuf in
          asciiFieldExactOrSubstring(query: qBuf, normalized: buf, base: base)
        })
      {
        return hit
      }
      guard allowFuzzy else { return nil }
      guard
        let fuzzy = NormalModeDispatcher.fuzzyScoreASCII(
          prepared: digits.fuzzy, candidate: buf, knownMask: span.mask,
          skipExactContainment: true)
      else { return nil }
      return (base + min(500, fuzzy), .none)
    }

    return fieldMatch(
      query: digits.string, queryUTF8: nil, normalized: normalized, base: base,
      fuzzyScore: fuzzyScore)
  }

  @inline(__always)
  private static func sourceMatchASCII(
    pinned: PinnedScoringQuery,
    span: ScoringFieldSpan,
    slabBase: UnsafePointer<UInt8>?,
    currentBest: Int?
  ) -> (score: Int, tier: MatchTier)? {
    let missing = (pinned.queryMask & ~span.mask).nonzeroBitCount
    guard missing <= pinned.maxEdits else { return nil }
    guard let buf = spanBuffer(span, slabBase: slabBase) else { return nil }
    if missing == 0 {
      let q = pinned.ascii.normalized
      let qCount = q.count
      let nCount = buf.count
      if qCount == nCount, bytesEqual(q, buf.baseAddress!, count: qCount) {
        return (14_900, .exact)
      }
      if !pinned.hasSpace, qCount < nCount, buf[qCount] == 32,
        bytesEqual(q, buf.baseAddress!, count: qCount)
      {
        return (14_950 - min(300, nCount - qCount), .exact)
      }
    }
    // Exact equality already returned above; any remaining source match maps to
    // tier `.none` and tops out at prefix score 8_000 + 3_000 = 11_000.
    if (currentBest ?? Int.min) >= 11_000 { return nil }
    return fieldMatchASCII(
      pinned: pinned, span: span, slabBase: slabBase, base: 8_000, currentBest: currentBest
    ).map { ($0.score, .none) }
  }

  private static func sourceMatchFallback(
    query: PreparedScoringQuery,
    span: ScoringFieldSpan,
    normalizedSource: String,
    currentBest: Int?,
    fuzzyScore: (String, String) -> Int?
  ) -> (score: Int, tier: MatchTier)? {
    let missing = (query.prefilter.mask & ~span.mask).nonzeroBitCount
    guard missing <= query.prefilter.maxEdits else { return nil }
    if missing == 0 {
      if normalizedSource == query.normalized { return (14_900, .exact) }
      if let space = normalizedSource.firstIndex(of: " "),
        normalizedSource[..<space] == query.normalized
      {
        return (14_950 - min(300, normalizedSource.count - query.queryCount), .exact)
      }
    }
    if (currentBest ?? Int.min) >= 11_000 { return nil }
    return fieldMatchFallback(
      query: query, span: span, normalized: normalizedSource,
      base: 8_000, currentBest: currentBest, fuzzyScore: fuzzyScore
    ).map { ($0.score, .none) }
  }

  /// POD hit recorded during scoring so worker threads never copy `Candidate`
  /// or contend on shared `String` ARC refcounts.
  private struct ScoredIndex {
    var index: Int
    var score: Int
    var tier: MatchTier
  }

  /// Zero-copy empty-query Top-K ranking directly over `pool`: avoids copying
  /// all `N` candidates into `[CandidateMatch]` just to keep the top `limit`.
  static func sortedEmptyMatches(
    pool: [Candidate],
    precedence: PrecedenceTable = .default,
    limit: Int
  ) -> [CandidateMatch] {
    guard limit > 0, !pool.isEmpty else { return [] }
    let indices = ContiguousArray<ScoredIndex>(
      unsafeUninitializedCapacity: pool.count
    ) { buf, initializedCount in
      for i in 0..<pool.count {
        buf[i] = ScoredIndex(index: i, score: 0, tier: .none)
      }
      initializedCount = pool.count
    }
    return rankScoredIndices(
      indices, in: pool, precedence: precedence, limit: limit)
  }

  /// Zero-copy index-based scorer + frecency booster + bounded Top-K ranker.
  /// When `activeIndices != nil` (incremental narrowing), scores ONLY those
  /// indices in `pool` without copying candidates into an intermediate array;
  /// only the final `<= limit` display winners are materialized into
  /// `[CandidateMatch]`, and `matchedIndices` stores bare `Int`s for the next
  /// keystroke.
  static func scoreAndRank(
    pool: [Candidate],
    activeIndices: [Int]? = nil,
    normalizedQuery: String,
    fuzzyScore: (String, String) -> Int?,
    boosts: [String: Int]? = nil,
    precedence: PrecedenceTable = .default,
    limit: Int,
    allowParallel: Bool = true,
    hasHeavyRows: Bool? = nil
  ) -> (display: [CandidateMatch], matchedIndices: [Int]) {
    guard !pool.isEmpty else { return ([], []) }
    if normalizedQuery.isEmpty {
      return (
        sortedEmptyMatches(pool: pool, precedence: precedence, limit: limit),
        []
      )
    }
    let query = PreparedScoringQuery(normalizedQuery: normalizedQuery)
    var scoredIndices = withPinnedQuery(query) { pinned in
      pool.withUnsafeBufferPointer { poolBuf -> ContiguousArray<ScoredIndex> in
        guard let poolBase = poolBuf.baseAddress else { return [] }
        let prefilter = query.prefilter
        if let active = activeIndices {
          let activeCount = active.count
          guard activeCount > 0 else { return [] }
          let parallel =
            allowParallel
            && (activeCount >= parallelScoreThreshold
              || (activeCount >= aliasedParallelScoreThreshold
                && (query.queryCount >= 3 || (hasHeavyRows ?? true))))
          if parallel {
            return active.withUnsafeBufferPointer { activeBuf in
              nonisolated(unsafe) let activeBase = activeBuf.baseAddress!
              nonisolated(unsafe) let safePoolBase = poolBase
              nonisolated(unsafe) let safePinned = pinned
              nonisolated(unsafe) let safeFuzzy = fuzzyScore
              let chunkCount = min(
                max(ProcessInfo.processInfo.activeProcessorCount, 4), (activeCount + 127) / 128)
              let chunkSize = (activeCount + chunkCount - 1) / chunkCount
              let buckets = [[ScoredIndex]](unsafeUninitializedCapacity: chunkCount) {
                buffer, initializedCount in
                nonisolated(unsafe) let base = buffer.baseAddress!
                DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
                  let start = chunk * chunkSize
                  let end = min(start + chunkSize, activeCount)
                  var local: [ScoredIndex] = []
                  if start < end {
                    for pos in start..<end {
                      let idx = activeBase[pos]
                      let ptr = safePoolBase.advanced(by: idx)
                      guard passesPrefilter(prefilter, candidateMask: ptr.pointee.scoringMask)
                      else { continue }
                      if let hit = evaluate(
                        pinned: safePinned, candidatePtr: ptr, fuzzyScore: safeFuzzy)
                      {
                        local.append(ScoredIndex(index: idx, score: hit.score, tier: hit.tier))
                      }
                    }
                  }
                  base.advanced(by: chunk).initialize(to: local)
                }
                initializedCount = chunkCount
              }
              var out = ContiguousArray<ScoredIndex>()
              out.reserveCapacity(buckets.reduce(0) { $0 + $1.count })
              for bucket in buckets { out.append(contentsOf: bucket) }
              return out
            }
          }
          var out = ContiguousArray<ScoredIndex>()
          out.reserveCapacity(min(activeCount, 256))
          for idx in active {
            let ptr = poolBase.advanced(by: idx)
            guard passesPrefilter(prefilter, candidateMask: ptr.pointee.scoringMask) else {
              continue
            }
            if let hit = evaluate(pinned: pinned, candidatePtr: ptr, fuzzyScore: fuzzyScore) {
              out.append(ScoredIndex(index: idx, score: hit.score, tier: hit.tier))
            }
          }
          return out
        }

        let count = poolBuf.count
        let parallel: Bool
        if !allowParallel {
          parallel = false
        } else if let knownHeavy = hasHeavyRows {
          parallel =
            count >= parallelScoreThreshold
            || (count >= aliasedParallelScoreThreshold && (query.queryCount >= 3 || knownHeavy))
        } else {
          parallel = shouldParallelizeScoring(pool: pool, queryCount: query.queryCount)
        }
        if parallel {
          nonisolated(unsafe) let safePoolBase = poolBase
          nonisolated(unsafe) let safePinned = pinned
          nonisolated(unsafe) let safeFuzzy = fuzzyScore
          let chunkCount = min(
            max(ProcessInfo.processInfo.activeProcessorCount, 4), (count + 127) / 128)
          let chunkSize = (count + chunkCount - 1) / chunkCount
          let buckets = [[ScoredIndex]](unsafeUninitializedCapacity: chunkCount) {
            buffer, initializedCount in
            nonisolated(unsafe) let base = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
              let start = chunk * chunkSize
              let end = min(start + chunkSize, count)
              var local: [ScoredIndex] = []
              if start < end {
                for index in start..<end {
                  let ptr = safePoolBase.advanced(by: index)
                  guard passesPrefilter(prefilter, candidateMask: ptr.pointee.scoringMask)
                  else { continue }
                  if let hit = evaluate(
                    pinned: safePinned, candidatePtr: ptr, fuzzyScore: safeFuzzy)
                  {
                    local.append(ScoredIndex(index: index, score: hit.score, tier: hit.tier))
                  }
                }
              }
              base.advanced(by: chunk).initialize(to: local)
            }
            initializedCount = chunkCount
          }
          var out = ContiguousArray<ScoredIndex>()
          out.reserveCapacity(buckets.reduce(0) { $0 + $1.count })
          for bucket in buckets { out.append(contentsOf: bucket) }
          return out
        }
        var out = ContiguousArray<ScoredIndex>()
        out.reserveCapacity(min(count, 256))
        for index in 0..<count {
          let ptr = poolBase.advanced(by: index)
          guard passesPrefilter(prefilter, candidateMask: ptr.pointee.scoringMask) else {
            continue
          }
          if let hit = evaluate(pinned: pinned, candidatePtr: ptr, fuzzyScore: fuzzyScore) {
            out.append(ScoredIndex(index: index, score: hit.score, tier: hit.tier))
          }
        }
        return out
      }
    }

    if let boosts, !boosts.isEmpty, !scoredIndices.isEmpty {
      pool.withUnsafeBufferPointer { poolBuf in
        guard let poolBase = poolBuf.baseAddress else { return }
        for i in scoredIndices.indices {
          let ptr = poolBase.advanced(by: scoredIndices[i].index)
          let key: String? =
            ptr.pointee.sortKey.isEmpty
            ? FrecencyMapper.itemKey(for: ptr.pointee)
            : (ptr.pointee.frecencyKey.isEmpty ? nil : ptr.pointee.frecencyKey)
          if let key, let boost = boosts[key] {
            scoredIndices[i].score += boost
          }
        }
      }
    }

    let display = rankScoredIndices(
      scoredIndices, in: pool, precedence: precedence, limit: limit)
    var matched = [Int]()
    matched.reserveCapacity(scoredIndices.count)
    for item in scoredIndices { matched.append(item.index) }
    return (display: display, matchedIndices: matched)
  }

  /// Whether `pool` has enough alias/keyword-heavy rows to benefit from
  /// parallel scoring on short queries. Cached once per pool epoch.
  static func poolHasHeavyRows(_ pool: [Candidate]) -> Bool {
    pool.withUnsafeBufferPointer { buf in
      guard let base = buf.baseAddress else { return false }
      var heavyRows = 0
      for i in 0..<buf.count {
        let p = base.advanced(by: i)
        if p.pointee.normalizedScoringFields.aliasMask != 0
          || p.pointee.normalizedScoringFields.keywordMask != 0
          || !p.pointee.normalizedScoringFields.aliases.isEmpty
          || !p.pointee.normalizedScoringFields.keywords.isEmpty
        {
          heavyRows += 1
          if heavyRows >= mixedPoolHeavyRowThreshold { return true }
        }
      }
      return false
    }
  }

  /// Bounded Top-K min-heap over zero-ARC `ScoredIndex` values directly
  /// referencing `pool`. Only the final `<= limit` winners materialize into
  /// `[CandidateMatch]`, and scalar fields of `heap[0]` are hoisted so the 99%
  /// fast-reject path performs zero String retains or releases.
  private static func rankScoredIndices(
    _ scored: ContiguousArray<ScoredIndex>,
    in pool: [Candidate],
    precedence: PrecedenceTable,
    limit: Int
  ) -> [CandidateMatch] {
    guard limit > 0, !scored.isEmpty else { return [] }
    return pool.withUnsafeBufferPointer { poolBuf in
      guard let poolBase = poolBuf.baseAddress else { return [] }
      return scored.withUnsafeBufferPointer { scoredBuf in
        guard let scoredBase = scoredBuf.baseAddress else { return [] }
        let count = scoredBuf.count

        var hasLast = false
        var lastLowered = ""
        var lastResolved = PrecedenceTable.ResolvedSource(matchedWeight: nil, matchedKind: nil)
        var rankCache: [String: PrecedenceTable.ResolvedSource] = [:]

        @inline(__always)
        func resolveSource(lowered: String) -> PrecedenceTable.ResolvedSource {
          if hasLast, lowered == lastLowered { return lastResolved }
          let resolved: PrecedenceTable.ResolvedSource
          if let cached = rankCache[lowered] {
            resolved = cached
          } else {
            resolved = precedence.resolve(loweredSource: lowered)
            rankCache[lowered] = resolved
          }
          hasLast = true
          lastLowered = lowered
          lastResolved = resolved
          return resolved
        }

        @inline(__always)
        func makeRecord(offset: Int) -> SortRecord {
          let item = scoredBase[offset]
          let cPtr = poolBase.advanced(by: item.index)
          let unprepared = cPtr.pointee.sortKey.isEmpty
          let isBang: Bool
          let alive: Bool
          let fallbackLocation: Bool
          let fallbackApp: Bool
          let priority: FlashPriority
          if unprepared {
            isBang = cPtr.pointee.kind == bangKind
            alive = isAlive(cPtr.pointee)
            fallbackLocation = cPtr.pointee.isLocation
            fallbackApp = cPtr.pointee.kind == .app
            priority = cPtr.pointee.priority
          } else {
            isBang = cPtr.pointee.normalizedScoringFields.isBang
            alive = cPtr.pointee.normalizedScoringFields.isAlive
            fallbackLocation = cPtr.pointee.normalizedScoringFields.isLocation
            fallbackApp = cPtr.pointee.normalizedScoringFields.isApp
            priority = cPtr.pointee.normalizedScoringFields.priority
          }
          let lowered =
            cPtr.pointee.loweredSource.isEmpty
            ? cPtr.pointee.source.lowercased()
            : cPtr.pointee.loweredSource
          let resolved = resolveSource(lowered: lowered)
          let inLocationsBand = precedence.isLocationSource(
            resolved: resolved, fallbackLocation: fallbackLocation)
          let weight = precedence.weight(
            resolved: resolved, isBang: isBang, alive: alive,
            fallbackLocation: fallbackLocation, fallbackApp: fallbackApp)
          let key = unprepared ? fallbackSortKey(cPtr.pointee) : cPtr.pointee.sortKey
          return SortRecord(
            index: offset,
            score: item.score,
            tier: item.tier,
            inLocationsBand: inLocationsBand,
            weight: weight,
            priority: priority,
            alive: alive,
            order: cPtr.pointee.sourceOrder,
            key: key,
            sourceID: cPtr.pointee.sourceID)
        }

        if count > limit {
          var heap: [SortRecord] = []
          heap.reserveCapacity(limit)

          @inline(__always)
          func siftDown(_ start: Int) {
            var parent = start
            let heapCount = heap.count
            while true {
              let left = parent * 2 + 1
              if left >= heapCount { break }
              let right = left + 1
              var worstChild = left
              if right < heapCount, recordPrecedes(heap[left], heap[right]) {
                worstChild = right
              }
              if recordPrecedes(heap[parent], heap[worstChild]) {
                heap.swapAt(parent, worstChild)
                parent = worstChild
              } else {
                break
              }
            }
          }

          for offset in 0..<limit {
            heap.append(makeRecord(offset: offset))
          }
          for i in stride(from: limit / 2 - 1, through: 0, by: -1) {
            siftDown(i)
          }

          var worstIsBang = heap[0].weight == PrecedenceTable.bangWeight
          var worstTier = heap[0].tier
          var worstInLocationsBand = heap[0].inLocationsBand
          var worstWeight = heap[0].weight
          var worstScore = heap[0].score

          for offset in limit..<count {
            let item = scoredBase[offset]
            let cPtr = poolBase.advanced(by: item.index)
            let unprepared = cPtr.pointee.sortKey.isEmpty
            let isBang =
              unprepared
              ? (cPtr.pointee.kind == bangKind)
              : cPtr.pointee.normalizedScoringFields.isBang
            if !isBang, worstIsBang { continue }
            let tier = item.tier
            if isBang == worstIsBang, tier < worstTier { continue }

            let fallbackLocation =
              unprepared
              ? cPtr.pointee.isLocation
              : cPtr.pointee.normalizedScoringFields.isLocation
            let lowered =
              cPtr.pointee.loweredSource.isEmpty
              ? cPtr.pointee.source.lowercased()
              : cPtr.pointee.loweredSource
            let resolved = resolveSource(lowered: lowered)
            let inLocationsBand = precedence.isLocationSource(
              resolved: resolved, fallbackLocation: fallbackLocation)
            if isBang == worstIsBang, tier == worstTier,
              !inLocationsBand, worstInLocationsBand
            {
              continue
            }

            let alive =
              unprepared
              ? isAlive(cPtr.pointee)
              : cPtr.pointee.normalizedScoringFields.isAlive
            let fallbackApp =
              unprepared
              ? (cPtr.pointee.kind == .app)
              : cPtr.pointee.normalizedScoringFields.isApp
            let weight = precedence.weight(
              resolved: resolved, isBang: isBang, alive: alive,
              fallbackLocation: fallbackLocation, fallbackApp: fallbackApp)
            let score = item.score
            if isBang == worstIsBang, tier == worstTier,
              inLocationsBand == worstInLocationsBand
            {
              if weight < worstWeight { continue }
              if weight == worstWeight, score < worstScore { continue }
            }

            let priority =
              unprepared
              ? cPtr.pointee.priority
              : cPtr.pointee.normalizedScoringFields.priority
            let key = unprepared ? fallbackSortKey(cPtr.pointee) : cPtr.pointee.sortKey
            let record = SortRecord(
              index: offset,
              score: score,
              tier: tier,
              inLocationsBand: inLocationsBand,
              weight: weight,
              priority: priority,
              alive: alive,
              order: cPtr.pointee.sourceOrder,
              key: key,
              sourceID: cPtr.pointee.sourceID)
            if recordPrecedes(record, heap[0]) {
              heap[0] = record
              siftDown(0)
              worstIsBang = heap[0].weight == PrecedenceTable.bangWeight
              worstTier = heap[0].tier
              worstInLocationsBand = heap[0].inLocationsBand
              worstWeight = heap[0].weight
              worstScore = heap[0].score
            }
          }

          heap.sort(by: recordPrecedes)
          return heap.map {
            let item = scoredBase[$0.index]
            return CandidateMatch(
              candidate: poolBase[item.index], score: item.score, tier: item.tier)
          }
        }

        var records: [SortRecord] = []
        records.reserveCapacity(count)
        for offset in 0..<count {
          records.append(makeRecord(offset: offset))
        }
        records.sort(by: recordPrecedes)
        return records.map {
          let item = scoredBase[$0.index]
          return CandidateMatch(
            candidate: poolBase[item.index], score: item.score, tier: item.tier)
        }
      }
    }
  }

  /// Live-ranker entry point: score a prepared pool against a normalized
  /// query. Applies the cheap presence-mask prefilter before the full
  /// scorer, and fans large pools (e.g. the ~2k emoji set) out across
  /// cores. Small pools stay sequential to dodge dispatch overhead.
  /// `score` is pure, so concurrent evaluation is safe.
  static func scoreMatches(
    pool: [Candidate],
    normalizedQuery: String,
    fuzzyScore: (String, String) -> Int?,
    allowParallel: Bool = true
  ) -> [CandidateMatch] {
    if normalizedQuery.isEmpty {
      return pool.map { CandidateMatch(candidate: $0, score: 0) }
    }
    let query = PreparedScoringQuery(normalizedQuery: normalizedQuery)
    return withPinnedQuery(query) { pinned in
      pool.withUnsafeBufferPointer { poolBuf in
        guard let poolBase = poolBuf.baseAddress else { return [] }
        let count = poolBuf.count
        let prefilter = query.prefilter
        if allowParallel, shouldParallelizeScoring(pool: pool, queryCount: query.queryCount) {
          nonisolated(unsafe) let safePoolBase = poolBase
          nonisolated(unsafe) let safePinned = pinned
          nonisolated(unsafe) let safeFuzzy = fuzzyScore
          let chunkCount = min(
            max(ProcessInfo.processInfo.activeProcessorCount, 4), (count + 127) / 128)
          let chunkSize = (count + chunkCount - 1) / chunkCount
          let buckets = [[ScoredIndex]](unsafeUninitializedCapacity: chunkCount) {
            buffer, initializedCount in
            nonisolated(unsafe) let base = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: chunkCount) { chunk in
              let start = chunk * chunkSize
              let end = min(start + chunkSize, count)
              var local: [ScoredIndex] = []
              if start < end {
                for index in start..<end {
                  let ptr = safePoolBase.advanced(by: index)
                  guard passesPrefilter(prefilter, candidateMask: ptr.pointee.scoringMask)
                  else { continue }
                  if let hit = evaluate(
                    pinned: safePinned, candidatePtr: ptr, fuzzyScore: safeFuzzy)
                  {
                    local.append(ScoredIndex(index: index, score: hit.score, tier: hit.tier))
                  }
                }
              }
              base.advanced(by: chunk).initialize(to: local)
            }
            initializedCount = chunkCount
          }
          var result: [CandidateMatch] = []
          result.reserveCapacity(buckets.reduce(0) { $0 + $1.count })
          for bucket in buckets {
            for item in bucket {
              result.append(
                CandidateMatch(
                  candidate: poolBase[item.index], score: item.score, tier: item.tier))
            }
          }
          return result
        }
        var result: [CandidateMatch] = []
        for index in 0..<count {
          let ptr = poolBase.advanced(by: index)
          guard passesPrefilter(prefilter, candidateMask: ptr.pointee.scoringMask) else {
            continue
          }
          if let hit = evaluate(pinned: pinned, candidatePtr: ptr, fuzzyScore: fuzzyScore) {
            result.append(CandidateMatch(candidate: ptr.pointee, score: hit.score, tier: hit.tier))
          }
        }
        return result
      }
    }
  }

  /// Decide whether scoring `pool` pays for `concurrentPerform`. Mixed bare
  /// pools start with `core.apps` and carry keyword/alias-heavy emojis later,
  /// so inspect beyond `pool.first` before falling back to the 600-row ceiling.
  static func shouldParallelizeScoring(pool: [Candidate], queryCount: Int) -> Bool {
    let count = pool.count
    if count < aliasedParallelScoreThreshold { return false }
    if count >= parallelScoreThreshold { return true }
    if queryCount >= 3 { return true }
    return pool.withUnsafeBufferPointer { buf in
      guard let base = buf.baseAddress else { return false }
      var heavyRows = 0
      for i in 0..<count {
        let p = base.advanced(by: i)
        if p.pointee.normalizedScoringFields.aliasMask != 0
          || p.pointee.normalizedScoringFields.keywordMask != 0
          || !p.pointee.normalizedScoringFields.aliases.isEmpty
          || !p.pointee.normalizedScoringFields.keywords.isEmpty
        {
          heavyRows += 1
          if heavyRows >= mixedPoolHeavyRowThreshold { return true }
        }
      }
      return false
    }
  }

  private static let parallelScoreThreshold = 600
  /// Rows with aliases (an emoji's shortcodes and keywords beside its long
  /// Unicode name) do more fuzzy-field work than ordinary location rows, even
  /// while the one/two-char word-start gate is active.
  private static let aliasedParallelScoreThreshold = 64
  private static let mixedPoolHeavyRowThreshold = 16

  static func isAlive(_ candidate: Candidate) -> Bool {
    candidate.pid != nil
  }

  /// Decorated record so each candidate's tier / band / weight fields are
  /// computed once, not on every comparator call. With ~2k tied emojis
  /// the comparator fires ~20k times; recomputing `source.lowercased()`
  /// and the fallback display title inside it dominated the cost.
  private struct SortRecord {
    var index: Int
    var score: Int
    /// How the query hit the row's own name; see `MatchTier`.
    var tier: MatchTier
    /// The row belongs to the top locations band (apps, tabs, terminals).
    /// Leads non-location sources (`contacts`, `bookmarks`, `windows`, …)
    /// inside the same match tier and for an empty query.
    var inLocationsBand: Bool
    /// Precedence weight from `PrecedenceTable`: source kind + manifest
    /// `sources[].priority` + `[flashlight.precedence]` override + alive
    /// bonus. Higher is better. Bangs carry the sentinel `bangWeight` so the
    /// comparator can fast-path the strict top band without a separate flag.
    var weight: Int
    /// Source-provided same-score nudge. This is deliberately below match
    /// quality and source precedence so salient rows never outrank a better
    /// textual match.
    var priority: FlashPriority
    var alive: Bool
    /// The source's own order (`Candidate.sourceOrder`), lowest first.
    var order: Int
    var key: String
    var sourceID: String
  }

  static func sortedMatches(
    _ matches: [CandidateMatch],
    precedence: PrecedenceTable = .default,
    limit: Int? = nil
  ) -> [CandidateMatch] {
    if let limit, limit <= 0 { return [] }
    guard !matches.isEmpty else { return [] }

    return matches.withUnsafeBufferPointer { matchesBuf in
      guard let matchesBase = matchesBuf.baseAddress else { return [] }
      let count = matchesBuf.count

      var hasLast = false
      var lastLowered = ""
      var lastResolved = PrecedenceTable.ResolvedSource(matchedWeight: nil, matchedKind: nil)
      var rankCache: [String: PrecedenceTable.ResolvedSource] = [:]

      @inline(__always)
      func resolveSource(lowered: String) -> PrecedenceTable.ResolvedSource {
        if hasLast, lowered == lastLowered {
          return lastResolved
        }
        let resolved: PrecedenceTable.ResolvedSource
        if let cached = rankCache[lowered] {
          resolved = cached
        } else {
          resolved = precedence.resolve(loweredSource: lowered)
          rankCache[lowered] = resolved
        }
        hasLast = true
        lastLowered = lowered
        lastResolved = resolved
        return resolved
      }

      @inline(__always)
      func makeRecord(offset: Int, matchPtr: UnsafePointer<CandidateMatch>) -> SortRecord {
        let unprepared = matchPtr.pointee.candidate.sortKey.isEmpty
        let isBang: Bool
        let alive: Bool
        let fallbackLocation: Bool
        let fallbackApp: Bool
        let priority: FlashPriority
        if unprepared {
          isBang = matchPtr.pointee.candidate.kind == bangKind
          alive = isAlive(matchPtr.pointee.candidate)
          fallbackLocation = matchPtr.pointee.candidate.isLocation
          fallbackApp = matchPtr.pointee.candidate.kind == .app
          priority = matchPtr.pointee.candidate.priority
        } else {
          isBang = matchPtr.pointee.candidate.normalizedScoringFields.isBang
          alive = matchPtr.pointee.candidate.normalizedScoringFields.isAlive
          fallbackLocation = matchPtr.pointee.candidate.normalizedScoringFields.isLocation
          fallbackApp = matchPtr.pointee.candidate.normalizedScoringFields.isApp
          priority = matchPtr.pointee.candidate.normalizedScoringFields.priority
        }
        let lowered =
          matchPtr.pointee.candidate.loweredSource.isEmpty
          ? matchPtr.pointee.candidate.source.lowercased()
          : matchPtr.pointee.candidate.loweredSource
        let resolved = resolveSource(lowered: lowered)
        let inLocationsBand = precedence.isLocationSource(
          resolved: resolved, fallbackLocation: fallbackLocation)
        let weight = precedence.weight(
          resolved: resolved, isBang: isBang, alive: alive,
          fallbackLocation: fallbackLocation, fallbackApp: fallbackApp)
        let key =
          unprepared
          ? fallbackSortKey(matchPtr.pointee.candidate) : matchPtr.pointee.candidate.sortKey
        return SortRecord(
          index: offset,
          score: matchPtr.pointee.score,
          tier: matchPtr.pointee.tier,
          inLocationsBand: inLocationsBand,
          weight: weight,
          priority: priority,
          alive: alive,
          order: matchPtr.pointee.candidate.sourceOrder,
          key: key,
          sourceID: matchPtr.pointee.candidate.sourceID)
      }

      if let limit, count > limit {
        // Stream directly into a bounded Top-K min-heap (worst kept record at
        // index 0) without materializing an M-element `[SortRecord]` array.
        var heap: [SortRecord] = []
        heap.reserveCapacity(limit)

        @inline(__always)
        func siftDown(_ start: Int) {
          var parent = start
          let heapCount = heap.count
          while true {
            let left = parent * 2 + 1
            if left >= heapCount { break }
            let right = left + 1
            var worstChild = left
            if right < heapCount, recordPrecedes(heap[left], heap[right]) {
              worstChild = right
            }
            if recordPrecedes(heap[parent], heap[worstChild]) {
              heap.swapAt(parent, worstChild)
              parent = worstChild
            } else {
              break
            }
          }
        }

        for offset in 0..<limit {
          heap.append(makeRecord(offset: offset, matchPtr: matchesBase.advanced(by: offset)))
        }
        for i in stride(from: limit / 2 - 1, through: 0, by: -1) {
          siftDown(i)
        }

        var worstIsBang = heap[0].weight == PrecedenceTable.bangWeight
        var worstTier = heap[0].tier
        var worstInLocationsBand = heap[0].inLocationsBand
        var worstWeight = heap[0].weight
        var worstScore = heap[0].score

        for offset in limit..<count {
          let matchPtr = matchesBase.advanced(by: offset)
          let unprepared = matchPtr.pointee.candidate.sortKey.isEmpty
          let isBang =
            unprepared
            ? (matchPtr.pointee.candidate.kind == bangKind)
            : matchPtr.pointee.candidate.normalizedScoringFields.isBang
          // Fast-reject before touching metadata, sortKey, or the precedence table.
          if !isBang, worstIsBang { continue }
          let tier = matchPtr.pointee.tier
          if isBang == worstIsBang, tier < worstTier { continue }

          let fallbackLocation =
            unprepared
            ? matchPtr.pointee.candidate.isLocation
            : matchPtr.pointee.candidate.normalizedScoringFields.isLocation
          let lowered =
            matchPtr.pointee.candidate.loweredSource.isEmpty
            ? matchPtr.pointee.candidate.source.lowercased()
            : matchPtr.pointee.candidate.loweredSource
          let resolved = resolveSource(lowered: lowered)
          let inLocationsBand = precedence.isLocationSource(
            resolved: resolved, fallbackLocation: fallbackLocation)
          if isBang == worstIsBang, tier == worstTier,
            !inLocationsBand, worstInLocationsBand
          {
            continue
          }

          let alive =
            unprepared
            ? isAlive(matchPtr.pointee.candidate)
            : matchPtr.pointee.candidate.normalizedScoringFields.isAlive
          let fallbackApp =
            unprepared
            ? (matchPtr.pointee.candidate.kind == .app)
            : matchPtr.pointee.candidate.normalizedScoringFields.isApp
          let weight = precedence.weight(
            resolved: resolved, isBang: isBang, alive: alive,
            fallbackLocation: fallbackLocation, fallbackApp: fallbackApp)
          let score = matchPtr.pointee.score
          if isBang == worstIsBang, tier == worstTier,
            inLocationsBand == worstInLocationsBand
          {
            if weight < worstWeight { continue }
            if weight == worstWeight, score < worstScore { continue }
          }

          let priority =
            unprepared
            ? matchPtr.pointee.candidate.priority
            : matchPtr.pointee.candidate.normalizedScoringFields.priority
          let key =
            unprepared
            ? fallbackSortKey(matchPtr.pointee.candidate) : matchPtr.pointee.candidate.sortKey
          let record = SortRecord(
            index: offset,
            score: score,
            tier: tier,
            inLocationsBand: inLocationsBand,
            weight: weight,
            priority: priority,
            alive: alive,
            order: matchPtr.pointee.candidate.sourceOrder,
            key: key,
            sourceID: matchPtr.pointee.candidate.sourceID)
          if recordPrecedes(record, heap[0]) {
            heap[0] = record
            siftDown(0)
            worstIsBang = heap[0].weight == PrecedenceTable.bangWeight
            worstTier = heap[0].tier
            worstInLocationsBand = heap[0].inLocationsBand
            worstWeight = heap[0].weight
            worstScore = heap[0].score
          }
        }

        heap.sort(by: recordPrecedes)
        return heap.map { matchesBase[$0.index] }
      }

      var records: [SortRecord] = []
      records.reserveCapacity(count)
      for offset in 0..<count {
        records.append(makeRecord(offset: offset, matchPtr: matchesBase.advanced(by: offset)))
      }
      records.sort(by: recordPrecedes)
      return records.map { matchesBase[$0.index] }
    }
  }

  static func displayAndIncrementalMatches(
    _ matches: [CandidateMatch],
    precedence: PrecedenceTable = .default,
    limit: Int
  ) -> (display: [CandidateMatch], incremental: [CandidateMatch]) {
    (
      display: sortedMatches(matches, precedence: precedence, limit: limit),
      incremental: matches
    )
  }

  private static func recordPrecedes(_ lhs: SortRecord, _ rhs: SortRecord) -> Bool {
    // Banded design, every band strict over the next:
    //
    // 1. Bangs (`!<token>`) carry the sentinel `bangWeight`. A user typing
    //    a registered bang has expressed an explicit dispatch intent; it
    //    surfaces above anything else regardless of how the fuzzy match
    //    would score.
    //
    // 2. Match tier: how the query hit the row's own name (exact > prefix >
    //    word > contains > secondary/fuzzy). An exact contact or tab title
    //    beats every partial app match; `mes` still puts Messages.app (prefix)
    //    above a tab or contact that merely contains "mes".
    //
    // 3. Locations band (apps, tabs, terminals) leads non-location sources
    //    within the same match tier and on an empty query.
    //
    // 4. Source precedence: the `PrecedenceTable` weight. Within one tier
    //    this is where bundled manifests and `[flashlight.precedence]` order
    //    tmux windows, running apps, tabs and installed apps.
    //
    // 5. Match score (fine-grained field tiers plus frecency), then the
    //    row's own `priority`, alive before dead, the source's own order
    //    (clipboard history newest first), and the stable key.
    let lhsIsBang = lhs.weight == PrecedenceTable.bangWeight
    let rhsIsBang = rhs.weight == PrecedenceTable.bangWeight
    if lhsIsBang != rhsIsBang { return lhsIsBang }
    if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
    if lhs.inLocationsBand != rhs.inLocationsBand { return lhs.inLocationsBand }
    if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
    if lhs.score != rhs.score { return lhs.score > rhs.score }
    if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
    if lhs.alive != rhs.alive { return lhs.alive }
    if lhs.order != rhs.order { return lhs.order < rhs.order }
    if lhs.key != rhs.key { return lhs.key < rhs.key }
    if lhs.sourceID != rhs.sourceID { return lhs.sourceID < rhs.sourceID }
    return lhs.index < rhs.index
  }

  /// Mirrors `Candidate.sortKey` for candidates that skipped `prepare`.
  private static func fallbackSortKey(_ candidate: Candidate) -> String {
    let display =
      candidate.displayTitle.isEmpty
      ? displayTitle(candidate) : candidate.displayTitle
    return [
      candidate.title.lowercased(),
      candidate.source.lowercased(),
      display.lowercased(),
      candidate.sourceID.lowercased(),
    ].joined(separator: "\u{1f}")
  }

  /// Source-precedence weight table built from registered source descriptors
  /// plus optional config overrides. Exact source names resolve in O(1) via
  /// `exactByPattern`; hierarchical sub-sources fall back to a longest-pattern
  /// scan and are cached per rank pass in `sortedMatches`.
  /// Higher weight = ranks earlier.
  struct PrecedenceTable: Sendable {
    private struct Entry: Sendable {
      var pattern: String
      /// `pattern + "."`, built once: the table is consulted per match per
      /// keystroke.
      var prefix: String
      var weight: Int
      /// Non-nil only for registry-declared sources. Override-only entries
      /// can change ranking weight, but cannot opt sources into the locations
      /// band.
      var kind: CandidateSourceKind?
      /// Non-nil only for registry-declared sources. `false` keeps rows out of
      /// bare (unscoped) flashlight results even after the source has been
      /// fetched into `finder.candidates` via an explicit scope or speculative
      /// preload.
      var defaultPool: Bool?
    }

    struct ResolvedSource: Sendable {
      var matchedWeight: Int?
      var matchedKind: CandidateSourceKind?
      var matchedDefaultPool: Bool?
    }

    private let entries: [Entry]
    private let exactByPattern: [String: ResolvedSource]
    public let aliveBonus: Int

    public init(
      sources: [CandidateSourceDescriptor],
      overrides: [String: Int],
      aliveBonus: Int
    ) {
      var records: [String: (weight: Int, kind: CandidateSourceKind?, defaultPool: Bool?)] = [:]
      for source in sources {
        let pattern = source.name.trimmed.lowercased()
        guard !pattern.isEmpty else { continue }
        records[pattern] = (
          Self.defaultWeight(for: source.kind) + source.priority.rankingWeight,
          source.kind,
          source.defaultPool
        )
      }
      for (pattern, weight) in overrides {
        let pattern = pattern.trimmed.lowercased()
        guard !pattern.isEmpty else { continue }
        if let existing = records[pattern] {
          records[pattern] = (weight, existing.kind, existing.defaultPool)
        } else {
          records[pattern] = (weight, nil, nil)
        }
      }
      let sorted = Self.sortedEntries(records)
      self.entries = sorted
      var exact: [String: ResolvedSource] = [:]
      exact.reserveCapacity(sorted.count)
      for entry in sorted {
        exact[entry.pattern] = Self.resolveLinear(entry.pattern, entries: sorted)
      }
      self.exactByPattern = exact
      self.aliveBonus = aliveBonus
    }

    func resolve(loweredSource lowered: String) -> ResolvedSource {
      if let hit = exactByPattern[lowered] { return hit }
      return Self.resolveLinear(lowered, entries: entries)
    }

    private static func resolveLinear(_ lowered: String, entries: [Entry]) -> ResolvedSource {
      var matchedWeight: Int?
      var matchedKind: CandidateSourceKind?
      var matchedDefaultPool: Bool?
      for entry in entries {
        guard lowered == entry.pattern || lowered.hasPrefix(entry.prefix) else { continue }
        if matchedWeight == nil { matchedWeight = entry.weight }
        if matchedKind == nil, let kind = entry.kind { matchedKind = kind }
        if matchedDefaultPool == nil, let defaultPool = entry.defaultPool {
          matchedDefaultPool = defaultPool
        }
        if matchedWeight != nil, matchedKind != nil, matchedDefaultPool != nil { break }
      }
      return ResolvedSource(
        matchedWeight: matchedWeight,
        matchedKind: matchedKind,
        matchedDefaultPool: matchedDefaultPool)
    }

    @inline(__always)
    func weight(
      resolved: ResolvedSource,
      isBang: Bool,
      alive: Bool,
      fallbackLocation: Bool,
      fallbackApp: Bool
    ) -> Int {
      if isBang { return Self.bangWeight }
      let resolvedBase =
        resolved.matchedWeight
        ?? Self.defaultWeight(for: (fallbackLocation || fallbackApp) ? .locations : .standard)
      return resolvedBase + (alive ? aliveBonus : 0)
    }

    @inline(__always)
    func isLocationSource(resolved: ResolvedSource, fallbackLocation: Bool) -> Bool {
      if let kind = resolved.matchedKind {
        return kind == .locations
      }
      return fallbackLocation
    }

    /// Compute the total precedence weight for a candidate. Bangs
    /// short-circuit to a sentinel max so they always lead the
    /// list; everything else is `base + (alive ? bonus : 0)`.
    public func weight(for candidate: Candidate) -> Int {
      if candidate.kind == bangKind { return Self.bangWeight }
      let resolved = resolve(loweredSource: Self.loweredSource(of: candidate))
      return weight(
        resolved: resolved, isBang: false, alive: candidate.pid != nil,
        fallbackLocation: candidate.isLocation, fallbackApp: candidate.kind == .app)
    }

    /// Top locations-band membership (apps, tabs, terminals). Leads
    /// non-location rows within the same match tier and on an empty query.
    public func isLocationSource(_ candidate: Candidate) -> Bool {
      let resolved = resolve(loweredSource: Self.loweredSource(of: candidate))
      return isLocationSource(resolved: resolved, fallbackLocation: candidate.isLocation)
    }

    /// Bare (unscoped) flashlight pool membership: excludes synthetic `!` bang
    /// and `@` completion rows as well as any source whose descriptor declares
    /// `defaultPool == false` (such as `@emojis`, `@menus`, and bang catalogs).
    public func isDefaultFlashlightSource(_ candidate: Candidate) -> Bool {
      guard candidate.kind != bangKind && candidate.kind != sourceKind else { return false }
      let resolved = resolve(loweredSource: Self.loweredSource(of: candidate))
      return resolved.matchedDefaultPool ?? true
    }

    /// Sentinel ceiling reserved for bang rows so the comparator
    /// can detect them without a separate boolean. Far above any
    /// reasonable user-configured weight.
    public static let bangWeight = Int.max

    /// Fallback used by tests and any code path that scores candidates without
    /// going through the live registry. This still derives from semantic
    /// candidate kinds, not source-name tables.
    public static let `default` = PrecedenceTable(
      sources: [],
      overrides: [:],
      aliveBonus: 10)

    /// The prepared lowercase source, or the lowercasing for an unprepared row.
    private static func loweredSource(of candidate: Candidate) -> String {
      candidate.loweredSource.isEmpty ? candidate.source.lowercased() : candidate.loweredSource
    }

    private static func sortedEntries(
      _ records: [String: (weight: Int, kind: CandidateSourceKind?, defaultPool: Bool?)]
    ) -> [Entry] {
      records
        .map {
          Entry(
            pattern: $0.key,
            prefix: $0.key + ".",
            weight: $0.value.weight,
            kind: $0.value.kind,
            defaultPool: $0.value.defaultPool)
        }
        .sorted { lhs, rhs in
          if lhs.pattern.count != rhs.pattern.count {
            return lhs.pattern.count > rhs.pattern.count
          }
          return lhs.pattern < rhs.pattern  // deterministic tie-break for equal-length patterns
        }
    }

    private static func defaultWeight(for kind: CandidateSourceKind) -> Int {
      switch kind {
      case .locations:
        return 50
      case .standard:
        return 0
      }
    }

    private static func fallbackSourceKind(for candidate: Candidate) -> CandidateSourceKind {
      if candidate.isLocation { return .locations }
      switch candidate.kind {
      case .app:
        return .locations
      case .plugin:
        return .standard
      }
    }
  }

  /// A place a plugin lists (a browser tab, a tmux window). Apps are
  /// locations too, but Flash feeds them itself and shows only their name.
  private static func isPluginLocation(_ candidate: Candidate) -> Bool {
    candidate.entity == .location && candidate.kind != .app
  }

  /// `[source] title · detail`: a plugin location's detail tells it from
  /// the places named like it, and is its URL, else its subtitle. Every
  /// such row joins with `·` (`Gmail · https://mail.google.com/`,
  /// `scratch:2 flash · claude · ~/workspace/...`), so the list reads with
  /// one rhythm whatever fed it.
  private static func locationDisplayTitle(_ candidate: Candidate) -> String {
    let title = candidate.title.trimmed
    let url = candidate.url?.absoluteString ?? ""
    let detail = url.isEmpty ? candidate.subtitle.trimmed : url
    let name: String
    if title.isEmpty || title == detail {
      name = detail.isEmpty ? title : detail
    } else if detail.isEmpty {
      name = title
    } else {
      name = "\(title) · \(detail)"
    }
    return displayTitle(source: candidate.source, name: name)
  }

  private static func searchText(_ candidate: Candidate) -> String {
    "\(candidate.source) \(candidate.title) \(secondarySearchText(candidate)) \(candidate.searchAliases)"
  }

  /// A bang's searchable text: its trigger, site and aliases, without the
  /// source label every bang shares.
  private static func bangSearchText(_ candidate: Candidate) -> String {
    "\(candidate.title) \(secondarySearchText(candidate)) \(candidate.searchAliases)"
  }

  private static func secondarySearchText(_ candidate: Candidate) -> String {
    "\(candidate.subtitle) \(urlSearchText(candidate)) \(titleDomainAliases(candidate))"
  }

  private static func urlSearchText(_ candidate: Candidate) -> String {
    guard let url = candidate.url else { return "" }
    if candidate.kind == .app, url.isFileURL {
      let appName = url.deletingPathExtension().lastPathComponent
      return "\(appName) \(candidate.bundleIdentifier)"
    }
    return url.isFileURL ? url.path : url.absoluteString
  }

  /// A plugin location with a web address is also found by its title words
  /// under that address's top-level domain: `gmail.com` finds the tab
  /// titled Gmail at `mail.google.com`.
  private static func titleDomainAliases(_ candidate: Candidate) -> String {
    guard
      isPluginLocation(candidate),
      let url = candidate.url,
      let host = url.host
    else { return "" }
    let parts = host.split(separator: ".")
    guard let suffix = parts.last, suffix.count >= 2 else { return "" }
    let separators = CharacterSet.alphanumerics.inverted
    let tokens = candidate.title
      .components(separatedBy: separators)
      .map { $0.trimmed }
      .filter { !$0.isEmpty }
    return tokens.map { "\($0).\(suffix)" }.joined(separator: " ")
  }

  /// Score one pre-normalized field and report the coarse tier of the hit.
  /// Used by the live ranking path.
  ///
  /// The tier is the primary sort key in `sortedMatches` (with registered
  /// `!<bang>` candidates pinned above everything else) when the field is
  /// the row's own name. The motivating case: typing `mes` must surface the
  /// `Messages` app (full-string prefix on the app name) ahead of a browser
  /// tab that happens to contain `mes` somewhere — and typing a tab's exact
  /// title must surface that tab above every partial app match.
  ///
  /// Tier layout:
  ///   - Equal              base + 5000  `.exact`
  ///   - String prefix      base + 3000  `.prefix`   ("messages" matches `mes`)
  ///   - Word prefix        base + 1500  `.word`     ("iOS Messages" matches `mes`)
  ///   - Substring          base +  800  `.contains`
  ///   - Fuzzy              base +  500 max  `.none`
  private static func fieldMatch(
    query: String,
    queryUTF8: [UInt8]?,
    normalized: String,
    base: Int,
    fuzzyScore: (String, String) -> Int?
  ) -> (score: Int, tier: MatchTier)? {
    guard !normalized.isEmpty else { return nil }
    if let queryUTF8, !queryUTF8.isEmpty,
      let fast = normalized.utf8.withContiguousStorageIfAvailable({
        bytes -> ((score: Int, tier: MatchTier)?)? in
        guard bytes.allSatisfy({ $0 < 128 && $0 != 13 }) else { return nil }
        return .some(
          queryUTF8.withUnsafeBufferPointer { qBuf in
            asciiFieldExactOrSubstring(query: qBuf, normalized: bytes, base: base)
          })
      }),
      let resolved = fast
    {
      if let hit = resolved { return hit }
      guard let fuzzy = fuzzyScore(query, normalized) else { return nil }
      return (base + min(500, fuzzy), .none)
    }
    if normalized == query { return (base + 5_000, .exact) }
    if normalized.hasPrefix(query) {
      return (base + 3_000 - min(500, normalized.count - query.count), .prefix)
    }
    if hasWordPrefix(normalized: normalized, query: query) {
      return (base + 1_500 - min(300, normalized.count - query.count), .word)
    }
    if let range = normalized.range(of: query) {
      let offset = normalized.distance(from: normalized.startIndex, to: range.lowerBound)
      return (
        base + 800 - min(300, offset * 4) - min(120, normalized.count - query.count), .contains
      )
    }
    guard let fuzzy = fuzzyScore(query, normalized) else { return nil }
    return (base + min(500, fuzzy), .none)
  }

  /// Single-pass ASCII exact / prefix / word-prefix / substring check. Avoids
  /// Foundation `NSString` bridging (`range(of:)`) and `Set<Character>` hashing
  /// while keeping exact parity with `fieldMatch`.
  private static func asciiFieldExactOrSubstring(
    query: UnsafeBufferPointer<UInt8>,
    normalized: UnsafeBufferPointer<UInt8>,
    base: Int
  ) -> (score: Int, tier: MatchTier)? {
    let qCount = query.count
    let nCount = normalized.count
    guard qCount > 0, qCount <= nCount else { return nil }
    let nBase = normalized.baseAddress!
    let qBase = query.baseAddress!
    let first = qBase[0]
    if nBase[0] == first {
      var matched = true
      var j = 1
      while j < qCount {
        if nBase[j] != qBase[j] {
          matched = false
          break
        }
        j += 1
      }
      if matched {
        if nCount == qCount {
          return (base + 5_000, .exact)
        }
        return (base + 3_000 - min(500, nCount - qCount), .prefix)
      }
    }
    var firstContains = -1
    let limit = nCount - qCount
    var i = 1
    while i <= limit {
      if nBase[i] == first {
        var matched = true
        var j = 1
        while j < qCount {
          if nBase[i + j] != qBase[j] {
            matched = false
            break
          }
          j += 1
        }
        if matched {
          if isASCIIWordBoundary(nBase[i - 1]) {
            return (base + 1_500 - min(300, nCount - qCount), .word)
          }
          if firstContains < 0 {
            firstContains = i
          }
        }
      }
      i += 1
    }
    if firstContains >= 0 {
      return (
        base + 800 - min(300, firstContains * 4) - min(120, nCount - qCount), .contains
      )
    }
    return nil
  }

  @inline(__always)
  private static func isASCIIWordBoundary(_ byte: UInt8) -> Bool {
    switch byte {
    case 32, 9, 45, 95, 47, 46, 58, 40, 41, 91, 93: return true
    default: return false
    }
  }

  /// Score one normalized semantic keyword phrase on `.keyword`. Exact,
  /// prefix, and interior word-prefix hits qualify; mid-word substrings are
  /// ignored so semantic tags never produce false hits like `unhappy` for
  /// `happy` or `breakfast` for `fast`.
  private static func keywordMatch(
    query: String,
    queryUTF8: [UInt8]?,
    normalized: String
  ) -> (score: Int, tier: MatchTier)? {
    guard !normalized.isEmpty else { return nil }
    let base = 9_000
    if let queryUTF8, !queryUTF8.isEmpty,
      let fast = normalized.utf8.withContiguousStorageIfAvailable({
        bytes -> ((score: Int, tier: MatchTier)?)? in
        guard bytes.allSatisfy({ $0 < 128 && $0 != 13 }) else { return nil }
        return .some(
          queryUTF8.withUnsafeBufferPointer { qBuf in
            asciiKeywordMatch(query: qBuf, normalized: bytes, base: base)
          })
      }),
      let resolved = fast
    {
      return resolved
    }
    if normalized == query { return (base + 5_000, .keyword) }
    if normalized.hasPrefix(query) {
      return (base + 3_000 - min(500, normalized.count - query.count), .keyword)
    }
    if hasWordPrefix(normalized: normalized, query: query) {
      return (base + 1_500 - min(300, normalized.count - query.count), .keyword)
    }
    return nil
  }

  private static func asciiKeywordMatch(
    query: UnsafeBufferPointer<UInt8>,
    normalized: UnsafeBufferPointer<UInt8>,
    base: Int
  ) -> (score: Int, tier: MatchTier)? {
    let qCount = query.count
    let nCount = normalized.count
    guard qCount > 0, qCount <= nCount else { return nil }
    let nBase = normalized.baseAddress!
    let qBase = query.baseAddress!
    let first = qBase[0]
    if nBase[0] == first {
      var matched = true
      var j = 1
      while j < qCount {
        if nBase[j] != qBase[j] {
          matched = false
          break
        }
        j += 1
      }
      if matched {
        if nCount == qCount {
          return (base + 5_000, .keyword)
        }
        return (base + 3_000 - min(500, nCount - qCount), .keyword)
      }
    }
    let limit = nCount - qCount
    var i = 1
    while i <= limit {
      if isASCIIWordBoundary(nBase[i - 1]), nBase[i] == first {
        var matched = true
        var j = 1
        while j < qCount {
          if nBase[i + j] != qBase[j] {
            matched = false
            break
          }
          j += 1
        }
        if matched {
          return (base + 1_500 - min(300, nCount - qCount), .keyword)
        }
      }
      i += 1
    }
    return nil
  }

  /// Naming a source is a deliberate hit on all of its rows: typing `tmux`
  /// ranks every `tmux.windows` row in the `.exact` tier, so the source's
  /// precedence weight orders them against other exact hits. The score stays
  /// just below an exact title so `firefox` opens Firefox.app first and lists
  /// its tabs right after, and an app named `Finder` beats a hypothetical
  /// source literally named `finder`.
  private static func sourceMatch(
    query: String,
    queryUTF8: [UInt8]?,
    normalizedSource: String,
    fuzzyScore: (String, String) -> Int?
  ) -> (score: Int, tier: MatchTier)? {
    guard !normalizedSource.isEmpty else { return nil }
    if normalizedSource == query { return (14_900, .exact) }
    if let space = normalizedSource.firstIndex(of: " "), normalizedSource[..<space] == query {
      return (14_950 - min(300, normalizedSource.count - query.count), .exact)
    }
    return fieldMatch(
      query: query,
      queryUTF8: queryUTF8,
      normalized: normalizedSource,
      base: 8_000,
      fuzzyScore: fuzzyScore
    ).map { ($0.score, .none) }
  }

  /// True when `query` starts at the head of some word inside
  /// `normalized` — but not at offset 0 (that's the `hasPrefix` tier
  /// above). Word boundaries are the common app-name / URL
  /// punctuation: whitespace, `-`, `_`, `/`, `.`, `:`, parentheses.
  private static func hasWordPrefix(normalized: String, query: String) -> Bool {
    guard !query.isEmpty else { return false }
    var afterBoundary = false
    var idx = normalized.startIndex
    while idx < normalized.endIndex {
      if afterBoundary,
        normalized[idx...].hasPrefix(query)
      {
        return true
      }
      afterBoundary = wordBoundaryCharacters.contains(normalized[idx])
      idx = normalized.index(after: idx)
    }
    return false
  }

  private static let wordBoundaryCharacters: Set<Character> = [
    " ", "\t", "-", "_", "/", ".", ":", "(", ")", "[", "]",
  ]

  static func mergeAppCandidates(
    running: [Candidate],
    installed: [Candidate]
  ) -> [Candidate] {
    var byIdentifier: [String: Candidate] = [:]
    var byPath: [String: Candidate] = [:]

    for candidate in running {
      if !candidate.bundleIdentifier.isEmpty {
        byIdentifier[candidate.bundleIdentifier] = candidate
      } else if let path = candidate.url?.path {
        byPath[path] = candidate
      }
    }

    for candidate in installed {
      if !candidate.bundleIdentifier.isEmpty {
        if byIdentifier[candidate.bundleIdentifier]?.pid == nil {
          byIdentifier[candidate.bundleIdentifier] = candidate
        }
      } else if let path = candidate.url?.path {
        byPath[path] = candidate
      }
    }

    return (Array(byIdentifier.values) + Array(byPath.values)).sorted { lhs, rhs in
      lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
    }
  }
}

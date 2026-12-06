import FlashCore
import Foundation

/// Pure JIT speculative preloading resolver for in-progress `@<type>` and
/// `!<bang>` tokens.
///
/// Triggers background pre-warming as soon as the user is within 1 character
/// of completing a bound bang or resource type (e.g. `!pkil` → `!pkill`,
/// `@menu` → `@menus`), or has typed a unique prefix (e.g. `@m` → `@menus`,
/// `!pk` → `!pkill`), so confirming with `<space>` or `<tab>` delivers cached
/// or in-flight-coalesced rows immediately.
///
/// Works identically for core bangs/sources and plugin bangs/sources: both
/// contribute `(token, scope)` pairs and registered resource types to the exact
/// same resolver.
enum SpeculativePreloadResolver {
  /// Resolve every `SourceScope` that should begin speculative preloading for
  /// the user's current in-progress `@<partial>` or `!<partial>` token.
  static func scopesToPreload(
    sourceCompletionToken: String?,
    bangCompletionToken: String?,
    registeredTypes: [String],
    boundBangs: [(token: String, scope: SourceScope)]
  ) -> [SourceScope] {
    var result: [SourceScope] = []
    var seen = Set<String>()

    func appendUnique(_ scope: SourceScope) {
      if seen.insert(scope.signature).inserted {
        result.append(scope)
      }
    }

    if let rawSource = sourceCompletionToken?.trimmed.lowercased(), !rawSource.isEmpty {
      let matchingTypes = registeredTypes.filter { $0.hasPrefix(rawSource) }
      if matchingTypes.count == 1, let only = matchingTypes.first {
        appendUnique(.type(only))
      } else {
        for type in matchingTypes where type.count - rawSource.count <= 1 {
          appendUnique(.type(type))
        }
      }
    }

    if let rawBang = bangCompletionToken?.trimmed.lowercased(), !rawBang.isEmpty {
      let matchingBangs = boundBangs.filter { $0.token.hasPrefix(rawBang) }
      if matchingBangs.count == 1, let only = matchingBangs.first {
        // Preload on exact match, within 1 char of end, or a 2+ char unique
        // prefix (so `!pk` already starts warming `!pkill`, while a single `!p`
        // waits so ordinary search bangs like `!python` do not trigger live work).
        if only.token.count - rawBang.count <= 1 || rawBang.count >= 2 {
          appendUnique(only.scope)
        }
      } else {
        for bang in matchingBangs {
          if bang.token == rawBang {
            appendUnique(bang.scope)
          } else if bang.token.count >= 2,
            rawBang.count >= max(1, bang.token.count - 1),
            bang.token.count - rawBang.count <= 1
          {
            // Avoid firing 2-char bangs (`!fh`, `!fb`) on a 1-char token when
            // another exact 1-char bang (`!f`) matches, unless 2+ chars typed
            // or no exact 1-char bang matches.
            if rawBang.count >= 2 || !matchingBangs.contains(where: { $0.token == rawBang }) {
              appendUnique(bang.scope)
            }
          }
        }
      }
    }

    return result
  }
}

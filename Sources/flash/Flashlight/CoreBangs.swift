import FlashCore
import Foundation

/// A flashlight bang Flash itself owns: once `!<token> ` is confirmed, a
/// scoped bang swaps the pool to `scope`'s rows for the rest of the query,
/// exactly as if the user had typed `@<type>`, while an unscoped bang
/// locks the prompt (and may bypass the initial gather barrier).
struct CoreBang: Equatable, Sendable {
  let token: String
  let description: String
  let scope: SourceScope?
  let icon: CandidateIcon?
  let bypassesInitialBarrier: Bool

  init(
    token: String,
    description: String,
    scope: SourceScope?,
    icon: CandidateIcon? = nil,
    bypassesInitialBarrier: Bool = false
  ) {
    self.token = token
    self.description = description
    self.scope = scope
    self.icon = icon
    self.bypassesInitialBarrier = bypassesInitialBarrier
  }
}

/// Core bangs take precedence over every plugin bang, and a plugin declaring
/// one of these tokens fails to load.
enum CoreBangs {
  static let all: [CoreBang] = [FileSearchSource.bang]

  static func bang(token: String) -> CoreBang? {
    let token = token.lowercased()
    return all.first { $0.token == token }
  }

  /// Synthetic `!<token>` rows for the bang list, shaped like plugin bangs.
  static var candidates: [Candidate] {
    all.map { bang in
      Candidate(
        kind: CandidateFinder.bangKind,
        sourceID: "bang:core",
        source: "bang",
        title: "!\(bang.token)",
        subtitle: bang.description,
        sourcePayload: bang.token,
        icon: bang.icon)
    }
  }
}

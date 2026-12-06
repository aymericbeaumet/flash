/// Live rows belong to one exact query, independently of the warm session
/// catalog. The token survives background preparation through publication.
struct CandidateLiveQuery<Row> {
  struct Query: Equatable {
    let filter: String
    let text: String
    let sourceIDs: [String]
  }

  struct Token: Equatable {
    fileprivate let generation: UInt64
  }

  private var generation: UInt64 = 0
  private(set) var revision: UInt64 = 0
  private(set) var query: Query?
  private var snapshots: [String: [Row]] = [:]

  var rows: [Row] { snapshots.keys.sorted().flatMap { snapshots[$0] ?? [] } }

  mutating func begin(_ next: Query) -> Token? {
    guard query != next else { return nil }
    let sameScope =
      query?.filter == next.filter
      && query?.sourceIDs == next.sourceIDs
    generation &+= 1
    // Stale-while-revalidate for per-query live sources (`@files`, `!f`):
    // when refining non-empty text within the same scope, keep the previous
    // rows on screen for 0 ms local filtering until the newer reply replaces
    // them. Clear immediately when switching scopes or erasing to empty text.
    if !snapshots.isEmpty, !sameScope || next.text.isEmpty {
      revision &+= 1
      snapshots.removeAll()
    }
    query = next
    return Token(generation: generation)
  }

  /// A new token for the same query, for pulling its sources again: replies
  /// to earlier tokens are dropped, and the rows already received stay until
  /// a newer reply replaces them.
  mutating func renew() -> Token? {
    guard query != nil else { return nil }
    generation &+= 1
    return Token(generation: generation)
  }

  mutating func cancel() {
    guard query != nil else { return }
    generation &+= 1
    if !snapshots.isEmpty {
      revision &+= 1
      snapshots.removeAll()
    }
    query = nil
  }

  func isCurrent(_ token: Token) -> Bool { query != nil && token.generation == generation }

  @discardableResult
  mutating func receive(_ rows: [Row], sourceID: String, token: Token) -> Bool {
    guard isCurrent(token), query?.sourceIDs.contains(sourceID) == true else { return false }
    snapshots[sourceID] = rows
    revision &+= 1
    return true
  }
}

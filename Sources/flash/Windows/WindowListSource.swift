import AppKit
import FlashCore
import Foundation

/// `@windows`: every window the window switcher knows, as a live flashlight
/// source searched by title and app name. Rows come from the switcher's
/// in-memory catalog on main, most recently focused first with the window
/// you are in last, so a query never asks an app or WindowServer anything;
/// selecting one focuses it the way `window switch` does.
final class WindowListSource: FlashSource {
  static let label = "windows.windows"
  static let sourceID = "core.windows"
  let identifier = WindowListSource.sourceID
  let displayName = WindowListSource.sourceID
  let priority = 40
  var capabilities: FlashSourceCapabilities { [.candidates] }
  var servesLiveCandidates: Bool { true }
  /// The rows are the catalog's, whatever is typed: pulled once per scope.
  var liveCandidatesDependOnText: Bool { false }
  var immediateCandidatesAreAuthoritative: Bool { true }
  var candidateSourceDescriptors: [CandidateSourceDescriptor] {
    [
      CandidateSourceDescriptor(
        name: Self.label, type: "windows", live: .perScope, preserveOrder: true)
    ]
  }

  /// One cataloged window as a row shows it.
  struct Row: Equatable {
    let key: WindowLayoutManager.WindowKey
    let title: String
    let app: String
    let badge: String?
  }

  typealias Rows = () -> (rows: [Row], current: WindowLayoutManager.WindowKey?)

  private let rows: Rows
  private let focus: (WindowLayoutManager.WindowKey) -> Void
  /// The windows the last pull listed, by row payload. Main-confined.
  private var listed: [String: WindowLayoutManager.WindowKey] = [:]
  /// Last prepared snapshot keyed by `(rows, current)` so opening Flashlight
  /// and typing `@windows ` skip re-preparing unchanged window lists.
  private var cachedSnapshot:
    (
      rows: [Row],
      current: WindowLayoutManager.WindowKey?,
      candidates: [Candidate],
      keys: [String: WindowLayoutManager.WindowKey]
    )?

  /// `rows` and `focus` run on main.
  init(rows: @escaping Rows, focus: @escaping (WindowLayoutManager.WindowKey) -> Void) {
    self.rows = rows
    self.focus = focus
  }

  func supports(_ context: AppContext) -> Bool { false }
  func discover(in context: AppContext) throws -> [JumpTarget] { [] }

  private func preparedCandidates() -> [Candidate] {
    let read = rows()
    if let cached = cachedSnapshot,
      cached.current == read.current,
      cached.rows == read.rows
    {
      listed = cached.keys
      return cached.candidates
    }
    let built = Self.candidates(read.rows, current: read.current)
    listed = built.keys
    cachedSnapshot = (
      rows: read.rows, current: read.current, candidates: built.candidates, keys: built.keys
    )
    return built.candidates
  }

  func immediateCandidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) -> [Candidate]? {
    _ = environment
    _ = scope
    guard Thread.isMainThread else { return nil }
    return preparedCandidates()
  }

  func liveCandidates(
    matching text: String,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    completion: @escaping ([Candidate]) -> Void
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return completion([]) }
      completion(self.preparedCandidates())
    }
  }

  func resolveCandidate(
    _ candidate: Candidate,
    in environment: FlashSourceEnvironment,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self, let payload = candidate.sourcePayload, let key = self.listed[payload]
      else { return completion(.unresolved) }
      // The flashlight settles first; the window then comes forward, which
      // activates its app.
      completion(.resolved(pid: nil))
      self.focus(key)
    }
  }

  /// The rows in the order the flashlight shows them for an empty query, and
  /// the window each row's payload names. A window without a title shows its
  /// app's name; the app's name is always a search alias.
  static func candidates(_ rows: [Row], current: WindowLayoutManager.WindowKey?)
    -> (candidates: [Candidate], keys: [String: WindowLayoutManager.WindowKey])
  {
    var candidates: [Candidate] = []
    var keys: [String: WindowLayoutManager.WindowKey] = [:]
    candidates.reserveCapacity(rows.count)
    for (index, row) in rows.enumerated() {
      let payload = "\(row.key.pid):\(index)"
      keys[payload] = row.key
      let subtitle = [row.app, row.badge].compactMap { $0 }.joined(separator: " · ")
      var candidate = Candidate(
        kind: .plugin("window"), sourceID: sourceID, source: label, pid: row.key.pid,
        title: row.title.isEmpty ? row.app : row.title, subtitle: subtitle,
        sourcePayload: payload, searchAliases: row.app)
      // The window you are in is the one you least want: last.
      candidate.sourceOrder = row.key == current ? rows.count : index
      candidates.append(CandidateFinder.prepare(candidate))
    }
    return (candidates, keys)
  }
}

import AppKit
import FlashCore
import Foundation

/// `@clipboard` / `!clip` core source for Vim named registers (`clipboard.registers`).
/// Clipboard history (`clipboard.pinned`, `clipboard.history`) and the `!clip` bang
/// live in the sandboxed `clipboard` plugin; named registers stay in core alongside
/// `RegisterStore` and share the `"clipboard"` resource type at `.low` priority.
final class RegisterFlashlightSource: FlashSource {
  static let sourceID = "core.registers"
  static let registersLabel = "clipboard.registers"
  static let registerKind = CandidateKind.plugin("clipboard_register")
  private static let titleLimit = 80
  private static let excerptLimit = 120

  private let registers: () -> [RegisterStore.Entry]
  private let deliver: ((Candidate, ClipboardRowDelivery, pid_t?) -> Void)?
  private var cachedInput: [RegisterStore.Entry] = []
  private var cachedRows: [Candidate] = []

  init(
    registers: @escaping () -> [RegisterStore.Entry],
    deliver: ((Candidate, ClipboardRowDelivery, pid_t?) -> Void)? = nil
  ) {
    self.registers = registers
    self.deliver = deliver
  }

  let identifier = RegisterFlashlightSource.sourceID
  let displayName = RegisterFlashlightSource.sourceID
  let priority = 35
  var capabilities: FlashSourceCapabilities { [.candidates] }
  var servesLiveCandidates: Bool { true }
  var liveCandidatesDependOnText: Bool { false }
  var immediateCandidatesAreAuthoritative: Bool { true }
  var candidateSourceDescriptors: [CandidateSourceDescriptor] {
    [
      CandidateSourceDescriptor(
        name: Self.registersLabel, type: "clipboard", priority: .low,
        live: .perScope, defaultPool: false, preserveOrder: true, frecency: false)
    ]
  }

  func supports(_ context: AppContext) -> Bool { false }
  func discover(in context: AppContext) throws -> [JumpTarget] { [] }

  func rows() -> [Candidate] {
    let current = registers()
    if current != cachedInput {
      cachedInput = current
      cachedRows = Self.registerRows(current)
    }
    return cachedRows
  }

  func immediateCandidates(
    in environment: FlashSourceEnvironment,
    scope: CandidateScope
  ) -> [Candidate]? {
    _ = (environment, scope)
    guard Thread.isMainThread else { return nil }
    return rows()
  }

  func liveCandidates(
    matching text: String,
    in environment: FlashSourceEnvironment,
    scope: CandidateScope,
    completion: @escaping ([Candidate]) -> Void
  ) {
    _ = (text, environment, scope)
    nonisolated(unsafe) let completion = completion
    nonisolated(unsafe) let me = self
    DispatchQueue.main.async { completion(me.rows()) }
  }

  func resolveCandidate(
    _ candidate: Candidate,
    request: CandidateResolutionRequest,
    in environment: FlashSourceEnvironment,
    completion: @escaping (CandidateResolution) -> Void
  ) {
    _ = environment
    guard let deliver else {
      nonisolated(unsafe) let completion = completion
      DispatchQueue.main.async { completion(.unresolved) }
      return
    }
    let delivery = ClipboardRowDelivery(request.variant)
    let targetPID = request.targetPID
    if Thread.isMainThread {
      deliver(candidate, delivery, targetPID)
      completion(.resolved(pid: nil))
    } else {
      nonisolated(unsafe) let deliver = deliver
      nonisolated(unsafe) let completion = completion
      DispatchQueue.main.async {
        deliver(candidate, delivery, targetPID)
        completion(.resolved(pid: nil))
      }
    }
  }

  static func registerRows(_ entries: [RegisterStore.Entry]) -> [Candidate] {
    entries.enumerated().map { index, entry in
      let line = firstLine(entry.text)
      var row = Candidate(
        kind: registerKind, sourceID: sourceID, source: registersLabel,
        title: line.isEmpty ? "\"\(entry.name)" : "\"\(entry.name) \(line)",
        subtitle: excerpt(entry.text), sourcePayload: entry.name, finishesCommand: true)
      row.sourceOrder = index
      return CandidateFinder.prepare(row)
    }
  }

  private static func firstLine(_ text: String) -> String {
    for line in text.prefix(titleLimit * 8).split(whereSeparator: \.isNewline) {
      let collapsed = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      guard !collapsed.isEmpty else { continue }
      return collapsed.count <= titleLimit
        ? collapsed : String(collapsed.prefix(titleLimit - 1)) + "…"
    }
    return ""
  }

  private static func excerpt(_ text: String) -> String {
    let collapsed = text.prefix(excerptLimit * 4).split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    return String(collapsed.prefix(excerptLimit))
  }
}

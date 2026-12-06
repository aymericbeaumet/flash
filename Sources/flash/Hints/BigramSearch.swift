import FlashCore
import FlashProviders
import Foundation

/// Owns one bigram walk. The corpus stays on `axQueue`; main only sees a
/// generation and, once the query is one character, the matches.
///
/// `invalidate` bumps the generation and queues the wipe. It does not wait on
/// the queue: the keyboard loop must not block behind the walk. `start` is
/// queued after that wipe, so a replaced session cannot present the previous
/// window's text. A plugin's text grid arrives later, off the queue; its
/// reply hops back on and is dropped unless its generation is still current.
/// `@unchecked Sendable`: `generation` is guarded by `lock` and all other
/// mutable state is confined to `queue`.
final class BigramSearch: @unchecked Sendable {
  struct Result: Sendable {
    let generation: UInt64
    let query: String
    let isWordStarts: Bool
    let targets: [JumpTarget]
    let runCount: Int
    let bundleIdentifier: String
    /// The focused window when the walk started. The status bar on its screen
    /// joins the matches, the same screen `f` uses.
    let windowFrame: CGRect
  }

  private enum Request: Equatable {
    case none
    case character(String)
    case wordStarts
  }

  /// Asks for the text grid of a context; the reply may come on any queue,
  /// exactly once.
  typealias TextGridRequest = (AppContext, @escaping (PluginTextGrid?) -> Void) -> Void

  private let queue: DispatchQueue
  private let lock = NSLock()
  private var generation: UInt64 = 0
  private var corpus: BigramTextCollector.Corpus?
  private var focusedPID: pid_t = 0
  private var bundleIdentifier = ""
  private var windowFrame: CGRect = .null
  private var visibleRegions: [CGRect]?
  private var fullyOccluded = false
  private var textGrid: TerminalTextGrid.Grid?
  /// A text grid was asked for and has not answered: the letter waits.
  private var awaitingTextGrid = false
  private var request: Request = .none
  private var resolvedRequest: Request?
  private var deliver: MainQueueCompletion<Result>?

  init(queue: DispatchQueue) {
    self.queue = queue
  }

  var currentGeneration: UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return generation
  }

  @discardableResult
  func invalidate() -> UInt64 {
    lock.lock()
    generation &+= 1
    let generation = generation
    lock.unlock()
    queue.async { [weak self] in
      guard let self else { return }
      self.corpus = nil
      self.bundleIdentifier = ""
      self.windowFrame = .null
      self.visibleRegions = nil
      self.fullyOccluded = false
      self.textGrid = nil
      self.awaitingTextGrid = false
      self.request = .none
      self.resolvedRequest = nil
      self.deliver = nil
    }
    return generation
  }

  /// `discovered` is the frame `f` measures. An empty discovery keeps the
  /// activation-time window.
  static func hintWindow(_ discovered: CGRect, fallback: CGRect) -> CGRect {
    if discovered.isNull || discovered.isEmpty || discovered.isInfinite { return fallback }
    return discovered
  }

  func start(
    context: AppContext, screenH: CGFloat,
    discoverFrame: @escaping (AppContext) -> CGRect,
    discoverDiscoveryFrame: ((AppContext) -> AppMonitor.DiscoveryFrame)? = nil,
    requestTextGrid: @escaping TextGridRequest,
    isTerminalEmulator: @escaping (String) -> Bool = TerminalEmulators.contains,
    collectCorpus: @escaping (AppContext, CGFloat) -> BigramTextCollector.Corpus = {
      BigramTextCollector.collect(in: $0, screenH: $1)
    },
    deliver: @escaping (Result) -> Void
  ) {
    let generation = currentGeneration
    let delivery = MainQueueCompletion(deliver)
    // These callbacks execute only on `queue` for this session's walk.
    nonisolated(unsafe) let discoverFrame = discoverFrame
    nonisolated(unsafe) let discoverDiscoveryFrame = discoverDiscoveryFrame
    nonisolated(unsafe) let requestTextGrid = requestTextGrid
    nonisolated(unsafe) let isTerminalEmulator = isTerminalEmulator
    nonisolated(unsafe) let collectCorpus = collectCorpus
    queue.async { [weak self] in
      guard let self, self.currentGeneration == generation else { return }
      self.deliver = delivery
      self.focusedPID = context.processID
      self.bundleIdentifier = context.bundleIdentifier
      let effectiveContext: AppContext
      let regions: [CGRect]?
      let window: CGRect
      if let discoverDiscoveryFrame {
        let frame = discoverDiscoveryFrame(context)
        effectiveContext = frame.providerContext
        regions = frame.visibleRegions
        window = Self.hintWindow(
          frame.providerContext.frontWindowFrame, fallback: context.frontWindowFrame)
      } else {
        effectiveContext = context
        regions = context.visibleRegions
        window = Self.hintWindow(discoverFrame(context), fallback: context.frontWindowFrame)
      }
      self.windowFrame = window
      self.visibleRegions = regions
      if let regions, regions.isEmpty {
        self.fullyOccluded = true
        self.resolveIfReady(generation: generation)
        return
      }

      // Declared terminal emulators draw their own glyphs and are hinted by
      // tmux's `text_grid`: query `text_grid` FIRST instead of wasting an
      // empty AX walk, falling back to AX only if the plugin declines.
      if isTerminalEmulator(effectiveContext.bundleIdentifier) {
        self.awaitingTextGrid = true
        requestTextGrid(effectiveContext) { [weak self] reply in
          self?.queue.async { [weak self] in
            guard let self, self.currentGeneration == generation else { return }
            self.awaitingTextGrid = false
            if let grid = reply.flatMap({ TerminalTextGrid.grid($0, window: window) }) {
              self.textGrid = grid
            } else {
              self.corpus = collectCorpus(effectiveContext, screenH)
              guard self.currentGeneration == generation else { return }
            }
            self.resolveIfReady(generation: generation)
          }
        }
        return
      }

      let corpus = collectCorpus(effectiveContext, screenH)
      guard self.currentGeneration == generation else { return }
      self.corpus = corpus
      // A non-declared terminal or custom canvas that publishes no text to
      // Accessibility still falls back to any plugin `text_grid`.
      if corpus.runCount == 0 {
        self.awaitingTextGrid = true
        requestTextGrid(effectiveContext) { [weak self] reply in
          self?.queue.async { [weak self] in
            guard let self, self.currentGeneration == generation else { return }
            self.awaitingTextGrid = false
            self.textGrid = reply.flatMap { TerminalTextGrid.grid($0, window: window) }
            self.resolveIfReady(generation: generation)
          }
        }
      }
      self.resolveIfReady(generation: generation)
    }
  }

  func setQuery(_ query: String) {
    let generation = currentGeneration
    queue.async { [weak self] in
      guard let self, self.currentGeneration == generation else { return }
      if query.isEmpty {
        self.request = .none
        self.resolvedRequest = nil
      } else {
        self.request = .character(query)
      }
      self.resolveIfReady(generation: generation)
    }
  }

  /// Switch directly to labeling every visible word start over the already-collected
  /// text corpus or terminal grid (zero extra AX walk).
  func setWordStarts() {
    let generation = currentGeneration
    queue.async { [weak self] in
      guard let self, self.currentGeneration == generation else { return }
      self.request = .wordStarts
      self.resolveIfReady(generation: generation)
    }
  }

  private func resolveIfReady(generation: UInt64) {
    guard !awaitingTextGrid, resolvedRequest != request,
      corpus != nil || textGrid != nil || fullyOccluded
    else { return }
    let isWordStarts: Bool
    let query: String
    switch request {
    case .none:
      return
    case .character(let text):
      guard text.count == 1 else { return }
      isWordStarts = false
      query = text
    case .wordStarts:
      isWordStarts = true
      query = ""
    }
    resolvedRequest = request
    let targets: [JumpTarget]
    let runCount: Int
    if fullyOccluded {
      targets = []
      runCount = 0
    } else if let textGrid {
      let matched =
        isWordStarts
        ? textGrid.wordTargets(pid: focusedPID)
        : textGrid.targets(matching: query, pid: focusedPID)
      if let regions = visibleRegions {
        let clip = windowFrame.isNull || windowFrame.isEmpty ? CGRect.infinite : windowFrame
        targets = matched.filter { target in
          let point =
            isWordStarts
            ? WordMatcher.clickPoint(in: target.frame)
            : BigramMatcher.clickPoint(in: target.frame)
          return BigramTextCollector.isPointVisible(
            point,
            inClip: clip,
            visibleRegions: regions)
        }
      } else {
        targets = matched
      }
      runCount = textGrid.lines.count
    } else if let corpus {
      targets = isWordStarts ? corpus.wordTargets() : corpus.targets(matching: query)
      runCount = corpus.runCount
    } else {
      targets = []
      runCount = 0
    }
    let result = Result(
      generation: generation, query: query, isWordStarts: isWordStarts, targets: targets,
      runCount: runCount, bundleIdentifier: bundleIdentifier,
      windowFrame: windowFrame)
    deliver?.deliver { result }
  }
}

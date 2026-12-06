import AppKit
@preconcurrency import ApplicationServices
import FlashCore
import Foundation
import os

/// Visible text in one focused window, collected for a bigram jump.
///
/// The clickable-target walk stops at controls and at `maxTargets`, so body
/// text never reaches `f`. This walk is separate and on demand: it keeps every
/// visible run of at least one character. A single-line run places glyphs from
/// its frame. A tall run measures each visible line once while collecting, and
/// the letter is then a string search over those lines, placed first by that
/// estimate. Each match then asks Accessibility for its glyph's bounds, since a
/// run's frame can be far wider than its text. It does not read pixels.
public enum BigramTextCollector {
  public static let providerID = "bigram"

  /// How a run turns a letter into glyph rects. Resolved while collecting,
  /// before the letter is known, so the letter itself is only a string search.
  enum GlyphLayout {
    /// The frame is one visual line.
    case proportional
    /// Visible lines, measured once per line or estimated from the frame.
    case lines([BigramMatcher.BigramLineBox])
  }

  struct Run: @unchecked Sendable {
    let element: AXUIElement
    let text: String
    let role: String
    let subrole: String?
    let isTextInput: Bool
    let frame: CGRect
    let clipRect: CGRect
    let layout: GlyphLayout
  }

  /// Pure classification for whether a text node visited during a bigram/word
  /// walk belongs to an editable text-input surface. Propagates `AXEditable`
  /// and text-input container ancestry into descendant `AXStaticText` runs
  /// (covering web/Electron `contenteditable` composers) while excluding
  /// interactive controls (`AXLink`, `AXButton`, `AXMenuItem`) and explicit
  /// read-only nodes (`AXEditable == false`).
  public static func isTextInputNode(
    role: String?,
    subrole: String?,
    editable: Bool?,
    insideTextInput: Bool
  ) -> Bool {
    if role == "AXLink" || role == "AXButton" || role == "AXMenuItem"
      || role == "AXMenuBarItem"
    {
      return EditableTextClassifier.isTextInput(role: role, subrole: subrole)
    }
    if editable == false {
      return false
    }
    if EditableTextClassifier.isTextInput(role: role, subrole: subrole, editable: editable) {
      return true
    }
    return insideTextInput
  }

  /// Pure visibility predicate for bigram/word text hits: must lie inside the
  /// run's narrowed scroll/web-area clip AND inside at least one unoccluded
  /// WindowServer visible region when `visibleRegions` is present.
  public static func isPointVisible(
    _ point: CGPoint,
    inClip clip: CGRect,
    visibleRegions: [CGRect]?
  ) -> Bool {
    guard clip.containsInclusive(point) else { return false }
    guard let visibleRegions else { return true }
    return visibleRegions.contains { $0.containsInclusive(point) }
  }

  public struct Corpus: @unchecked Sendable {
    let pid: pid_t
    public let bundleIdentifier: String
    let screenH: CGFloat
    let clip: CGRect
    let visibleRegions: [CGRect]?
    let runs: [Run]

    public var runCount: Int { runs.count }

    /// Each hit on the bounds the app reports for its glyphs, up to
    /// `maxMeasuredHits`, parallelized across a bounded worker pool. Phase 1
    /// probes each distinct run's first hit in parallel so unsupported runs
    /// fail once and skip their remaining hits; Phase 2 measures all remaining
    /// hits of supported runs in parallel.
    private func measured(
      _ located: [(rect: CGRect, value: Hit)]
    ) -> [(rect: CGRect, value: Hit)] {
      let measureCount = min(located.count, BigramTextCollector.maxMeasuredHits)
      let placed: [(rect: CGRect, value: Hit)]
      if measureCount == 0 {
        placed = BigramMatcher.placeMeasured(
          located.map { item in
            (estimate: item.rect, exact: nil, group: item.value.runIndex, value: item.value)
          }, clip: clip)
      } else {
        var firstByRun: [(runIndex: Int, hitIndex: Int)] = []
        var restByRun: [Int: [Int]] = [:]
        var seenRuns = Set<Int>()
        for index in 0..<measureCount {
          let run = located[index].value.runIndex
          if seenRuns.insert(run).inserted {
            firstByRun.append((runIndex: run, hitIndex: index))
          } else {
            restByRun[run, default: []].append(index)
          }
        }

        let runs = self.runs
        let screenH = self.screenH
        let exact: [CGRect?] = GeckoAccessibility.withTree(
          pid: pid, bundleIdentifier: bundleIdentifier
        ) { _ in
          var exact = [CGRect?](repeating: nil, count: located.count)
          var runSupported = [Bool](repeating: false, count: firstByRun.count)

          exact.withUnsafeMutableBufferPointer { exactBuf in
            runSupported.withUnsafeMutableBufferPointer { supportBuf in
              nonisolated(unsafe) let exactSlots = exactBuf
              nonisolated(unsafe) let supportSlots = supportBuf
              // Phase 1: probe one hit per distinct run in parallel.
              if firstByRun.count == 1 {
                let entry = firstByRun[0]
                let hit = located[entry.hitIndex].value
                let bounds = AXAttribute.boundsForRange(
                  runs[entry.runIndex].element, location: hit.location, length: hit.length,
                  screenH: screenH)
                exactSlots[entry.hitIndex] = bounds
                supportSlots[0] = bounds != nil
              } else {
                let probeEntries = firstByRun
                let width = min(probeEntries.count, AccessibilityProvider.maxWalkWorkers)
                let cursor = OSAllocatedUnfairLock(initialState: 0)
                DispatchQueue.concurrentPerform(iterations: width) { _ in
                  while true {
                    let i = cursor.withLock { next -> Int in
                      let current = next
                      next += 1
                      return current
                    }
                    guard i < probeEntries.count else { break }
                    let entry = probeEntries[i]
                    let hit = located[entry.hitIndex].value
                    let bounds = AXAttribute.boundsForRange(
                      runs[entry.runIndex].element, location: hit.location, length: hit.length,
                      screenH: screenH)
                    exactSlots[entry.hitIndex] = bounds
                    supportSlots[i] = bounds != nil
                  }
                }
              }

              // Phase 2: measure remaining hits of supported runs in parallel.
              var remaining: [Int] = []
              for (i, entry) in firstByRun.enumerated() where supportSlots[i] {
                if let more = restByRun[entry.runIndex] {
                  remaining.append(contentsOf: more)
                }
              }
              if remaining.count == 1 {
                let hitIdx = remaining[0]
                let hit = located[hitIdx].value
                exactSlots[hitIdx] = AXAttribute.boundsForRange(
                  runs[hit.runIndex].element, location: hit.location, length: hit.length,
                  screenH: screenH)
              } else if remaining.count > 1 {
                let workRemaining = remaining
                let width = min(workRemaining.count, AccessibilityProvider.maxWalkWorkers)
                let cursor = OSAllocatedUnfairLock(initialState: 0)
                DispatchQueue.concurrentPerform(iterations: width) { _ in
                  while true {
                    let i = cursor.withLock { next -> Int in
                      let current = next
                      next += 1
                      return current
                    }
                    guard i < workRemaining.count else { break }
                    let hitIdx = workRemaining[i]
                    let hit = located[hitIdx].value
                    exactSlots[hitIdx] = AXAttribute.boundsForRange(
                      runs[hit.runIndex].element, location: hit.location, length: hit.length,
                      screenH: screenH)
                  }
                }
              }
            }
          }
          return exact
        }
        placed = BigramMatcher.placeMeasured(
          zip(located, exact).map { item, exact in
            (estimate: item.rect, exact: exact, group: item.value.runIndex, value: item.value)
          }, clip: clip)
      }
      return placed.filter { item in
        let runClip = runs[item.value.runIndex].clipRect
        let center = CGPoint(x: item.rect.midX, y: item.rect.midY)
        return BigramTextCollector.isPointVisible(
          center, inClip: runClip, visibleRegions: visibleRegions)
      }
    }

    public func targets(matching query: String) -> [JumpTarget] {
      guard query.count == 1 else { return [] }
      var located: [(rect: CGRect, value: Hit)] = []
      for (index, run) in runs.enumerated() {
        let haystack = run.text as NSString
        for (occurrence, rect) in BigramTextCollector.glyphHits(run, query: query) {
          let label = haystack.substring(
            with: NSRange(location: occurrence.location, length: occurrence.length))
          located.append(
            (
              rect: rect,
              value: Hit(
                runIndex: index, location: occurrence.location, length: occurrence.length,
                label: label)
            ))
        }
      }
      let kept = BigramMatcher.dedupe(measured(located))
      return kept.enumerated().map { ordinal, item in
        let run = runs[item.value.runIndex]
        return BigramTextCollector.target(
          hit: item.value, rect: item.rect, run: run, query: query,
          ordinal: ordinal, pid: pid, bundleIdentifier: bundleIdentifier, screenH: screenH,
          clip: run.clipRect, visibleRegions: visibleRegions)
      }
    }

    /// One target per visible word, in tree order then left to right, at most
    /// `limit` of them. The click lands on the word's leading edge
    /// (`WordMatcher.clickPoint`), inside the word.
    public func wordTargets(limit: Int = 1500) -> [JumpTarget] {
      var located: [(rect: CGRect, value: Hit)] = []
      for (index, run) in runs.enumerated() {
        let haystack = run.text as NSString
        for (occurrence, rect) in BigramTextCollector.wordHits(run) {
          let label = haystack.substring(
            with: NSRange(location: occurrence.location, length: occurrence.length))
          located.append(
            (
              rect: rect,
              value: Hit(
                runIndex: index, location: occurrence.location, length: occurrence.length,
                label: label)
            ))
          if located.count >= limit { break }
        }
        if located.count >= limit { break }
      }
      let kept = BigramMatcher.dedupe(measured(located))
      return kept.enumerated().map { ordinal, item in
        let run = runs[item.value.runIndex]
        return BigramTextCollector.wordTarget(
          hit: item.value, rect: item.rect, run: run,
          ordinal: ordinal, pid: pid, bundleIdentifier: bundleIdentifier, screenH: screenH,
          clip: run.clipRect, visibleRegions: visibleRegions)
      }
    }
  }

  /// Bounds queries per letter or word session. At about 0.2 ms each this
  /// keeps the slowest common letter near a tenth of a second.
  static let maxMeasuredHits = 600

  public static func collect(in context: AppContext, screenH: CGFloat) -> Corpus {
    let clip = context.frontWindowFrame
    let visibleRegions = context.visibleRegions
    guard !clip.isNull, !clip.isInfinite, visibleRegions?.isEmpty != true else {
      return Corpus(
        pid: context.processID, bundleIdentifier: context.bundleIdentifier, screenH: screenH,
        clip: clip, visibleRegions: visibleRegions, runs: [])
    }
    let app = AXApp.make(pid: context.processID)
    let runs = GeckoAccessibility.withTree(
      pid: context.processID, bundleIdentifier: context.bundleIdentifier, app: app
    ) { app -> [Run] in
      let traits = AppTraits.of(
        bundleIdentifier: context.bundleIdentifier, pid: context.processID)
      if traits.needsAccessibilityWake, !context.accessibilityTreeWoken {
        let enabled = kCFBooleanTrue as CFTypeRef
        _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, enabled)
        _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, enabled)
      }
      let roots: [AXUIElement]
      switch context.walkRoot {
      case .focusedWindow:
        guard
          let window = context.walkedWindow ?? AccessibilityProvider.focusedOrFirstWindow(in: app)
        else { return [] }
        roots = [window]
      case .elementsInFrame:
        roots = AccessibilityProvider.topLevelElements(in: app, meeting: clip, screenH: screenH)
      case .openMenus:
        roots = AccessibilityProvider.openMenus(
          in: app, recorded: context.menus, screenH: screenH
        ).map(\.element)
      }
      return walk(
        roots: roots, clip: clip, visibleRegions: visibleRegions,
        webAreasArePages: traits.isWebBrowser, screenH: screenH)
    }
    return Corpus(
      pid: context.processID, bundleIdentifier: context.bundleIdentifier, screenH: screenH,
      clip: clip, visibleRegions: visibleRegions, runs: runs)
  }

  private struct Hit {
    let runIndex: Int
    let location: Int
    let length: Int
    let label: String
  }

  /// Parent indexes live on the node because a sibling can sit on the stack
  /// between a node and its parent, so the stack top is not the parent.
  private struct Node {
    var element: AXUIElement
    var depth: Int
    var parent: Int?
    var insideWebArea: Bool
    var insideTextInput: Bool
    var clipRect: CGRect
    var emitted = false
    var role: String?
    var subrole: String?
    var isTextInput = false
    var title: String?
    var value: String?
    var frame: CGRect?
  }

  private static let maxWalkWorkers = 6
  private static let maxFrontierExpandRounds = 3

  private struct ShallowNode {
    let element: AXUIElement
    let depth: Int
    let insideWebArea: Bool
    let insideTextInput: Bool
    let clipRect: CGRect
    var role: String?
    var subrole: String?
    var isTextInput = false
    var title: String?
    var value: String?
    var frame: CGRect?
    var childIndices: [Int] = []
    var pruned = false
  }

  private struct ExpandedNode {
    var snapshot: Snapshot?
    var children: [AXUIElement] = []
    var childClip: CGRect = .null
    var pruned = true
  }

  private static func expandShallowNode(
    element: AXUIElement, depth: Int, insideWebArea: Bool, clip: CGRect, webAreasArePages: Bool,
    screenH: CGFloat
  ) -> ExpandedNode {
    guard depth <= AccessibilityProvider.maxDepth,
      !clip.isNull, !clip.isEmpty,
      let snapshot = read(element, screenH: screenH),
      !snapshot.hidden,
      !AccessibilityProvider.skipsOffscreenSubtree(
        frame: snapshot.frame, visible: clip, depth: depth, insideWebArea: insideWebArea)
    else { return ExpandedNode() }
    let nextClip = AccessibilityProvider.childClipRect(
      currentClip: clip,
      role: snapshot.role,
      frame: snapshot.frame,
      insideWebArea: insideWebArea,
      webAreasArePages: webAreasArePages)
    var children: [AXUIElement]
    if nextClip.isNull || nextClip.isEmpty {
      children = []
    } else {
      children = snapshot.children
      if snapshot.childrenMissing,
        AccessibilityProvider.shouldRetryMissingChildren(role: snapshot.role)
      {
        children = AXAttribute.children(element)
      }
      children = AccessibilityProvider.tableChildren(
        of: element, role: snapshot.role, insideWebArea: insideWebArea,
        webAreasArePages: webAreasArePages, children: children)
    }
    return ExpandedNode(snapshot: snapshot, children: children, childClip: nextClip, pruned: false)
  }

  /// Post-order across `roots`: expands shallow layers to expose content
  /// subtrees, then walks the frontier in one flat bounded worker pool while
  /// preserving exact post-order `descendantEmitted` semantics and child order.
  private static func walk(
    roots: [AXUIElement], clip: CGRect, visibleRegions: [CGRect]?, webAreasArePages: Bool,
    screenH: CGFloat
  ) -> [Run] {
    guard !roots.isEmpty else { return [] }
    var shallow = roots.map {
      ShallowNode(
        element: $0, depth: 0, insideWebArea: false, insideTextInput: false, clipRect: clip)
    }
    var frontier = Array(shallow.indices)

    for round in 0..<maxFrontierExpandRounds {
      if frontier.isEmpty { break }
      if round > 0, frontier.count > 48 { break }
      let toExpand = frontier
      var expanded = [ExpandedNode](repeating: ExpandedNode(), count: toExpand.count)
      if toExpand.count == 1 {
        let node = shallow[toExpand[0]]
        expanded[0] = expandShallowNode(
          element: node.element, depth: node.depth, insideWebArea: node.insideWebArea,
          clip: node.clipRect, webAreasArePages: webAreasArePages, screenH: screenH)
      } else {
        let width = min(toExpand.count, maxWalkWorkers)
        let cursor = OSAllocatedUnfairLock(initialState: 0)
        let snapshotNodes = shallow
        expanded.withUnsafeMutableBufferPointer { buf in
          nonisolated(unsafe) let slots = buf
          DispatchQueue.concurrentPerform(iterations: width) { _ in
            while true {
              let i = cursor.withLock { next -> Int in
                let current = next
                next += 1
                return current
              }
              guard i < toExpand.count else { break }
              let node = snapshotNodes[toExpand[i]]
              slots[i] = expandShallowNode(
                element: node.element, depth: node.depth, insideWebArea: node.insideWebArea,
                clip: node.clipRect, webAreasArePages: webAreasArePages, screenH: screenH)
            }
          }
        }
      }

      var nextFrontier: [Int] = []
      for (slot, nodeIdx) in toExpand.enumerated() {
        let result = expanded[slot]
        guard !result.pruned, let snapshot = result.snapshot else {
          shallow[nodeIdx].pruned = true
          continue
        }
        shallow[nodeIdx].role = snapshot.role
        shallow[nodeIdx].subrole = snapshot.subrole
        let nodeIsTextInput = isTextInputNode(
          role: snapshot.role, subrole: snapshot.subrole, editable: snapshot.editable,
          insideTextInput: shallow[nodeIdx].insideTextInput)
        shallow[nodeIdx].isTextInput = nodeIsTextInput
        shallow[nodeIdx].title = snapshot.title
        shallow[nodeIdx].value = snapshot.value
        shallow[nodeIdx].frame = snapshot.frame
        let nextDepth = shallow[nodeIdx].depth + 1
        let childInsideWeb = shallow[nodeIdx].insideWebArea || snapshot.role == "AXWebArea"
        let childClip = result.childClip
        var childIndices: [Int] = []
        childIndices.reserveCapacity(result.children.count)
        for child in result.children {
          let childIdx = shallow.count
          shallow.append(
            ShallowNode(
              element: child, depth: nextDepth, insideWebArea: childInsideWeb,
              insideTextInput: nodeIsTextInput, clipRect: childClip))
          childIndices.append(childIdx)
          nextFrontier.append(childIdx)
        }
        shallow[nodeIdx].childIndices = childIndices
      }
      frontier = nextFrontier
    }

    var subtreeRuns = [[Run]](repeating: [], count: frontier.count)
    if frontier.count == 1 {
      let node = shallow[frontier[0]]
      subtreeRuns[0] = walkSubtree(
        root: node.element, startDepth: node.depth, startInsideWebArea: node.insideWebArea,
        startInsideTextInput: node.insideTextInput,
        clip: node.clipRect, visibleRegions: visibleRegions, webAreasArePages: webAreasArePages,
        screenH: screenH)
    } else if frontier.count > 1 {
      let width = min(frontier.count, maxWalkWorkers)
      let cursor = OSAllocatedUnfairLock(initialState: 0)
      let snapshotNodes = shallow
      let workFrontier = frontier
      subtreeRuns.withUnsafeMutableBufferPointer { buf in
        nonisolated(unsafe) let slots = buf
        DispatchQueue.concurrentPerform(iterations: width) { _ in
          while true {
            let i = cursor.withLock { next -> Int in
              let current = next
              next += 1
              return current
            }
            guard i < workFrontier.count else { break }
            let node = snapshotNodes[workFrontier[i]]
            slots[i] = walkSubtree(
              root: node.element, startDepth: node.depth, startInsideWebArea: node.insideWebArea,
              startInsideTextInput: node.insideTextInput,
              clip: node.clipRect, visibleRegions: visibleRegions,
              webAreasArePages: webAreasArePages, screenH: screenH)
          }
        }
      }
    }

    var frontierSlotByNode: [Int: Int] = [:]
    frontierSlotByNode.reserveCapacity(frontier.count)
    for (slot, nodeIdx) in frontier.enumerated() {
      frontierSlotByNode[nodeIdx] = slot
    }

    var runs: [Run] = []
    func assemble(_ nodeIdx: Int) -> Bool {
      if let slot = frontierSlotByNode[nodeIdx] {
        let emitted = subtreeRuns[slot]
        if emitted.isEmpty { return false }
        runs.append(contentsOf: emitted)
        return true
      }
      let node = shallow[nodeIdx]
      if node.pruned { return false }
      var anyChildEmitted = false
      for childIdx in node.childIndices {
        if assemble(childIdx) { anyChildEmitted = true }
      }
      if anyChildEmitted { return true }
      if let run = makeRun(
        element: node.element, role: node.role, subrole: node.subrole,
        isTextInput: node.isTextInput,
        title: node.title, value: node.value, frame: node.frame,
        clip: node.clipRect, visibleRegions: visibleRegions, screenH: screenH)
      {
        runs.append(run)
        return true
      }
      return false
    }

    for rootIdx in 0..<roots.count {
      _ = assemble(rootIdx)
    }
    return runs
  }

  /// Post-order serial walk of one frontier subtree: a node's own string is
  /// emitted only when no descendant was.
  private static func walkSubtree(
    root: AXUIElement, startDepth: Int, startInsideWebArea: Bool, startInsideTextInput: Bool,
    clip: CGRect,
    visibleRegions: [CGRect]?, webAreasArePages: Bool, screenH: CGFloat
  ) -> [Run] {
    var nodes = [
      Node(
        element: root, depth: startDepth, parent: nil, insideWebArea: startInsideWebArea,
        insideTextInput: startInsideTextInput,
        clipRect: clip)
    ]
    var stack: [(index: Int, leave: Bool)] = [(0, false)]
    var runs: [Run] = []
    while let step = stack.popLast() {
      if step.leave {
        finish(
          step.index, nodes: &nodes, runs: &runs, visibleRegions: visibleRegions, screenH: screenH)
        continue
      }
      let index = step.index
      let nodeClip = nodes[index].clipRect
      if nodes[index].depth > AccessibilityProvider.maxDepth || nodeClip.isNull || nodeClip.isEmpty
      {
        continue
      }
      guard let snapshot = read(nodes[index].element, screenH: screenH) else { continue }
      if snapshot.hidden { continue }
      if AccessibilityProvider.skipsOffscreenSubtree(
        frame: snapshot.frame, visible: nodeClip, depth: nodes[index].depth,
        insideWebArea: nodes[index].insideWebArea)
      {
        continue
      }
      nodes[index].role = snapshot.role
      nodes[index].subrole = snapshot.subrole
      let nodeIsTextInput = isTextInputNode(
        role: snapshot.role, subrole: snapshot.subrole, editable: snapshot.editable,
        insideTextInput: nodes[index].insideTextInput)
      nodes[index].isTextInput = nodeIsTextInput
      nodes[index].title = snapshot.title
      nodes[index].value = snapshot.value
      nodes[index].frame = snapshot.frame
      let nextClip = AccessibilityProvider.childClipRect(
        currentClip: nodeClip,
        role: snapshot.role,
        frame: snapshot.frame,
        insideWebArea: nodes[index].insideWebArea,
        webAreasArePages: webAreasArePages)
      var children: [AXUIElement]
      if nextClip.isNull || nextClip.isEmpty {
        children = []
      } else {
        children = snapshot.children
        if snapshot.childrenMissing,
          AccessibilityProvider.shouldRetryMissingChildren(role: snapshot.role)
        {
          children = AXAttribute.children(nodes[index].element)
        }
        children = AccessibilityProvider.tableChildren(
          of: nodes[index].element, role: snapshot.role,
          insideWebArea: nodes[index].insideWebArea, webAreasArePages: webAreasArePages,
          children: children)
      }
      stack.append((index, true))
      let parent = index
      let depth = nodes[index].depth + 1
      let childInsideWeb = nodes[index].insideWebArea || snapshot.role == "AXWebArea"
      for child in children.reversed() {
        nodes.append(
          Node(
            element: child, depth: depth, parent: parent, insideWebArea: childInsideWeb,
            insideTextInput: nodeIsTextInput,
            clipRect: nextClip))
        stack.append((nodes.count - 1, false))
      }
    }
    return runs
  }

  private static func finish(
    _ index: Int, nodes: inout [Node], runs: inout [Run], visibleRegions: [CGRect]?,
    screenH: CGFloat
  ) {
    if nodes[index].emitted { return }
    guard
      let run = makeRun(
        element: nodes[index].element, role: nodes[index].role, subrole: nodes[index].subrole,
        isTextInput: nodes[index].isTextInput,
        title: nodes[index].title, value: nodes[index].value, frame: nodes[index].frame,
        clip: nodes[index].clipRect, visibleRegions: visibleRegions, screenH: screenH)
    else { return }
    runs.append(run)
    markEmitted(&nodes, index)
  }

  private static func makeRun(
    element: AXUIElement, role: String?, subrole: String?, isTextInput: Bool, title: String?,
    value: String?,
    frame: CGRect?, clip: CGRect, visibleRegions: [CGRect]?, screenH: CGFloat
  ) -> Run? {
    guard let role,
      let text = BigramText.ownString(
        role: role, title: title, value: value, descendantEmitted: false),
      let frame,
      !clip.isNull, !clip.isEmpty
    else { return nil }
    let center = CGPoint(x: frame.midX, y: frame.midY)
    let isMultiLine = !BigramMatcher.allowsProportionalFallback(text: text, frame: frame)
    let inClip =
      clip.containsInclusive(center) || (isMultiLine && !frame.intersection(clip).isNull)
    guard inClip else { return nil }
    if let visibleRegions,
      !visibleRegions.contains(where: { !$0.intersection(frame).isNull })
    {
      return nil
    }
    return Run(
      element: element, text: text, role: role, subrole: subrole, isTextInput: isTextInput,
      frame: frame, clipRect: clip,
      layout: glyphLayout(
        element: element, text: text, frame: frame, screenH: screenH, clip: clip))
  }

  /// Marks `index` and its ancestors. A descendant that emits suppresses the
  /// containers wrapped around the same glyphs.
  private static func markEmitted(_ nodes: inout [Node], _ index: Int) {
    var current: Int? = index
    while let cursor = current {
      if nodes[cursor].emitted { return }
      nodes[cursor].emitted = true
      current = nodes[cursor].parent
    }
  }

  private struct Snapshot {
    var role: String?
    var frame: CGRect?
    var children: [AXUIElement]
    var childrenMissing: Bool
    var title: String?
    var value: String?
    var hidden: Bool
    var subrole: String?
    var editable: Bool?
  }

  /// Never mutated, so every collector thread reads it.
  nonisolated(unsafe) private static let batchNames: CFArray =
    [
      kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute,
      kAXTitleAttribute, kAXValueAttribute, kAXHiddenAttribute, kAXSubroleAttribute,
      "AXEditable",
    ] as CFArray

  nonisolated(unsafe) private static let commitAttrs: CFArray =
    [
      kAXTitleAttribute, kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute,
    ] as CFArray

  private static func read(_ element: AXUIElement, screenH: CGFloat) -> Snapshot? {
    guard let vals = AXBatchValues.read(element, attributes: batchNames, expectedCount: 9) else {
      return nil
    }
    let children = vals.elements(3)
    return Snapshot(
      role: vals.string(0),
      frame: vals.frame(posIndex: 1, sizeIndex: 2, screenH: screenH),
      children: children ?? [],
      childrenMissing: children == nil && vals.axError(3) != .attributeUnsupported,
      title: vals.textString(4),
      value: vals.textString(5),
      hidden: vals.bool(6) ?? false,
      subrole: vals.string(7),
      editable: vals.bool(8))
  }

  /// Glyph rects for one run. The layout was measured while collecting, so
  /// this is a string search whatever the letter is.
  private static func glyphHits(
    _ run: Run, query: String
  ) -> [(occurrence: BigramOccurrence, rect: CGRect)] {
    BigramMatcher.glyphRects(in: run.text, query: query, lines: lineBoxes(run))
  }

  /// Word rects for one run, from the same measured lines.
  private static func wordHits(_ run: Run) -> [(occurrence: BigramOccurrence, rect: CGRect)] {
    WordMatcher.wordRects(in: run.text, lines: lineBoxes(run))
  }

  private static func lineBoxes(_ run: Run) -> [BigramMatcher.BigramLineBox] {
    switch run.layout {
    case .proportional:
      let length = (run.text as NSString).length
      return [BigramMatcher.BigramLineBox(location: 0, length: length, bounds: run.frame)]
    case .lines(let measured):
      return measured
    }
  }

  /// A short run uses its frame. A tall run's visible lines are measured now,
  /// once, so the later letter does not repeat that work per glyph.
  private static func glyphLayout(
    element: AXUIElement, text: String, frame: CGRect, screenH: CGFloat, clip: CGRect
  ) -> GlyphLayout {
    if BigramMatcher.allowsProportionalFallback(text: text, frame: frame) {
      return .proportional
    }
    switch visibleLineBoxes(element: element, text: text, screenH: screenH, clip: clip) {
    case .boxes(let boxes):
      return .lines(boxes)
    case .unsupported:
      if text.contains("\n") {
        return .lines(BigramMatcher.newlineBoxes(text: text, frame: frame))
      }
      if let glyph = AXAttribute.boundsForRange(
        element, location: 0, length: 1, screenH: screenH),
        glyph.width > 0, glyph.height > 0
      {
        return .lines(BigramMatcher.wrappedBoxes(text: text, frame: frame, glyph: glyph))
      }
      return .proportional
    }
  }

  private enum LineProbe {
    case unsupported
    case boxes([BigramMatcher.BigramLineBox])
  }

  /// How a line sits against the window. NS coordinates grow upward.
  private enum LineBand {
    case above
    case intersects
    case below
  }

  /// At most this many visible lines are measured. A taller window still
  /// covers what fits; the cap keeps a broken line layout from walking a file.
  private static let maxMeasuredLines = 240

  /// Lines of `element` whose bounds meet `clip`. Nil-equivalent `.unsupported`
  /// means the element has no line layout at all.
  private static func visibleLineBoxes(
    element: AXUIElement, text: String, screenH: CGFloat, clip: CGRect
  ) -> LineProbe {
    let length = (text as NSString).length
    guard length > 0 else { return .boxes([]) }
    let cache = LineCache(element: element, textLength: length, screenH: screenH)
    guard let first = cache.range(0), let firstBounds = cache.bounds(0, range: first) else {
      return .unsupported
    }
    // One range covering a tall value is not a line layout. Fall back to
    // per-glyph bounds rather than smearing every letter down the frame.
    if first.length >= length, firstBounds.height > 64 { return .unsupported }
    let start = firstVisibleLine(textLength: length, element: element, clip: clip, cache: cache)
    var boxes: [BigramMatcher.BigramLineBox] = []
    var line = start
    let limit = start + maxMeasuredLines
    while line < limit {
      guard let range = cache.range(line), let bounds = cache.bounds(line, range: range) else {
        break
      }
      switch band(of: bounds, in: clip) {
      case .above:
        line += 1
        continue
      case .below:
        return .boxes(boxes)
      case .intersects:
        boxes.append(
          BigramMatcher.BigramLineBox(
            location: range.location, length: range.length, bounds: bounds))
      }
      if range.location + range.length >= length { break }
      line += 1
    }
    return .boxes(boxes)
  }

  /// The first line that is not above the window. A visible-character range
  /// that is a real window slice wins; a range covering the whole value is the
  /// document, and the line is found from its bounds instead.
  private static func firstVisibleLine(
    textLength: Int, element: AXUIElement, clip: CGRect, cache: LineCache
  ) -> Int {
    if let visible = AXAttribute.visibleCharacterRange(element),
      visible.length > 0, visible.length < textLength,
      let line = AXAttribute.lineForIndex(element, index: visible.location), line >= 0
    {
      return line
    }
    var hi = 1
    while hi < 200_000 {
      guard let range = cache.range(hi), let bounds = cache.bounds(hi, range: range) else { break }
      if band(of: bounds, in: clip) != .above { break }
      hi *= 2
    }
    var lo = 0
    var right = hi
    while lo < right {
      let mid = lo + (right - lo) / 2
      guard let range = cache.range(mid), let bounds = cache.bounds(mid, range: range) else {
        right = mid
        continue
      }
      if band(of: bounds, in: clip) == .above { lo = mid + 1 } else { right = mid }
    }
    return lo
  }

  private static func band(of bounds: CGRect, in clip: CGRect) -> LineBand {
    if bounds.maxY <= clip.minY + 0.5 { return .below }
    if bounds.minY >= clip.maxY - 0.5 { return .above }
    return .intersects
  }

  /// One element's line ranges and bounds for the duration of a collection.
  private final class LineCache {
    let element: AXUIElement
    let textLength: Int
    let screenH: CGFloat
    private var ranges: [Int: CFRange?] = [:]
    private var boundsByLine: [Int: CGRect?] = [:]

    init(element: AXUIElement, textLength: Int, screenH: CGFloat) {
      self.element = element
      self.textLength = textLength
      self.screenH = screenH
    }

    func range(_ line: Int) -> CFRange? {
      if let cached = ranges[line] { return cached }
      let resolved = AXAttribute.rangeForLine(element, line: line).flatMap { range -> CFRange? in
        guard range.location < textLength else { return nil }
        return CFRange(
          location: range.location, length: min(range.length, textLength - range.location))
      }
      ranges[line] = resolved
      return resolved
    }

    func bounds(_ line: Int, range: CFRange) -> CGRect? {
      if let cached = boundsByLine[line] { return cached }
      let resolved = AXAttribute.boundsForRange(
        element, location: range.location, length: range.length, screenH: screenH)
      boundsByLine[line] = resolved
      return resolved
    }
  }

  private static func target(
    hit: Hit, rect: CGRect, run: Run, query: String, ordinal: Int, pid: pid_t,
    bundleIdentifier: String, screenH: CGFloat, clip: CGRect, visibleRegions: [CGRect]?
  ) -> JumpTarget {
    textTarget(
      id: "bigram-\(pid)-\(ordinal)", providerID: providerID, hit: hit, rect: rect, run: run,
      pid: pid, bundleIdentifier: bundleIdentifier, screenH: screenH, clip: clip,
      visibleRegions: visibleRegions,
      stillMatches: { text in
        BigramMatcher.sliceMatches(
          text: text, location: hit.location, length: hit.length, query: query)
      },
      point: { bounds, preferred in
        BigramMatcher.clickPoint(in: bounds, keeping: preferred, from: rect)
      })
  }

  public static let wordProviderID = "words"

  /// A word's target: the commit re-reads the string and lands only when the
  /// same word still sits at the captured range.
  private static func wordTarget(
    hit: Hit, rect: CGRect, run: Run, ordinal: Int, pid: pid_t,
    bundleIdentifier: String, screenH: CGFloat, clip: CGRect, visibleRegions: [CGRect]?
  ) -> JumpTarget {
    let expected = hit.label
    return textTarget(
      id: "word-\(pid)-\(ordinal)", providerID: wordProviderID, hit: hit, rect: rect, run: run,
      pid: pid, bundleIdentifier: bundleIdentifier, screenH: screenH, clip: clip,
      visibleRegions: visibleRegions,
      stillMatches: { text in
        let haystack = text as NSString
        guard hit.location >= 0, hit.location + hit.length <= haystack.length else { return false }
        return haystack.substring(with: NSRange(location: hit.location, length: hit.length))
          == expected
      },
      point: { bounds, _ in WordMatcher.clickPoint(in: bounds) })
  }

  /// A target on a range of one run's text. `stillMatches` judges the string
  /// read back at commit time; `point` places the click in the range's rect,
  /// given the point the caller chose on the captured rect.
  private static func textTarget(
    id: String, providerID: String, hit: Hit, rect: CGRect, run: Run, pid: pid_t,
    bundleIdentifier: String, screenH: CGFloat, clip: CGRect, visibleRegions: [CGRect]?,
    stillMatches: @escaping (String) -> Bool, point: @escaping (CGRect, CGPoint) -> CGPoint
  ) -> JumpTarget {
    let element = run.element
    let role = run.role
    let location = hit.location
    let length = hit.length
    let capturedFrame = run.frame
    let resolve: (CGPoint) -> CGPoint? = { preferred in
      GeckoAccessibility.withTree(pid: pid, bundleIdentifier: bundleIdentifier) { _ in
        guard let vals = AXBatchValues.read(element, attributes: commitAttrs, expectedCount: 4)
        else { return nil }
        let title = vals.textString(0)
        let value = vals.textString(1)
        guard let text = BigramText.rawString(role: role, title: title, value: value),
          stillMatches(text)
        else { return nil }
        if let bounds = AXAttribute.boundsForRange(
          element, location: location, length: length, screenH: screenH)
        {
          let center = CGPoint(x: bounds.midX, y: bounds.midY)
          guard Self.isPointVisible(center, inClip: clip, visibleRegions: visibleRegions) else {
            return nil
          }
          return point(bounds, preferred)
        }
        let frame = vals.frame(posIndex: 2, sizeIndex: 3, screenH: screenH) ?? capturedFrame
        guard BigramMatcher.allowsProportionalFallback(text: text, frame: frame),
          let estimated = BigramMatcher.proportionalRect(
            frame: frame, location: location, length: length,
            totalUTF16: (text as NSString).length)
        else { return nil }
        let center = CGPoint(x: estimated.midX, y: estimated.midY)
        guard Self.isPointVisible(center, inClip: clip, visibleRegions: visibleRegions) else {
          return nil
        }
        return point(estimated, preferred)
      }
    }
    return JumpTarget(
      id: id,
      frame: rect,
      role: role,
      accessibilityLabel: hit.label,
      pid: pid,
      resolveClickPoint: resolve,
      isTextInput: run.isTextInput,
      providerID: providerID)
  }
}

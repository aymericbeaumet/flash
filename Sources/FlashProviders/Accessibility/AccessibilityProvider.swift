import AppKit
@preconcurrency import ApplicationServices
import FlashCore
import os

/// LIFO worklist whose append operation preserves recursive depth-first visit
/// order. AX trees can contain hundreds of single-child container levels, and
/// dispatch workers have much smaller stacks than the main thread, so serial
/// descent must not consume one Swift stack frame per element.
struct AXTraversalWorklist<Element> {
  private var storage: [Element]

  init(root: Element) {
    storage = [root]
  }

  mutating func pop() -> Element? {
    storage.popLast()
  }

  mutating func appendForDepthFirstVisit<Child>(
    _ children: [Child],
    transform: (Child) -> Element
  ) {
    storage.reserveCapacity(storage.count + children.count)
    for child in children.reversed() {
      storage.append(transform(child))
    }
  }
}

/// Single, universal AX walker. No per-app variants — every macOS app is
/// treated by the same rules: clickable controls, text inputs, and rows in
/// virtualised lists.
///
/// The role/skip/depth/target sets are intentionally *not* exposed for
/// per-app override. The project's working assumption is that generic rules
/// are good enough; if a specific app misbehaves we tune the universal set,
/// not the per-app fork. See AGENTS.md ("Project layout") for the rationale.
///
/// Performance contract:
///   - One batched IPC per visited element via
///     `AXUIElementCopyMultipleAttributeValues`, plus one single-attribute
///     re-query only when the batch returned an error placeholder for the
///     child list.
///   - Walks the full `kAXChildrenAttribute` tree, except that a native
///     table/outline walks its `kAXVisibleRowsAttribute` rows instead of every
///     `kAXRowsAttribute` row (`tableChildren`): a scrolled-off row costs no
///     batched read, and virtualised lists that expose rows only through the
///     visible-row attribute are still caught.
///   - No mid-walk deadline truncation: walks always complete (so the set of
///     returned targets is deterministic).
///   - Serial descent uses an explicit depth-first worklist rather than Swift
///     recursion, so a deep AX container chain cannot exhaust a dispatch
///     worker's stack. The two bounded concurrency fan-outs remain recursive.
///   - Per-IPC messaging timeout is bounded, not the 6 s system default:
///     the walk root is built via `AXApp.make` (guardrail-enforced), which
///     applies `AXApp.defaultMessagingTimeout` (1.5 s) to the app element,
///     and every element reached through it waits the process-wide timeout
///     the resident sets to the same 1.5 s at launch
///     (`AXApp.configureProcessMessagingTimeout`), so a wedged app can't
///     hold a walk for the full 6 s per read. The single-attribute children
///     fallback (below) recovers the batched-IPC drops this cap can cause on
///     Firefox's lazily-built `AXWebArea` subtree.
///   - Top-level subtrees always fan out across concurrent workers via
///     `DispatchQueue.concurrentPerform`, pipelining many AX IPCs
///     against the target app's main thread. The single-attribute
///     children fallback recovers Firefox's batched-IPC drops.
///   - Action-name IPCs needed to confirm tentative targets (web-area
///     roleless-with-AXPress, standalone AXImage) are buffered as
///     `pendingTargets` during the walk and resolved in parallel after
///     it completes, so the IPC pipeline isn't serialised on inline
///     follow-up reads.
public final class AccessibilityProvider: FlashSource, Sendable {
  public let identifier: String = "accessibility"
  public let displayName: String = "accessibility"
  public let priority: Int = 10
  public let readinessPolicy: FlashSourceReadinessPolicy = .continuous
  public let capabilities: FlashSourceCapabilities = [.jumpTargets, .documentURL]
  public let fallsBackOnEmptyDiscovery: Bool = true

  /// Roles we recognise in native (non-web) AX trees. Broader than the
  /// web allowlist because native apps surface things the web doesn't —
  /// virtualised list rows, disclosure triangles, icon-only AXImage
  /// buttons.
  public static let roles: Set<String> = [
    // Click targets
    "AXButton", "AXLink",
    "AXMenuItem", "AXMenuButton",
    "AXPopUpButton",
    "AXCheckBox", "AXRadioButton",
    "AXSlider", "AXIncrementor", "AXHandle",
    "AXTab",
    "AXDisclosureTriangle",
    // Text inputs
    "AXTextField", "AXSearchField", "AXTextArea", "AXComboBox", "AXSecureTextField",
    // Virtualised list rows (each row is one click target)
    "AXRow", "AXCell",
    // Icon-only buttons sometimes report as AXImage. Gated below by
    // ancestor-role + AXPress to avoid double-hinting decorative
    // images inside links/buttons.
    "AXImage",
  ]

  /// Roles we accept inside an `AXWebArea`. Vimium-style allowlist:
  /// only true semantic controls. Notably excludes:
  ///   - `AXImage` — web AXImages are nearly always decorative; Vimium
  ///     only hints `<img cursor:zoom-*>` and we can't see CSS via AX.
  ///   - `AXRow` / `AXCell` — web tables aren't click targets the way
  ///     virtualised native lists are.
  ///   - Any AXPress-on-AXGroup fallback. AX surfaces `AXPress` on
  ///     countless structural wrappers; accepting them displaces the
  ///     real link/button via the smaller-frame-wins dedup.
  public static let webClickableRoles: Set<String> = [
    "AXLink", "AXButton",
    "AXCheckBox", "AXRadioButton",
    "AXTextField", "AXSearchField", "AXTextArea", "AXComboBox", "AXSecureTextField",
    "AXPopUpButton", "AXMenuButton",
    "AXTab",
    "AXMenuItem", "AXMenuItemCheckBox", "AXMenuItemRadio",
    "AXSlider", "AXDisclosureTriangle", "AXIncrementor",
  ]

  /// Extra web roles accepted only inside browser-extension documents, and
  /// only after an `AXPress` action check. Password-manager popups expose
  /// vault rows/options this way; ordinary web pages still use the stricter
  /// Vimium-style semantic allowlist above.
  public static let webExtensionPopupPressRoles: Set<String> = [
    "AXGroup",
    "AXList",
    "AXListItem",
    "AXOption",
  ]

  /// Generic web containers made clickable via `AXPress` (e.g. `<div onclick>`
  /// or `<span onclick>`, bounded by `pressContainerFits` and dropped whenever
  /// a semantic clickable descendant overlaps them).
  public static let webAppPressContainerRoles: Set<String> = ["AXGroup", "AXListItem"]

  /// A pressable container is a control-sized card or row, not a page region:
  /// at least 16 pt on each side and at most 35 % of the visible window.
  public static func pressContainerFits(_ frame: CGRect, in visible: CGRect) -> Bool {
    guard frame.width >= 16, frame.height >= 16 else { return false }
    let visibleArea = visible.width * visible.height
    guard visibleArea > 0 else { return false }
    return frame.width * frame.height <= visibleArea * 0.35
  }

  /// Roles whose descendant AXImage is considered decorative (already
  /// covered by the ancestor's hint). Hits the common Firefox case of
  /// `<a><img/>text</a>` exposing both AXLink and AXImage on the same
  /// row — without this filter we'd hint both.
  public static let clickableContainerRoles: Set<String> = [
    "AXLink", "AXButton",
    "AXMenuItem", "AXMenuButton",
    "AXPopUpButton",
    "AXCheckBox", "AXRadioButton",
    "AXTab",
  ]

  /// Runaway guards rather than real limits. Real AX trees rarely exceed
  /// ~30 levels of depth or a few thousand elements, but the previous
  /// caps (80 / 1500) hid genuine tree content from the dump on
  /// virtualised lists with many rows. If a walk hits either cap there
  /// is almost certainly a cycle in the AX tree.
  public static let maxDepth: Int = 500
  public static let maxTargets: Int = 100_000
  /// Bounded flat worker pool size for subtree walks and Tier-2 detail/action
  /// resolution. The target app's AX server is single-threaded, so 6 pipelined
  /// workers saturate IPC without exploding GCD threads (unlike nested 8×8
  /// fan-outs).
  public static let maxWalkWorkers: Int = 6
  /// Maximum depth for selective container-chain frontier expansion so nested
  /// browser content roots (`AXWindow -> ... -> AXWebArea`) fan out cleanly
  /// across all workers even with dozens of sibling tabs in `AXTabGroup`.
  private static let maxFrontierExpandDepth: Int = 8
  /// Structural container roles that keep expanding through the frontier until
  /// content subtrees (`AXWebArea` children) are exposed to the worker pool.
  /// Tab strips (`AXTabGroup`) and toolbars (`AXToolbar`) are intentionally
  /// omitted so their leaf counts never block content expansion.
  static let frontierContainerRoles: Set<String> = [
    "AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXTabPanel",
    "AXWebArea", "AXSheet", "AXLayoutArea", "AXDocument",
  ]

  public init() {}

  public func supports(_ context: AppContext) -> Bool { true }

  /// The one core command the generic AX walker performs: `tab select`,
  /// pressing the Nth tab of the focused window's tab strip.
  public var commands: Set<CommandName> { [Self.tabSelect] }

  private static let tabSelect = CommandName("tab", "select")

  public func perform(
    _ command: SourceCommand,
    in context: AppContext,
    environment: FlashSourceEnvironment,
    completion: @escaping (SourceCommandResult) -> Void
  ) {
    // Generic AX walker only handles `tab select` today: it walks the focused
    // window for tablist children and presses the Nth tab. Everything else
    // falls through so the next source (or the host's binding fallback)
    // can run.
    let completion = MainQueueCompletion(completion)
    guard command.name == Self.tabSelect,
      let index = command.argument("index").flatMap(Int.init), index > 0
    else {
      completion.deliver { .unhandled }
      return
    }
    let pid = context.processID
    let bundleIdentifier = context.bundleIdentifier
    // The tab search is synchronous AX IPC over up to thousands of nodes and
    // holds Firefox's per-process tree lock, so it never runs on the main run
    // loop, which hosts the keyboard tap. Activation follows on main once the
    // tab is pressed; the pressed tab is on screen, so no minimized-window
    // restore is needed.
    DispatchQueue.global(qos: .userInitiated).async {
      let app = AXApp.make(pid: pid)
      let selected = GeckoAccessibility.withTree(
        pid: pid,
        bundleIdentifier: bundleIdentifier,
        app: app
      ) { app in
        guard let focusedWindow = Self.elementAttribute(app, kAXFocusedWindowAttribute as String)
        else { return false }
        let tabs = Self.tabElements(in: focusedWindow)
        guard index <= tabs.count else { return false }
        let tab = tabs[index - 1]
        let pressed = AXUIElementPerformAction(tab, kAXPressAction as CFString) == .success
        return pressed
          || AXUIElementSetAttributeValue(tab, kAXSelectedAttribute as CFString, kCFBooleanTrue)
            == .success
      }
      completion.deliver {
        if selected, let runningApp = NSRunningApplication(processIdentifier: pid) {
          RunningApplicationActivation.activate(
            runningApp, options: [.activateAllWindows], restoringMinimizedWindows: false)
        }
        return selected ? .performed(pid: pid) : .unhandled
      }
    }
  }

  public func documentURL(in context: AppContext) -> String? {
    let app = AXApp.make(pid: context.processID)
    return GeckoAccessibility.withTree(
      pid: context.processID,
      bundleIdentifier: context.bundleIdentifier,
      app: app
    ) { app in
      Self.documentURL(in: app)
    }
  }

  private static func documentURL(in app: AXUIElement) -> String? {
    var focusedRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedRaw)
      == .success,
      let element = focusedRaw,
      CFGetTypeID(element) == AXUIElementGetTypeID()
    {
      let focusedElement = element as! AXUIElement
      if let url = Self.documentURLNear(focusedElement) {
        return url
      }
    }

    var windowRaw: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowRaw)
        == .success,
      let window = windowRaw,
      CFGetTypeID(window) == AXUIElementGetTypeID()
    else { return nil }
    let focusedWindow = window as! AXUIElement
    if let url = Self.readURLOrDocument(of: focusedWindow) {
      return url
    }
    return Self.firstDocumentURL(in: focusedWindow, maxNodes: 2_000)
  }

  private static let documentRoles: Set<String> = ["AXWebArea", "AXDocument"]

  private static func readURLOrDocument(of element: AXUIElement) -> String? {
    guard let values = AXBatchValues.read(element, attributes: urlDocAttrs, expectedCount: 2)
    else { return nil }
    return values.url(0) ?? values.url(1)
  }

  private static func documentURLNear(_ element: AXUIElement) -> String? {
    var current = element
    for _ in 0..<10 {
      guard let values = AXBatchValues.read(current, attributes: hitTestAttrs, expectedCount: 2)
      else { return nil }
      if let role = values.string(0), documentRoles.contains(role),
        let url = readURLOrDocument(of: current)
      {
        return url
      }
      guard let parent = values.element(1) else { return nil }
      current = parent
    }
    return nil
  }

  private static func firstDocumentURL(in root: AXUIElement, maxNodes: Int) -> String? {
    var queue = [root]
    var index = 0
    while index < queue.count, index < maxNodes {
      let element = queue[index]
      index += 1
      guard
        let values = AXBatchValues.read(element, attributes: roleChildrenAttrs, expectedCount: 2)
      else { continue }
      if let role = values.string(0), documentRoles.contains(role),
        let url = readURLOrDocument(of: element)
      {
        return url
      }
      if let children = values.elements(1) {
        queue.append(contentsOf: children)
      }
    }
    return nil
  }

  private static func role(of element: AXUIElement) -> String? {
    AXAttribute.role(element)
  }

  private static func tabElements(in root: AXUIElement) -> [AXUIElement] {
    var out: [AXUIElement] = []
    var seen = Set<UInt>()
    var queue = [root]
    var index = 0
    while index < queue.count, index < 3_000 {
      let element = queue[index]
      index += 1
      guard let values = AXBatchValues.read(element, attributes: tabScanAttrs, expectedCount: 3)
      else { continue }
      let role = values.string(0)
      let subrole = values.string(1)
      if role == "AXTab" || subrole == "AXTabButton" {
        if seen.insert(CFHash(element)).inserted {
          out.append(element)
        }
      }
      if let children = values.elements(2) {
        queue.append(contentsOf: children)
      }
    }
    return out
  }

  private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    AXAttribute.element(element, name)
  }

  private static func hintSnapshot(_ values: AXBatchValues, frame: CGRect) -> AXHintTargetSnapshot {
    AXHintTargetSnapshot(
      role: values.string(0) ?? "AXUnknown", subrole: values.string(9),
      title: values.trimmedString(4), description: values.trimmedString(5),
      value: values.trimmedString(6) ?? values.numberString(6),
      url: values.url(7) ?? values.url(10),
      enabled: values.bool(3) ?? true, hidden: values.bool(8) ?? false,
      frame: frame)
  }

  /// Height threshold below which a web control is guaranteed single-line,
  /// skipping a parameterized `boundsForRange(0, 1)` commit IPC.
  static let singleLineWebControlMaxHeight: CGFloat = 26

  private static func resolveHintPoint(
    element: AXUIElement, captured: AXHintTargetSnapshot, preferred: CGPoint,
    pid: pid_t, screenH: CGFloat, insideWebArea: Bool,
    capturedClip: CGRect? = nil,
    windowFrame: CGRect? = nil,
    allowsInteractiveDescendants: Bool = false
  ) -> CGPoint? {
    guard let currentSnapshot = readHintSnapshot(element, screenH: screenH),
      let point = captured.resolvedClickPoint(preferred: preferred, current: currentSnapshot)
    else { return nil }
    let frame = currentSnapshot.frame
    let liveVisible: CGRect
    if let capturedClip, !capturedClip.isNull, !capturedClip.isEmpty {
      let clipped = frame.intersection(capturedClip)
      liveVisible =
        (!clipped.isNull && clipped.width > 0 && clipped.height > 0) ? clipped : frame
    } else {
      liveVisible = frame
    }
    var candidates = hintPointCandidates(preferred: point, in: frame, visible: liveVisible)
    if insideWebArea,
      frame.height > Self.singleLineWebControlMaxHeight,
      let firstCharacter = AXAttribute.boundsForRange(
        element, location: 0, length: 1, screenH: screenH),
      frame.height > firstCharacter.height * 1.5
    {
      let firstCharPoint = CGPoint(x: firstCharacter.midX, y: firstCharacter.midY)
      if liveVisible.containsInclusive(firstCharPoint),
        !candidates.contains(where: {
          abs($0.x - firstCharPoint.x) < 1 && abs($0.y - firstCharPoint.y) < 1
        })
      {
        candidates.insert(firstCharPoint, at: min(1, candidates.count))
      }
    }

    // A scrolled-out object can retain valid geometry underneath another
    // control. Require the live hit to belong to the retained AX object.
    //
    // A single probe point is not enough to decide that. Wide containers —
    // list rows and table cells above all — routinely carry a button or a link
    // across their midpoint, and vetoing on that one sample dropped the whole
    // gesture: the user pressed a hint label and nothing happened at all.
    // Sample a few spots inside the element's live visible bounds instead, and
    // only give up when every one of them resolves to somebody else.
    let application = AXApp.make(pid: pid)
    for candidate in candidates {
      switch hitTestOutcome(
        application: application, element: element, at: candidate, screenH: screenH,
        allowsInteractiveDescendants: allowsInteractiveDescendants,
        windowFrame: windowFrame ?? capturedClip)
      {
      case .matches:
        return candidate
      case .unavailable:
        // The hit test itself failed. It is a refinement, not a precondition,
        // so fall back to what the overlay drew rather than eating the click.
        return candidate
      case .foreign:
        continue
      }
    }
    return nil
  }

  enum HintHitTestOutcome: Equatable, Sendable {
    /// The probe point resolves to the retained element (or a non-interactive
    /// descendant / ancestor container of it).
    case matches
    /// The probe point belongs to a different control or opaque non-interactive
    /// overlay (sticky header, modal backdrop, sibling banner/toolbar/text).
    case foreign
    /// The Accessibility hit test could not prove occlusion (AX IPC error,
    /// coarse `AXApplication`/`AXWindow` hit, or a click-through Chromium
    /// `AXEmptyGroup` / full-pane layout container).
    case unavailable
  }

  /// Lightweight node info read by `classifyHitTest`.
  struct HitTestNodeInfo<Element> {
    let role: String?
    let subrole: String?
    let parent: Element?

    init(role: String?, subrole: String? = nil, parent: Element?) {
      self.role = role
      self.subrole = subrole
      self.parent = parent
    }
  }

  /// `AXGroup` subroles that represent real opaque overlays (modals, popovers,
  /// sticky banners) even when covering most of a window.
  private static let opaqueOverlayGroupSubroles: Set<String> = [
    "AXApplicationDialog",
    "AXApplicationAlertDialog",
    "AXDialog",
    "AXPopover",
    "AXSheet",
    "AXLandmarkBanner",
  ]

  /// Lock-guarded per-walk cache of `(role, subrole, parent)` keyed by
  /// `AXUIElement` (`CFHash` + `CFEqual`) so ancestor chains are queried once
  /// per walk across all 6 parallel hit-test workers.
  private final class AXParentCache: @unchecked Sendable {
    private struct Entry: @unchecked Sendable {
      let element: AXUIElement
      let role: String?
      let subrole: String?
      let parent: AXUIElement?
    }

    private let lock = OSAllocatedUnfairLock(initialState: [UInt: [Entry]]())

    func nodeInfo(of element: AXUIElement) -> HitTestNodeInfo<AXUIElement>? {
      let hash = CFHash(element)
      if let cached = lock.withLock({ buckets -> Entry? in
        guard let bucket = buckets[hash] else { return nil }
        for entry in bucket where CFEqual(entry.element, element) {
          return entry
        }
        return nil
      }) {
        return HitTestNodeInfo(
          role: cached.role, subrole: cached.subrole, parent: cached.parent)
      }
      guard
        let values = AXBatchValues.read(
          element, attributes: AccessibilityProvider.hitTestAttrs, expectedCount: 3)
      else { return nil }
      let entry = Entry(
        element: element, role: values.string(0), subrole: values.string(2),
        parent: values.element(1))
      lock.withLock { buckets in
        if let bucket = buckets[hash], bucket.contains(where: { CFEqual($0.element, element) }) {
          return
        }
        buckets[hash, default: []].append(entry)
      }
      return HitTestNodeInfo(role: entry.role, subrole: entry.subrole, parent: entry.parent)
    }
  }

  /// Lock-guarded per-search cache of `(role, parent, editable)` keyed by
  /// `AXUIElement` (`CFHash` + `CFEqual`) for `!insideTextInput` checks inside
  /// `searchWebAreaTargets`.
  private final class AXEditableParentCache: @unchecked Sendable {
    private struct Entry {
      let element: AXUIElement
      let role: String?
      let parent: AXUIElement?
      let editable: Bool
    }

    private let lock = OSAllocatedUnfairLock(initialState: [UInt: [Entry]]())

    func info(of element: AXUIElement) -> (role: String?, parent: AXUIElement?, editable: Bool)? {
      let hash = CFHash(element)
      if let cached = lock.withLock({
        buckets -> (role: String?, parent: AXUIElement?, editable: Bool)? in
        guard let bucket = buckets[hash] else { return nil }
        for entry in bucket where CFEqual(entry.element, element) {
          return (entry.role, entry.parent, entry.editable)
        }
        return nil
      }) {
        return cached
      }
      guard
        let values = AXBatchValues.read(
          element, attributes: AccessibilityProvider.editableParentAttrs, expectedCount: 3)
      else { return nil }
      let result = (
        role: values.string(0), parent: values.element(1), editable: values.bool(2) == true
      )
      lock.withLock { buckets in
        if let bucket = buckets[hash], bucket.contains(where: { CFEqual($0.element, element) }) {
          return
        }
        buckets[hash, default: []].append(
          Entry(
            element: element, role: result.role, parent: result.parent, editable: result.editable))
      }
      return result
    }
  }

  /// Pure hit-test classification shared by commit verification and Stage B
  /// pre-display occlusion verification.
  ///
  /// Returns `.matches` for `element`, a non-interactive descendant of
  /// `element`, or a non-interactive ancestor container of `element` (such as
  /// Chromium/Electron virtualized list `AXGroup`s or `AXOutline`s).
  /// Returns `.unavailable` on AX IPC error, coarse `AXApplication`/`AXWindow`
  /// hits, or Chromium `AXGroup/AXEmptyGroup` / full-pane non-modal `AXGroup`
  /// layout overlays (which cannot distinguish CSS `pointer-events: none`).
  /// Opaque non-ancestor overlays (compact sticky headers, banners, toolbars,
  /// static text, images, modals, `AXWebArea`, foreign interactive controls)
  /// return `.foreign`.
  static func classifyHitTest<Element>(
    element: Element,
    hit: Element?,
    allowsInteractiveDescendants: Bool,
    isEqual: (Element, Element) -> Bool,
    nodeInfo: (Element) -> HitTestNodeInfo<Element>?,
    isFullPaneContainer: (Element) -> Bool = { _ in false }
  ) -> HintHitTestOutcome {
    guard let hit else { return .unavailable }
    if isEqual(hit, element) { return .matches }
    guard let hitInfo = nodeInfo(hit) else { return .unavailable }
    if hitInfo.role == "AXApplication" || hitInfo.role == "AXWindow" {
      return .unavailable
    }
    if hitInfo.role == "AXWebArea" {
      return .foreign
    }

    // 0. AppKit `NSTabView` exposes tabs as `AXRadioButton/AXTabButton`
    // children of `AXTabGroup`, while `AXUIElementCopyElementAtPosition` hits
    // its internal shadow `NSSegmentedControl` segment
    // (`AXRadioButton/AXSegment` -> `AXRadioGroup` -> same `AXTabGroup`).
    if hitInfo.role == "AXRadioButton", hitInfo.subrole == "AXSegment",
      let elementInfo = nodeInfo(element),
      elementInfo.role == "AXRadioButton", elementInfo.subrole == "AXTabButton",
      let elementTabGroup = elementInfo.parent,
      let hitGroup = hitInfo.parent,
      let hitGroupInfo = nodeInfo(hitGroup),
      hitGroupInfo.role == "AXRadioGroup",
      let hitTabGroup = hitGroupInfo.parent,
      isEqual(hitTabGroup, elementTabGroup)
    {
      return .matches
    }

    // 1. Check whether `hit` is a descendant of `element`, while noting any
    // foreign interactive control along `hit`'s ancestor chain.
    var currentInfo = hitInfo
    var sawForeignInteractive = false
    for _ in 0..<32 {
      let isInteractive =
        currentInfo.role.map {
          Self.foreignHitRoles.contains($0) || JumpTarget.textInputRoles.contains($0)
        } ?? false
      if isInteractive {
        sawForeignInteractive = true
        if !allowsInteractiveDescendants {
          return .foreign
        }
      }
      guard let parent = currentInfo.parent else { break }
      if isEqual(parent, element) { return .matches }
      guard let parentInfo = nodeInfo(parent) else { return .unavailable }
      if parentInfo.role == "AXApplication" || parentInfo.role == "AXWindow" {
        break
      }
      currentInfo = parentInfo
    }
    if sawForeignInteractive { return .foreign }

    // 2. Check whether `hit` is a non-interactive ancestor container of
    // `element` (e.g. an AppKit/SwiftUI wrapper, or a Chromium/Electron
    // virtualized list `AXGroup` or `AXOutline` several hops above `element`).
    // Never match `AXWebArea`, `AXScrollArea`, `AXWindow`, `AXApplication`,
    // or foreign interactive controls.
    if hitInfo.role != "AXScrollArea" {
      var cursor = element
      for _ in 0..<32 {
        guard let info = nodeInfo(cursor), let parent = info.parent else { break }
        if isEqual(parent, hit) { return .matches }
        guard let parentInfo = nodeInfo(parent) else { break }
        if parentInfo.role == "AXWindow" || parentInfo.role == "AXApplication"
          || parentInfo.role == "AXWebArea" || parentInfo.role == "AXScrollArea"
        {
          break
        }
        cursor = parent
      }
    }

    // 3. Chromium/Electron `AXUIElementCopyElementAtPosition` ignores CSS
    // `pointer-events: none`, so transparent portal/toast/rail overlays
    // (`AXGroup/AXEmptyGroup`) and full-pane non-modal layout `AXGroup`s
    // resolve over real visible controls. Fail open on those while keeping
    // compact sticky headers, banners, toolbars, text, modals, and foreign
    // interactive controls as `.foreign`.
    if hitInfo.role == "AXGroup" {
      if hitInfo.subrole == "AXEmptyGroup" {
        return .unavailable
      }
      if !Self.opaqueOverlayGroupSubroles.contains(hitInfo.subrole ?? ""),
        isFullPaneContainer(hit)
      {
        return .unavailable
      }
    }

    return .foreign
  }

  /// Probe points for the commit-time hit test: clamped preferred point first,
  /// then the visible centre, then a short sweep of the visible edges. Probes
  /// stay strictly inside `visible` (intersected with `frame`) when given, and
  /// duplicates within 1 pt are dropped.
  static func hintPointCandidates(
    preferred: CGPoint, in frame: CGRect, visible: CGRect? = nil
  ) -> [CGPoint] {
    guard frame.width > 0, frame.height > 0 else { return [preferred] }
    let bounds: CGRect
    if let visible, !visible.isNull, !visible.isEmpty {
      let clipped = frame.intersection(visible)
      bounds = (!clipped.isNull && clipped.width > 0 && clipped.height > 0) ? clipped : frame
    } else {
      bounds = frame
    }
    let clampedPreferred: CGPoint
    if bounds.contains(preferred) {
      clampedPreferred = preferred
    } else {
      let edgeX = min(0.5, bounds.width / 2)
      let edgeY = min(0.5, bounds.height / 2)
      clampedPreferred = CGPoint(
        x: min(bounds.maxX - edgeX, max(bounds.minX + edgeX, preferred.x)),
        y: min(bounds.maxY - edgeY, max(bounds.minY + edgeY, preferred.y)))
    }
    let insetX = min(6, bounds.width / 4)
    let insetY = min(6, bounds.height / 4)
    let alternates = [
      CGPoint(x: bounds.midX, y: bounds.midY),
      CGPoint(x: bounds.minX + insetX, y: bounds.midY),
      CGPoint(x: bounds.maxX - insetX, y: bounds.midY),
      CGPoint(x: bounds.midX, y: bounds.minY + insetY),
      CGPoint(x: bounds.midX, y: bounds.maxY - insetY),
    ]
    var result = [clampedPreferred]
    for candidate in alternates
    where !result.contains(where: {
      abs($0.x - candidate.x) < 1 && abs($0.y - candidate.y) < 1
    }) {
      result.append(candidate)
    }
    return result
  }

  private static func hitTestOutcome(
    application: AXUIElement, element: AXUIElement, at point: CGPoint, screenH: CGFloat,
    allowsInteractiveDescendants: Bool,
    windowFrame: CGRect? = nil,
    parentCache: AXParentCache? = nil
  ) -> HintHitTestOutcome {
    let axPoint = ScreenPoint<NSSpace>(point).toAX(primaryHeight: screenH)
    var hit: AXUIElement?
    guard
      AXUIElementCopyElementAtPosition(
        application, Float(axPoint.x), Float(axPoint.y), &hit) == .success
    else { return .unavailable }
    return classifyHitTest(
      element: element,
      hit: hit,
      allowsInteractiveDescendants: allowsInteractiveDescendants,
      isEqual: { CFEqual($0, $1) },
      nodeInfo: { node in
        if let parentCache { return parentCache.nodeInfo(of: node) }
        guard let values = AXBatchValues.read(node, attributes: hitTestAttrs, expectedCount: 3)
        else { return nil }
        return HitTestNodeInfo(
          role: values.string(0), subrole: values.string(2), parent: values.element(1))
      },
      isFullPaneContainer: { node in
        guard let windowFrame, windowFrame.width > 0, windowFrame.height > 0,
          let hitFrame = Self.axFrame(of: node, screenH: screenH)
        else { return false }
        return hitFrame.width * hitFrame.height >= windowFrame.width * windowFrame.height * 0.5
      })
  }

  /// Roles that make a hit-tested ancestor a different control than the hint's.
  private static let foreignHitRoles: Set<String> = [
    "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuItem", "AXTab",
  ]

  private static func readHintSnapshot(_ element: AXUIElement, screenH: CGFloat)
    -> AXHintTargetSnapshot?
  {
    guard let values = AXBatchValues.read(element, attributes: snapshotAttrs, expectedCount: 11)
    else { return nil }
    let frame: CGRect
    if let standardFrame = values.frame(posIndex: 1, sizeIndex: 2, screenH: screenH) {
      frame = standardFrame
    } else {
      // System-owned AX surfaces such as Dock items may expose AXFrame alone.
      var rawFrame: CFTypeRef?
      guard AXUIElementCopyAttributeValue(element, "AXFrame" as CFString, &rawFrame) == .success,
        let rawFrame, CFGetTypeID(rawFrame) == AXValueGetTypeID()
      else { return nil }
      var axFrame = CGRect.zero
      guard AXValueGetValue(rawFrame as! AXValue, .cgRect, &axFrame),
        axFrame.width >= 3, axFrame.height >= 3
      else { return nil }
      frame = ScreenRect<AXSpace>(axFrame).toNS(primaryHeight: screenH).cgRect
    }
    return hintSnapshot(values, frame: frame)
  }

  /// Retain a separately discovered AX surface, such as a Dock item or scroll
  /// container, with the same commit verification used by the ordinary walk.
  /// Both capture and resolution run off main.
  public static func captureTarget(
    element: AXUIElement, id: String, pid: pid_t, screenH: CGFloat,
    providerID: String, bundleIdentifier: String? = nil,
    allowsInteractiveDescendants: Bool = false
  ) -> JumpTarget? {
    guard let snapshot = readHintSnapshot(element, screenH: screenH), !snapshot.hidden else {
      return nil
    }
    return JumpTarget(
      id: id, frame: snapshot.frame, role: snapshot.role,
      accessibilityLabel: snapshot.title ?? snapshot.description ?? snapshot.value,
      url: snapshot.url, pid: pid,
      resolveClickPoint: { preferred in
        GeckoAccessibility.withTree(pid: pid, bundleIdentifier: bundleIdentifier) { _ in
          resolveHintPoint(
            element: element, captured: snapshot, preferred: preferred,
            pid: pid, screenH: screenH, insideWebArea: false,
            allowsInteractiveDescendants: allowsInteractiveDescendants)
        }
      },
      isTextInput: JumpTarget.isTextInput(role: snapshot.role, subrole: snapshot.subrole),
      providerID: providerID)
  }

  // Batched attribute arrays passed to `AXUIElementCopyMultipleAttributeValues`.
  // Never mutated, so every walker thread reads them safely.

  /// Tier 1 (walk): lightweight geometry & structure attributes only — no
  /// expensive ARIA title/description/value/URL serialization on the 80–90%
  /// non-target containers.
  nonisolated(unsafe) private static let walkAttrs: CFArray =
    [
      kAXRoleAttribute,  // 0
      kAXPositionAttribute,  // 1
      kAXSizeAttribute,  // 2
      kAXEnabledAttribute,  // 3
      kAXChildrenAttribute,  // 4
      kAXHiddenAttribute,  // 5
      kAXSubroleAttribute,  // 6
      "AXEditable",  // 7
    ] as CFArray

  /// Tier 2 (admitted targets only): fetched in parallel after the walk and
  /// after pre-dedup / action confirmation.
  nonisolated(unsafe) private static let detailAttrs: CFArray =
    [
      kAXTitleAttribute,  // 0
      kAXDescriptionAttribute,  // 1
      kAXValueAttribute,  // 2
      kAXURLAttribute,  // 3
      kAXDocumentAttribute,  // 4
    ] as CFArray

  /// Commit-time snapshot attributes: everything `AXHintTargetSnapshot` checks,
  /// deliberately omitting `kAXChildrenAttribute` so clicking a container never
  /// serializes its children.
  nonisolated(unsafe) private static let snapshotAttrs: CFArray =
    [
      kAXRoleAttribute,  // 0
      kAXPositionAttribute,  // 1
      kAXSizeAttribute,  // 2
      kAXEnabledAttribute,  // 3
      kAXTitleAttribute,  // 4
      kAXDescriptionAttribute,  // 5
      kAXValueAttribute,  // 6
      kAXURLAttribute,  // 7
      kAXHiddenAttribute,  // 8
      kAXSubroleAttribute,  // 9
      kAXDocumentAttribute,  // 10
    ] as CFArray

  /// Lightweight geometry/role batch for elements returned by in-process
  /// `AXUIElementsForSearchPredicate` (no `kAXChildrenAttribute`).
  nonisolated(unsafe) private static let webSearchAttrs: CFArray =
    [
      kAXRoleAttribute,  // 0
      kAXPositionAttribute,  // 1
      kAXSizeAttribute,  // 2
      kAXEnabledAttribute,  // 3
      kAXHiddenAttribute,  // 4
      kAXSubroleAttribute,  // 5
      "AXEditable",  // 6
    ] as CFArray

  /// Combined surface check + frame + window number read for `walkedWindow` in one IPC.
  nonisolated(unsafe) private static let windowSurfaceAttrs: CFArray =
    [
      kAXRoleAttribute,  // 0
      kAXSubroleAttribute,  // 1
      kAXPositionAttribute,  // 2
      kAXSizeAttribute,  // 3
      "AXWindowNumber",  // 4
    ] as CFArray

  nonisolated(unsafe) private static let urlDocAttrs: CFArray =
    [kAXURLAttribute, kAXDocumentAttribute] as CFArray
  nonisolated(unsafe) private static let hitTestAttrs: CFArray =
    [kAXRoleAttribute, kAXParentAttribute, kAXSubroleAttribute] as CFArray
  nonisolated(unsafe) private static let editableParentAttrs: CFArray =
    [kAXRoleAttribute, kAXParentAttribute, "AXEditable"] as CFArray
  nonisolated(unsafe) private static let roleChildrenAttrs: CFArray =
    [kAXRoleAttribute, kAXChildrenAttribute] as CFArray
  nonisolated(unsafe) private static let tabScanAttrs: CFArray =
    [kAXRoleAttribute, kAXSubroleAttribute, kAXChildrenAttribute] as CFArray
  nonisolated(unsafe) private static let posSizeAttrs: CFArray =
    [kAXPositionAttribute, kAXSizeAttribute] as CFArray
  nonisolated(unsafe) private static let windowLookupAttrs: CFArray =
    [kAXFocusedWindowAttribute, kAXMainWindowAttribute] as CFArray
  nonisolated(unsafe) private static let roleSubroleAttrs: CFArray =
    [kAXRoleAttribute, kAXSubroleAttribute] as CFArray
  nonisolated(unsafe) private static let windowChromeAttrs: CFArray =
    [kAXCloseButtonAttribute, kAXDefaultButtonAttribute, kAXCancelButtonAttribute] as CFArray
  nonisolated(unsafe) private static let sheetCheckAttrs: CFArray =
    [
      kAXRoleAttribute,  // 0
      kAXSubroleAttribute,  // 1
      kAXPositionAttribute,  // 2
      kAXSizeAttribute,  // 3
      kAXHiddenAttribute,  // 4
      "AXModal",  // 5
      "AXWindowNumber",  // 6
    ] as CFArray
  nonisolated(unsafe) private static let webModalScanAttrs: CFArray =
    [
      kAXRoleAttribute,  // 0
      kAXSubroleAttribute,  // 1
      kAXPositionAttribute,  // 2
      kAXSizeAttribute,  // 3
      kAXHiddenAttribute,  // 4
      "AXModal",  // 5
      kAXChildrenAttribute,  // 6
    ] as CFArray

  /// Per-worker mutable state during Tier-1 tree traversal.
  private struct WalkState: @unchecked Sendable {
    var confirmed: [AdmittedTarget] = []
    var pending: [AdmittedTarget] = []
    var idCounter: Int = 0
  }

  /// Lightweight Tier-1 target collected during the tree walk before Tier-2
  /// detail attributes (`Title`, `Description`, `Value`, `URL`, `Document`)
  /// and optional action checks are resolved in parallel.
  private struct AdmittedTarget: @unchecked Sendable {
    let id: String
    let element: AXUIElement
    let frame: CGRect
    let visibleFrame: CGRect
    let clipRect: CGRect
    let role: String
    let subrole: String?
    let enabled: Bool
    let insideWebArea: Bool
    let isTabAnchor: Bool
    let isTextInput: Bool
    let isWindowChrome: Bool
    let pendingCheck: PendingCheck?

    var semanticTier: Int {
      JumpTarget.semanticTier(role: role, isTextInput: isTextInput)
    }

    var isGenericContainer: Bool {
      semanticTier == 4
    }

    /// Return a copy clipped to `chosenFragment` from `TargetFinalizer.visibleFragment`
    /// so Stage B hit-testing, `multilineAnchorRect`, and commit-time
    /// `resolveHintPoint` never anchor or shift clicks behind a covering window.
    func clipped(to chosenFragment: CGRect) -> AdmittedTarget {
      AdmittedTarget(
        id: id,
        element: element,
        frame: frame,
        visibleFrame: chosenFragment,
        clipRect: chosenFragment,
        role: role,
        subrole: subrole,
        enabled: enabled,
        insideWebArea: insideWebArea,
        isTabAnchor: isTabAnchor,
        isTextInput: isTextInput,
        isWindowChrome: isWindowChrome,
        pendingCheck: pendingCheck)
    }
  }

  enum PendingCheck: Sendable, Equatable {
    /// Kept only when the element exposes `AXPress`.
    case pressAction
    /// Always kept; a UIKit text-input role is a typing surface only when the
    /// element can take keyboard focus (`IOSContent.canTakeKeyboardFocus`).
    case keyboardFocus
  }

  enum AdmissionDecision: Sendable, Equatable {
    case reject
    case confirmed
    case pending(PendingCheck)
  }

  /// What stays constant across one walk.
  private struct WalkEnvironment: Sendable {
    let screenH: CGFloat
    let visible: CGRect
    let pid: pid_t
    let bundleIdentifier: String
    /// A web browser's web areas are pages, held to the semantic allowlist;
    /// any other app's are its own interface.
    let webAreasArePages: Bool
    /// Cooperative cancellation token for background walks.
    let cancellationToken: WalkCancellationToken?

    var isCancelled: Bool {
      cancellationToken?.isCancelled == true
    }
  }

  private struct WalkItem: @unchecked Sendable {
    let element: AXUIElement
    let depth: Int
    let insideClickable: Bool
    let insideWebArea: Bool
    let insideScrollArea: Bool
    let insideExtensionDocument: Bool
    let insideIOSContent: Bool
    let insideAdmittedRow: Bool
    let insideTextInput: Bool
    let insideListbox: Bool
    let clipRect: CGRect
    let idPrefix: String
    /// Whether frontier expansion should keep unpacking this node's children
    /// before handing remaining subtrees to the flat work-stealing pool.
    let expandableInFrontier: Bool
  }

  private enum FrontierEntry: @unchecked Sendable {
    case resolved(confirmed: [AdmittedTarget], pending: [AdmittedTarget])
    case pending(WalkItem)
  }

  public func discover(in context: AppContext) throws -> [JumpTarget] {
    if context.cancellationToken?.isCancelled == true { return [] }
    let app = AXApp.make(pid: context.processID)
    return try GeckoAccessibility.withTree(
      pid: context.processID,
      bundleIdentifier: context.bundleIdentifier,
      app: app
    ) { app in
      try discover(in: context, app: app)
    }
  }

  private func discover(in context: AppContext, app: AXUIElement) throws -> [JumpTarget] {
    if context.cancellationToken?.isCancelled == true { return [] }
    // Wake the target app's a11y engine. Chromium/Electron apps run a lazy/idle
    // accessibility service that only exposes the window-decoration buttons
    // until an assistive technology explicitly signals it's reading the tree.
    // Only runtimes that need it (`AppTraits.needsAccessibilityWake`). Once a
    // process is already woken and confirmed healthy (`accessibilityTreeWoken`),
    // skip the two redundant `SetAttributeValue` IPCs. Gecko is woken by
    // `GeckoAccessibility.withTree` above.
    let traits = AppTraits.of(bundleIdentifier: context.bundleIdentifier, pid: context.processID)
    if traits.needsAccessibilityWake, !context.accessibilityTreeWoken {
      let trueRef = kCFBooleanTrue as CFTypeRef
      _ = AXUIElementSetAttributeValue(
        app, "AXEnhancedUserInterface" as CFString, trueRef)
      _ = AXUIElementSetAttributeValue(
        app, "AXManualAccessibility" as CFString, trueRef)
    }
    let screenH = ScreenSpace.primaryHeight

    let clip = context.frontWindowFrame
    guard !clip.isNull else { return [] }

    let roots: [AXUIElement]
    switch context.walkRoot {
    case .focusedWindow:
      guard let focusedWindow = context.walkedWindow ?? Self.focusedOrFirstWindow(in: app)
      else { return [] }
      roots = [focusedWindow]
    case .elementsInFrame:
      roots = Self.topLevelElements(in: app, meeting: clip, screenH: screenH)
    case .openMenus:
      roots = context.menus
    }

    let environment = WalkEnvironment(
      screenH: screenH,
      visible: clip,
      pid: context.processID,
      bundleIdentifier: context.bundleIdentifier,
      webAreasArePages: traits.isWebBrowser,
      cancellationToken: context.cancellationToken)

    if environment.isCancelled { return [] }

    // Tier 1: selective container-chain frontier expansion followed by ONE flat
    // work-stealing walk across at most `maxWalkWorkers` (6) workers — zero
    // nested `concurrentPerform`, preserving exact DFS order.
    let walked = walkRootsFlat(roots, environment: environment)
    if environment.isCancelled { return [] }

    // Filter AND clip against known unoccluded window fragments BEFORE Stage B
    // hit-testing and Tier-2 ARIA string reads so occluded targets never pay
    // them and `multilineAnchorRect` / `resolveHintPoint` never shift a click
    // behind a covering window.
    let visibleConfirmed: [AdmittedTarget]
    let visiblePending: [AdmittedTarget]
    if let regions = context.visibleRegions {
      visibleConfirmed = walked.confirmed.compactMap { item in
        guard
          let chosen = TargetFinalizer.visibleFragment(
            frame: item.frame,
            visibleFrame: item.visibleFrame,
            isWindowChrome: item.isWindowChrome,
            isTextInput: item.isTextInput,
            in: regions)
        else { return nil }
        return item.clipped(to: chosen)
      }
      visiblePending = walked.pending.compactMap { item in
        guard
          let chosen = TargetFinalizer.visibleFragment(
            frame: item.frame,
            visibleFrame: item.visibleFrame,
            isWindowChrome: item.isWindowChrome,
            isTextInput: item.isTextInput,
            in: regions)
        else { return nil }
        return item.clipped(to: chosen)
      }
    } else {
      visibleConfirmed = walked.confirmed
      visiblePending = walked.pending
    }

    // Pre-dedup tentative `.pressAction` candidates against already-confirmed
    // semantic controls before paying Stage B hit-test and `AXUIElementCopyActionNames` IPCs.
    let unshadowedPending: [AdmittedTarget]
    if visibleConfirmed.isEmpty || visiblePending.isEmpty {
      unshadowedPending = visiblePending
    } else {
      let confirmedSpec = visibleConfirmed.map {
        PreDedupCandidate(
          frame: $0.frame, semanticTier: $0.semanticTier, isPressAction: false)
      }
      let pendingSpec = visiblePending.map {
        PreDedupCandidate(
          frame: $0.frame, semanticTier: $0.semanticTier,
          isPressAction: $0.pendingCheck == .pressAction)
      }
      let kept = Self.unshadowedPendingIndices(confirmed: confirmedSpec, pending: pendingSpec)
      unshadowedPending = kept.map { visiblePending[$0] }
    }

    if environment.isCancelled { return [] }

    // Stage B: parallel 6-worker pre-display `AXUIElementCopyElementAtPosition`
    // verification with shared per-walk `AXParentCache` and fail-open
    // calibration. Runs after `visibleFragment` + Tier-1 pre-dedup and BEFORE
    // Tier-2 `detailAttrs` / `boundsForRange` reads.
    let hitTestedConfirmed: [AdmittedTarget]
    let hitTestedPending: [AdmittedTarget]
    if Self.shouldRunPreDisplayHitTest(frontWindowFrame: clip, displays: context.displays) {
      let combined = visibleConfirmed + unshadowedPending
      let confirmedCount = visibleConfirmed.count
      let survivingIndices = Self.survivingPreDisplayHitTestIndices(
        items: combined, application: app, environment: environment)
      if environment.isCancelled { return [] }
      var keptConfirmed: [AdmittedTarget] = []
      var keptPending: [AdmittedTarget] = []
      keptConfirmed.reserveCapacity(min(confirmedCount, survivingIndices.count))
      keptPending.reserveCapacity(min(unshadowedPending.count, survivingIndices.count))
      for idx in survivingIndices {
        if idx < confirmedCount {
          keptConfirmed.append(visibleConfirmed[idx])
        } else {
          keptPending.append(unshadowedPending[idx - confirmedCount])
        }
      }
      hitTestedConfirmed = keptConfirmed
      hitTestedPending = keptPending
    } else {
      hitTestedConfirmed = visibleConfirmed
      hitTestedPending = unshadowedPending
    }

    if environment.isCancelled { return [] }

    // Tier 2: resolve action/focus checks and fetch detail attributes
    // (`Title`, `Description`, `Value`, `URL`, `Document`) ONLY for surviving
    // visible targets, in one flat bounded parallel pass.
    var targets = resolveTargets(
      confirmed: hitTestedConfirmed, pending: hitTestedPending, environment: environment)
    if environment.isCancelled { return [] }

    // Non-tmux terminal AX link extraction: when walking an `AXTextArea` inside
    // a declared terminal emulator (Terminal.app, Ghostty, iTerm2), scan its
    // visible text range for URLs/paths and emit `FlashTerminalLink` targets
    // clipped to `visibleRegions`.
    if TerminalAXLinkExtractor.isSupportedTerminal(bundleIdentifier: context.bundleIdentifier) {
      let textAreas = hitTestedConfirmed.filter { $0.role == "AXTextArea" }
      for item in textAreas {
        if environment.isCancelled { return [] }
        let links = TerminalAXLinkExtractor.extractTargets(
          from: item.element,
          textAreaVisibleFrame: item.visibleFrame,
          visibleRegions: context.visibleRegions,
          pid: context.processID,
          bundleIdentifier: context.bundleIdentifier,
          screenH: screenH,
          idPrefix: item.id,
          providerID: identifier,
          cancellationToken: environment.cancellationToken)
        targets.append(contentsOf: links)
      }
    }

    return targets
  }

  /// Minimum calibration probes before concluding an app's AX hit-testing is
  /// broken/unsupported and calibrating fail-open for the rest of the walk.
  static let hitTestCalibrationThreshold: Int = 3

  /// Pre-display hit-testing is skipped when `frontWindowFrame` has zero
  /// intersection with any display in `displays` (preserving off-display
  /// `FirefoxHarness` and headless tests).
  static func shouldRunPreDisplayHitTest(
    frontWindowFrame: CGRect,
    displays: [AppContext.Display]
  ) -> Bool {
    guard !frontWindowFrame.isNull, !frontWindowFrame.isEmpty, !displays.isEmpty else {
      return false
    }
    return displays.contains { display in
      let overlap = display.frame.intersection(frontWindowFrame)
      return !overlap.isNull && overlap.width > 0 && overlap.height > 0
    }
  }

  /// Spatially spread indices used to calibrate whether the app implements
  /// working `AXUIElementCopyElementAtPosition` (first, middle, last).
  static func hitTestCalibrationIndices(count: Int, sampleCount: Int = hitTestCalibrationThreshold)
    -> [Int]
  {
    guard count > 0, sampleCount > 0 else { return [] }
    if count <= sampleCount { return Array(0..<count) }
    if sampleCount == 1 { return [0] }
    var indices: [Int] = []
    indices.reserveCapacity(sampleCount)
    for step in 0..<sampleCount {
      let idx = (step * (count - 1)) / (sampleCount - 1)
      if !indices.contains(idx) { indices.append(idx) }
    }
    return indices
  }

  /// Pure pre-display hit-test filter with fail-open calibration: if the first
  /// `>= calibrationThreshold` spatially spread probes yield 0 `.matches`,
  /// calibrates fail-open and preserves all items untouched so broken AX
  /// hit-testing never wipes out an app.
  static func filterByPreDisplayHitTest<Item>(
    items: [Item],
    calibrationThreshold: Int = hitTestCalibrationThreshold,
    isCancelled: () -> Bool = { false },
    probe: (Item) -> HintHitTestOutcome
  ) -> [Item] {
    guard !items.isEmpty, !isCancelled() else { return [] }
    if items.count >= calibrationThreshold {
      let calIndices = hitTestCalibrationIndices(
        count: items.count, sampleCount: calibrationThreshold)
      var calOutcomes: [Int: HintHitTestOutcome] = [:]
      calOutcomes.reserveCapacity(calIndices.count)
      var matches = 0
      for idx in calIndices {
        if isCancelled() { return [] }
        let outcome = probe(items[idx])
        calOutcomes[idx] = outcome
        if outcome == .matches { matches += 1 }
      }
      if calIndices.count >= calibrationThreshold && matches == 0 {
        return items
      }
      var kept: [Item] = []
      kept.reserveCapacity(items.count)
      for (idx, item) in items.enumerated() {
        if isCancelled() { return [] }
        let outcome = calOutcomes[idx] ?? probe(item)
        if outcome != .foreign {
          kept.append(item)
        }
      }
      return kept
    }
    var kept: [Item] = []
    kept.reserveCapacity(items.count)
    for item in items {
      if isCancelled() { return [] }
      if probe(item) != .foreign {
        kept.append(item)
      }
    }
    return kept
  }

  /// Probe points inside `visibleFrame` for Stage B pre-display hit-testing:
  /// center first (1 IPC for visible controls), followed by interior edge /
  /// corner alternates only if the center hits a foreign child or margin.
  static func preDisplayProbePoints(for visibleFrame: CGRect, isTall: Bool) -> [CGPoint] {
    guard !visibleFrame.isNull, visibleFrame.width > 0, visibleFrame.height > 0 else { return [] }
    let insetX = min(6, visibleFrame.width / 4)
    let insetY = min(6, visibleFrame.height / 4)
    let center = CGPoint(x: visibleFrame.midX, y: visibleFrame.midY)
    let alternates: [CGPoint]
    if isTall {
      alternates = [
        CGPoint(x: visibleFrame.maxX - insetX, y: visibleFrame.maxY - insetY),
        CGPoint(x: visibleFrame.minX + insetX, y: visibleFrame.minY + insetY),
        CGPoint(x: visibleFrame.minX + insetX, y: visibleFrame.maxY - insetY),
        CGPoint(x: visibleFrame.maxX - insetX, y: visibleFrame.minY + insetY),
      ]
    } else {
      alternates = [
        CGPoint(x: visibleFrame.minX + insetX, y: visibleFrame.midY),
        CGPoint(x: visibleFrame.maxX - insetX, y: visibleFrame.midY),
      ]
    }
    var points = [center]
    for point in alternates
    where !points.contains(where: { abs($0.x - point.x) < 1 && abs($0.y - point.y) < 1 }) {
      points.append(point)
    }
    return points
  }

  private static func probePreDisplayHitTest(
    item: AdmittedTarget,
    application: AXUIElement,
    screenH: CGFloat,
    windowFrame: CGRect,
    parentCache: AXParentCache
  ) -> HintHitTestOutcome {
    let isTall = item.visibleFrame.height > Self.singleLineWebControlMaxHeight
    let points = preDisplayProbePoints(for: item.visibleFrame, isTall: isTall)
    guard !points.isEmpty else { return .unavailable }
    for point in points {
      let outcome = hitTestOutcome(
        application: application,
        element: item.element,
        at: point,
        screenH: screenH,
        allowsInteractiveDescendants: false,
        windowFrame: windowFrame,
        parentCache: parentCache)
      switch outcome {
      case .matches: return .matches
      case .unavailable: return .unavailable
      case .foreign: continue
      }
    }
    return .foreign
  }

  /// Parallel 6-worker Stage B pre-display hit-testing with shared per-walk
  /// `AXParentCache`, cooperative cancellation, and fail-open calibration.
  private static func survivingPreDisplayHitTestIndices(
    items: [AdmittedTarget],
    application: AXUIElement,
    environment: WalkEnvironment
  ) -> [Int] {
    guard !items.isEmpty, !environment.isCancelled else { return [] }
    let parentCache = AXParentCache()
    let screenH = environment.screenH
    let windowFrame = environment.visible
    let total = items.count
    var outcomes = [HintHitTestOutcome?](repeating: nil, count: total)

    func runBatch(_ indices: [Int]) {
      guard !indices.isEmpty, !environment.isCancelled else { return }
      if indices.count == 1 {
        let idx = indices[0]
        outcomes[idx] = probePreDisplayHitTest(
          item: items[idx], application: application, screenH: screenH,
          windowFrame: windowFrame, parentCache: parentCache)
        return
      }
      let width = min(indices.count, Self.maxWalkWorkers)
      let cursor = OSAllocatedUnfairLock(initialState: 0)
      outcomes.withUnsafeMutableBufferPointer { buf in
        nonisolated(unsafe) let slots = buf
        DispatchQueue.concurrentPerform(iterations: width) { _ in
          while !environment.isCancelled {
            let i = cursor.withLock { next -> Int in
              let current = next
              next += 1
              return current
            }
            guard i < indices.count else { break }
            let idx = indices[i]
            slots[idx] = Self.probePreDisplayHitTest(
              item: items[idx], application: application, screenH: screenH,
              windowFrame: windowFrame, parentCache: parentCache)
          }
        }
      }
    }

    if total >= Self.hitTestCalibrationThreshold {
      let calIndices = hitTestCalibrationIndices(
        count: total, sampleCount: Self.hitTestCalibrationThreshold)
      runBatch(calIndices)
      if environment.isCancelled { return [] }
      let matches = calIndices.reduce(0) { $0 + (outcomes[$1] == .matches ? 1 : 0) }
      if calIndices.count >= Self.hitTestCalibrationThreshold && matches == 0 {
        return Array(0..<total)
      }
      let calSet = Set(calIndices)
      let remaining = (0..<total).filter { !calSet.contains($0) }
      runBatch(remaining)
    } else {
      runBatch(Array(0..<total))
    }

    if environment.isCancelled { return [] }
    var kept: [Int] = []
    kept.reserveCapacity(total)
    for idx in 0..<total {
      if outcomes[idx] != .foreign {
        kept.append(idx)
      }
    }
    return kept
  }

  /// The window a walk of `pid` covers — its focused, main or first top-level
  /// surface — with its frame (NSScreen coords), so the visible-area step can
  /// scope hints to that same window rather than to whichever of the app's
  /// windows is frontmost: a tooltip or hover card above it has no targets,
  /// and clipping the walk to it left none at all. The walk then starts at
  /// this element (`AppContext.walkedWindow`) instead of resolving it again.
  public struct WalkedWindow {
    public let element: AXUIElement
    public let frame: CGRect
    /// WindowServer `CGWindowID` (`AXWindowNumber`), batched into
    /// `windowSurfaceAttrs` with zero extra AX IPCs.
    public let windowNumber: CGWindowID?

    public init(element: AXUIElement, frame: CGRect, windowNumber: CGWindowID? = nil) {
      self.element = element
      self.frame = frame
      self.windowNumber = windowNumber
    }
  }

  public static func walkedWindow(
    pid: pid_t, bundleIdentifier: String?, screenH: CGFloat
  ) -> WalkedWindow? {
    GeckoAccessibility.withTree(pid: pid, bundleIdentifier: bundleIdentifier) { app in
      walkedWindow(in: app, screenH: screenH)
    }
  }

  /// Resolve the walked window, its frame, and its `AXWindowNumber` inside an
  /// already-open `GeckoAccessibility.withTree` scope, combining the top-level
  /// surface check, position/size, and window number read into one 5-attribute
  /// batch IPC.
  public static func walkedWindow(in app: AXUIElement, screenH: CGFloat) -> WalkedWindow? {
    if let values = AXBatchValues.read(app, attributes: windowLookupAttrs, expectedCount: 2) {
      for index in 0..<2 {
        if let window = values.element(index),
          let info = topLevelSurfaceInfo(of: window, screenH: screenH)
        {
          if let overlay = activeModalSheet(
            of: window, parentWindowNumber: info.windowNumber, screenH: screenH)
          {
            return overlay
          }
          return WalkedWindow(
            element: window, frame: info.frame, windowNumber: info.windowNumber)
        }
      }
    }
    var windowsRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRaw)
      == .success,
      let windows = windowsRaw as? [AXUIElement]
    {
      for window in windows {
        if let info = topLevelSurfaceInfo(of: window, screenH: screenH) {
          if let overlay = activeModalSheet(
            of: window, parentWindowNumber: info.windowNumber, screenH: screenH)
          {
            return overlay
          }
          return WalkedWindow(
            element: window, frame: info.frame, windowNumber: info.windowNumber)
        }
      }
    }
    return nil
  }

  /// The open menus to walk, with their frames: `recorded` (the menus the
  /// app reported opening; Firefox's context menu is reachable no other way)
  /// and any `AXMenu` child of the application element (Cocoa's), each once.
  /// A menu with no on-screen frame has closed and is dropped.
  public static func openMenus(
    in app: AXUIElement, recorded: [AXUIElement], screenH: CGFloat
  ) -> [(element: AXUIElement, frame: CGRect)] {
    let children = AXAttribute.children(app).filter {
      AXAttribute.role($0) == (kAXMenuRole as String)
    }
    var seen: [AXUIElement] = []
    for menu in recorded + children where !seen.contains(menu) { seen.append(menu) }
    return seen.compactMap { menu in
      guard let frame = axFrame(of: menu, screenH: screenH, minimumSide: 0) else { return nil }
      return (menu, frame)
    }
  }

  static func focusedOrFirstWindow(in app: AXUIElement) -> AXUIElement? {
    if let values = AXBatchValues.read(app, attributes: windowLookupAttrs, expectedCount: 2) {
      for index in 0..<2 {
        if let window = values.element(index), isTopLevelInteractionSurface(window) {
          return activeModalSheet(of: window) ?? window
        }
      }
    }
    var windowsRaw: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRaw)
      == .success,
      let windows = windowsRaw as? [AXUIElement],
      let window = windows.first(where: { isTopLevelInteractionSurface($0) })
    {
      return activeModalSheet(of: window) ?? window
    }
    return nil
  }

  private static func activeModalSheet(of window: AXUIElement, depth: Int = 0) -> AXUIElement? {
    activeModalSheet(
      of: window, parentWindowNumber: nil, screenH: ScreenSpace.primaryHeight, depth: depth)?
      .element
  }

  /// Minimum dimensions for a visible `AXPopover` or `AXModal == true` dialog
  /// child to scope native window discovery.
  static let minimumNativeOverlayWidth: CGFloat = 40
  static let minimumNativeOverlayHeight: CGFloat = 30

  private static func activeModalSheet(
    of window: AXUIElement,
    parentWindowNumber: CGWindowID?,
    screenH: CGFloat,
    depth: Int = 0
  ) -> WalkedWindow? {
    guard depth < 4 else { return nil }
    var sheetsRaw: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(
      window, "AXSheets" as CFString, &sheetsRaw)
    let sheets: [AXUIElement]? =
      status == .success ? (sheetsRaw as? [AXUIElement] ?? []) : nil
    var resolvedFrame: CGRect?
    var resolvedWindowNumber: CGWindowID?

    let selected: AXUIElement? = selectModalOverlay(
      sheets: sheets,
      directChildren: {
        let children = AXAttribute.children(window)
        return children.count <= 32 ? children : []
      },
      isVisibleSheet: { element in
        if let info = Self.visibleOverlayInfo(
          element, acceptAnySheet: true, screenH: screenH)
        {
          resolvedFrame = info.frame
          resolvedWindowNumber = info.windowNumber
          return true
        }
        return false
      },
      isVisibleChildOverlay: { element, includeSheets in
        if let info = Self.visibleOverlayInfo(
          element, acceptAnySheet: false, includeSheets: includeSheets, screenH: screenH)
        {
          resolvedFrame = info.frame
          resolvedWindowNumber = info.windowNumber
          return true
        }
        return false
      })
    guard let selected else { return nil }
    let effectiveWindowNumber = resolvedWindowNumber ?? parentWindowNumber
    if let nested = activeModalSheet(
      of: selected, parentWindowNumber: effectiveWindowNumber, screenH: screenH, depth: depth + 1)
    {
      return nested
    }
    guard let frame = resolvedFrame ?? axFrame(of: selected, screenH: screenH) else { return nil }
    return WalkedWindow(element: selected, frame: frame, windowNumber: effectiveWindowNumber)
  }

  /// Pure sheet selection: prefers visible elements reported in `AXSheets`
  /// (topmost / last first); falls back to direct `AXSheet` children only when
  /// `AXSheets` is unsupported (`nil`).
  static func selectModalSheet<Element>(
    sheets: [Element]?,
    directChildren: () -> [Element],
    isVisibleSheet: (Element, _ requireSheetRole: Bool) -> Bool
  ) -> Element? {
    if let sheets {
      return sheets.reversed().first { isVisibleSheet($0, false) }
    }
    return directChildren().reversed().first { isVisibleSheet($0, true) }
  }

  /// Pure Stage A native modal & popover overlay selector: checks visible
  /// `AXSheets` first (topmost first), then scans direct children for a visible
  /// `AXPopover`, `AXModal == true` dialog, or (when `AXSheets` is unsupported)
  /// direct `AXSheet`.
  static func selectModalOverlay<Element>(
    sheets: [Element]?,
    directChildren: () -> [Element],
    isVisibleSheet: (Element) -> Bool,
    isVisibleChildOverlay: (Element, _ includeSheets: Bool) -> Bool
  ) -> Element? {
    if let sheets, let visibleSheet = sheets.reversed().first(where: isVisibleSheet) {
      return visibleSheet
    }
    let includeSheets = sheets == nil
    return directChildren().reversed().first { isVisibleChildOverlay($0, includeSheets) }
  }

  /// Pure qualification predicate for native modal/popover child overlays.
  static func isQualifyingNativeOverlay(
    role: String?,
    subrole: String?,
    isModal: Bool,
    hidden: Bool,
    frame: CGRect?,
    acceptAnySheet: Bool,
    includeSheets: Bool
  ) -> Bool {
    guard !hidden, let frame, !frame.isNull, !frame.isEmpty else { return false }
    if acceptAnySheet { return true }
    if includeSheets && (role == (kAXSheetRole as String) || subrole == "AXSheet") {
      return true
    }
    let isPopover = role == "AXPopover" || subrole == "AXPopover"
    if isPopover || isModal {
      return frame.width >= minimumNativeOverlayWidth && frame.height >= minimumNativeOverlayHeight
    }
    return false
  }

  private static func visibleOverlayInfo(
    _ element: AXUIElement,
    acceptAnySheet: Bool,
    includeSheets: Bool = false,
    screenH: CGFloat
  ) -> (frame: CGRect, windowNumber: CGWindowID?)? {
    guard let vals = AXBatchValues.read(element, attributes: sheetCheckAttrs, expectedCount: 7)
    else { return nil }
    let hidden = vals.bool(4) == true
    let role = vals.string(0)
    let subrole = vals.string(1)
    let isModal = vals.bool(5) == true
    let frame: CGRect? =
      if let posValue = vals.axValue(2), let sizeValue = vals.axValue(3) {
        frameFromAX(pos: posValue, size: sizeValue, screenH: screenH)
      } else {
        nil
      }
    guard
      let frame,
      isQualifyingNativeOverlay(
        role: role,
        subrole: subrole,
        isModal: isModal,
        hidden: hidden,
        frame: frame,
        acceptAnySheet: acceptAnySheet,
        includeSheets: includeSheets)
    else { return nil }
    return (frame, vals.windowNumber(6))
  }

  /// The app's windows whose frames meet `clip` — at least half of the
  /// smaller of the two overlapping — or, for an agent that exposes none
  /// there, its other top-level children that do (never its menu bar).
  static func topLevelElements(
    in app: AXUIElement, meeting clip: CGRect, screenH: CGFloat
  ) -> [AXUIElement] {
    func meetsClip(_ element: AXUIElement) -> Bool {
      guard let frame = axFrame(of: element, screenH: screenH) else { return false }
      let overlap = frame.intersection(clip)
      guard !overlap.isNull, frame.width > 0, frame.height > 0 else { return false }
      let smaller = min(frame.width * frame.height, clip.width * clip.height)
      return overlap.width * overlap.height >= smaller / 2
    }
    var raw: CFTypeRef?
    if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
      let windows = raw as? [AXUIElement]
    {
      let matching = windows.filter(meetsClip)
      if !matching.isEmpty { return matching }
    }
    raw = nil
    guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &raw) == .success,
      let children = raw as? [AXUIElement]
    else { return [] }
    return children.filter { role(of: $0) != (kAXMenuBarRole as String) && meetsClip($0) }
  }

  private static func axFrame(
    of element: AXUIElement, screenH: CGFloat, minimumSide: CGFloat = 3
  ) -> CGRect? {
    guard let values = AXBatchValues.read(element, attributes: posSizeAttrs, expectedCount: 2),
      let pos = values.axValue(0), let size = values.axValue(1)
    else { return nil }
    return frameFromAX(pos: pos, size: size, screenH: screenH, minimumSide: minimumSide)
  }

  private static func topLevelSurfaceInfo(
    of element: AXUIElement, screenH: CGFloat
  ) -> (frame: CGRect, windowNumber: CGWindowID?)? {
    guard let values = AXBatchValues.read(element, attributes: windowSurfaceAttrs, expectedCount: 5)
    else { return nil }
    let matchesSurface: Bool
    if let role = values.string(0), topLevelInteractionSurfaceRoles.contains(role) {
      matchesSurface = true
    } else if let subrole = values.string(1), topLevelInteractionSurfaceSubroles.contains(subrole) {
      matchesSurface = true
    } else {
      matchesSurface = false
    }
    guard matchesSurface, let pos = values.axValue(2), let size = values.axValue(3),
      let frame = frameFromAX(pos: pos, size: size, screenH: screenH)
    else {
      return nil
    }
    return (frame, values.windowNumber(4))
  }

  private static func isTopLevelInteractionSurface(_ element: AXUIElement) -> Bool {
    guard let values = AXBatchValues.read(element, attributes: roleSubroleAttrs, expectedCount: 2)
    else { return false }
    if let role = values.string(0), topLevelInteractionSurfaceRoles.contains(role) {
      return true
    }
    guard let subrole = values.string(1) else { return false }
    return topLevelInteractionSurfaceSubroles.contains(subrole)
  }

  private static let topLevelInteractionSurfaceRoles: Set<String> = [
    "AXWindow",
    "AXPopover",
  ]

  private static let topLevelInteractionSurfaceSubroles: Set<String> = [
    "AXDialog",
    "AXFloatingWindow",
    "AXPopover",
    "AXSheet",
    "AXSystemDialog",
  ]

  /// Window controls that are also attributes, so a tree that omits them as
  /// children still gets a hint. Help is a child (`AXHelpButton`), not an
  /// attribute. Minimize and zoom stay out: only the close button, and a
  /// dialog's default and cancel buttons, are hint targets of this kind.
  static let windowChromeSubroles: Set<String> = [
    "AXCloseButton", "AXHelpButton", "AXDefaultButton", "AXCancelButton",
  ]

  /// Container roles that may hold descendant targets and therefore warrant a
  /// single-attribute `kAXChildrenAttribute` retry when a batched IPC returns
  /// a transient error placeholder (Firefox's `AXTabPanel`). Leaves never pay
  /// a second IPC.
  static let containerRolesForChildrenRetry: Set<String> = [
    "AXWindow", "AXSheet", "AXDrawer", "AXPopover", "AXApplication",
    "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXBrowser",
    "AXWebArea", "AXDocument", "AXTabGroup", "AXTabPanel", "AXToolbar",
    "AXTable", "AXOutline", "AXList", "AXListItem", "AXRow", "AXCell",
    "AXColumn", "AXGrid", "AXRadioGroup", "AXMenu", "AXMenuBar",
    "AXMenuBarItem", "AXMenuItem", "AXSection", "AXHeading", "AXUnknown",
  ]

  static func shouldRetryMissingChildren(role: String?) -> Bool {
    guard let role else { return false }
    return containerRolesForChildrenRetry.contains(role)
  }

  /// Title-bar and dialog buttons sit on the window's edge. A clip that is
  /// the content rect leaves their centre a few points outside; a real
  /// control is still within a title bar of the clip.
  static func acceptsHintCenter(_ center: CGPoint, visible: CGRect, subrole: String?) -> Bool {
    guard !visible.isNull, !visible.isEmpty else { return false }
    if visible.containsInclusive(center) { return true }
    guard let subrole, windowChromeSubroles.contains(subrole) else { return false }
    return visible.insetBy(dx: -28, dy: -28).containsInclusive(center)
  }

  /// Narrow the active viewport clip when descending into a scrollable or
  /// document viewport:
  /// - `AXWebArea` (top-level page and nested `<iframe>`), preventing scrolled-off
  ///   web links from ghosting over browser toolbars or tab strips.
  /// - `AXScrollArea` across native, Electron, and browser fallback walks so
  ///   scrolled-off items inside overflow containers never leak outside them.
  static func childClipRect(
    currentClip: CGRect,
    role: String?,
    frame: CGRect?,
    insideWebArea: Bool,
    webAreasArePages: Bool
  ) -> CGRect {
    _ = insideWebArea
    _ = webAreasArePages
    guard !currentClip.isNull, !currentClip.isEmpty,
      let frame, frame.width >= 3, frame.height >= 3
    else { return currentClip }
    let clipsDescendants = role == "AXWebArea" || role == "AXScrollArea"
    guard clipsDescendants else { return currentClip }
    let narrowed = currentClip.intersection(frame)
    return narrowed.isNull ? .null : narrowed
  }

  /// Visibility gate for Tier-1 admission, returning the clipped visible frame
  /// (or the unclipped frame for title-bar window chrome outside the content
  /// clip) when admitted, or nil when offscreen.
  static func admittedVisibleFrame(
    for frame: CGRect,
    in clip: CGRect,
    subrole: String?,
    depth: Int,
    insideScrollOrWeb: Bool,
    isTextInput: Bool
  ) -> CGRect? {
    guard !clip.isNull, !clip.isEmpty else { return nil }
    let center = CGPoint(x: frame.midX, y: frame.midY)
    let clipped = frame.intersection(clip)
    let chromeSubrole = (depth <= 2 && !insideScrollOrWeb) ? subrole : nil
    if acceptsHintCenter(center, visible: clip, subrole: chromeSubrole) {
      if clipped.isNull || (!clip.containsInclusive(center) && chromeSubrole != nil) {
        return frame
      }
      return clipped
    }
    let allowsPartial =
      isTextInput
      || frame.height > clip.height * 0.4
      || frame.width > clip.width * 0.4
    guard allowsPartial,
      !clipped.isNull,
      clipped.width >= 12,
      clipped.height >= 12
    else { return nil }
    return clipped
  }

  /// Whether an `AXList` represents an interactive ARIA `role="listbox"`
  /// (Chromium uses no subrole; Gecko uses `AXUnknown`), as opposed to a
  /// static content/description list (`AXContentList`, `AXDescriptionList`).
  static func isListboxContainer(role: String?, subrole: String?) -> Bool {
    guard role == "AXList" else { return false }
    guard let subrole, !subrole.isEmpty else { return true }
    return subrole == "AXUnknown"
  }

  /// Pure Tier-1 admission rule for confirmed vs pending targets.
  static func admissionDecision(
    role: String,
    subrole: String? = nil,
    enabled: Bool,
    insideWebArea: Bool,
    insideAdmittedRow: Bool,
    insideIOSContent: Bool,
    isTextInput: Bool,
    isEditableGroup: Bool,
    isExtensionPopupPressRole: Bool,
    isAppWebPressContainer: Bool,
    isListboxOption: Bool = false
  ) -> AdmissionDecision {
    let isRowOrCell = role == "AXRow" || role == "AXCell"
    let isOutlineRow = role == "AXRow" && subrole == "AXOutlineRow"
    if enabled {
      if isOutlineRow || isListboxOption {
        return .confirmed
      }
      if !isEditableGroup
        && (role == "AXImage"
          || (insideWebArea && isRowOrCell)
          || (!insideWebArea && insideAdmittedRow && role == "AXCell")
          || isExtensionPopupPressRole
          || isAppWebPressContainer)
      {
        return .pending(.pressAction)
      }
      if isTextInput, insideIOSContent {
        return .pending(.keyboardFocus)
      }
      return .confirmed
    }
    if isRowOrCell {
      return .pending(.pressAction)
    }
    return .reject
  }

  /// Anchor rect for a wrapped multi-line web link using its first character's
  /// bounds intersected with `visibleFrame`, so badge placement and click aim
  /// land on the visible first line instead of empty union whitespace.
  static func multilineAnchorRect(
    frame: CGRect, visibleFrame: CGRect, firstChar: CGRect?
  ) -> CGRect? {
    guard let firstChar,
      frame.height > firstChar.height * 1.5
    else { return nil }
    let visFirst = firstChar.intersection(visibleFrame)
    guard !visFirst.isNull, visFirst.width > 0, visFirst.height >= 4 else { return nil }
    let width = min(visibleFrame.maxX - visFirst.minX, max(visFirst.width, 40))
    guard width > 0 else { return nil }
    return CGRect(x: visFirst.minX, y: visFirst.minY, width: width, height: visFirst.height)
  }

  /// Close, default, and cancel buttons the window exposes only as attributes,
  /// read in one batched IPC instead of three. A button that is already a
  /// child is left to the ordinary walk.
  private static func windowChromeButtons(
    missingFrom children: [AXUIElement], of window: AXUIElement
  ) -> [AXUIElement] {
    guard let values = AXBatchValues.read(window, attributes: windowChromeAttrs, expectedCount: 3)
    else { return [] }
    var extra: [AXUIElement] = []
    for index in 0..<3 {
      guard let button = values.element(index) else { continue }
      let alreadyListed =
        children.contains { CFEqual($0, button) } || extra.contains { CFEqual($0, button) }
      if alreadyListed { continue }
      extra.append(button)
    }
    return extra
  }

  /// Flat bounded parallel walk preserving exact DFS pre-order.
  ///
  /// Selectively expands structural container chains (`AXWindow -> AXGroup ->
  /// AXTabPanel -> AXScrollArea -> AXWebArea`) up to depth 8 — ignoring leaf /
  /// tab-strip counts in sibling subtrees like `AXTabGroup` — so `AXWebArea`'s
  /// direct children fan out evenly across all `maxWalkWorkers` (6) workers
  /// while preserving exact DFS pre-order.
  private func walkRootsFlat(
    _ roots: [AXUIElement], environment: WalkEnvironment
  ) -> WalkState {
    var frontier: [FrontierEntry] = roots.enumerated().map { index, root in
      .pending(
        WalkItem(
          element: root,
          depth: 0,
          insideClickable: false,
          insideWebArea: false,
          insideScrollArea: false,
          insideExtensionDocument: false,
          insideIOSContent: false,
          insideAdmittedRow: false,
          insideTextInput: false,
          insideListbox: false,
          clipRect: environment.visible,
          idPrefix: index == 0 ? "r" : "r\(index)",
          expandableInFrontier: true))
    }

    for round in 0..<Self.maxFrontierExpandDepth {
      if environment.isCancelled { return WalkState() }
      var expandPositions: [Int] = []
      var webAreaPendingCount = 0
      for (idx, entry) in frontier.enumerated() {
        if case .pending(let item) = entry {
          if item.insideWebArea { webAreaPendingCount += 1 }
          if item.expandableInFrontier && item.depth < Self.maxFrontierExpandDepth {
            expandPositions.append(idx)
          }
        }
      }
      if expandPositions.isEmpty { break }
      // Stop expanding if the structural container frontier itself fans out
      // past 48 nodes (sibling tab strips and toolbars are already excluded
      // via `expandableInFrontier == false`).
      if round > 0, expandPositions.count > 48 { break }
      // Once `AXWebArea` content is already split across at least
      // `maxWalkWorkers` pending subtrees, stop expanding `insideWebArea`
      // containers so workers immediately start draining them in parallel.
      if webAreaPendingCount >= Self.maxWalkWorkers {
        expandPositions.removeAll { pos in
          if case .pending(let item) = frontier[pos], item.insideWebArea { return true }
          return false
        }
        if expandPositions.isEmpty { break }
      }

      let itemsToExpand = expandPositions.map { pos -> WalkItem in
        guard case .pending(let item) = frontier[pos] else {
          preconditionFailure("expected pending frontier entry")
        }
        return item
      }

      var expanded = [
        (confirmed: [AdmittedTarget], pending: [AdmittedTarget], children: [WalkItem])
      ](
        repeating: ([], [], []), count: itemsToExpand.count)
      if itemsToExpand.count == 1 {
        expanded[0] = visitSingleNode(
          itemsToExpand[0], environment: environment, idSlot: "r\(round)")
      } else {
        let width = min(itemsToExpand.count, Self.maxWalkWorkers)
        let cursor = OSAllocatedUnfairLock(initialState: 0)
        expanded.withUnsafeMutableBufferPointer { buf in
          nonisolated(unsafe) let slots = buf
          DispatchQueue.concurrentPerform(iterations: width) { _ in
            while !environment.isCancelled {
              let i = cursor.withLock { next -> Int in
                let current = next
                next += 1
                return current
              }
              guard i < itemsToExpand.count else { break }
              slots[i] = self.visitSingleNode(
                itemsToExpand[i], environment: environment, idSlot: "e\(round)n\(i)")
            }
          }
        }
      }
      if environment.isCancelled { return WalkState() }

      var nextFrontier: [FrontierEntry] = []
      nextFrontier.reserveCapacity(frontier.count + expanded.reduce(0) { $0 + $1.children.count })
      var expandIdx = 0
      for (pos, entry) in frontier.enumerated() {
        if expandIdx < expandPositions.count, expandPositions[expandIdx] == pos {
          let result = expanded[expandIdx]
          expandIdx += 1
          if !result.confirmed.isEmpty || !result.pending.isEmpty {
            nextFrontier.append(.resolved(confirmed: result.confirmed, pending: result.pending))
          }
          for (childIdx, child) in result.children.enumerated() {
            let childPrefix =
              child.idPrefix == "r" ? "f\(round)c\(childIdx)" : "\(child.idPrefix)c\(childIdx)"
            nextFrontier.append(
              .pending(
                WalkItem(
                  element: child.element,
                  depth: child.depth,
                  insideClickable: child.insideClickable,
                  insideWebArea: child.insideWebArea,
                  insideScrollArea: child.insideScrollArea,
                  insideExtensionDocument: child.insideExtensionDocument,
                  insideIOSContent: child.insideIOSContent,
                  insideAdmittedRow: child.insideAdmittedRow,
                  insideTextInput: child.insideTextInput,
                  insideListbox: child.insideListbox,
                  clipRect: child.clipRect,
                  idPrefix: childPrefix,
                  expandableInFrontier: child.expandableInFrontier)))
          }
        } else {
          nextFrontier.append(entry)
        }
      }
      frontier = nextFrontier
    }

    if environment.isCancelled { return WalkState() }

    var remainingPositions: [Int] = []
    var remainingItems: [WalkItem] = []
    for (pos, entry) in frontier.enumerated() {
      if case .pending(let item) = entry {
        remainingPositions.append(pos)
        remainingItems.append(item)
      }
    }

    var subtreeResults = [WalkState](repeating: WalkState(), count: remainingItems.count)
    if remainingItems.count == 1 {
      var local = WalkState()
      walkSubtreeSerial(remainingItems[0], environment: environment, idPrefix: "w0", state: &local)
      subtreeResults[0] = local
    } else if remainingItems.count > 1 {
      let workItems = remainingItems
      let width = min(workItems.count, Self.maxWalkWorkers)
      let cursor = OSAllocatedUnfairLock(initialState: 0)
      subtreeResults.withUnsafeMutableBufferPointer { buf in
        nonisolated(unsafe) let slots = buf
        DispatchQueue.concurrentPerform(iterations: width) { _ in
          while !environment.isCancelled {
            let i = cursor.withLock { next -> Int in
              let current = next
              next += 1
              return current
            }
            guard i < workItems.count else { break }
            var local = WalkState()
            self.walkSubtreeSerial(
              workItems[i], environment: environment, idPrefix: "w\(i)", state: &local)
            slots[i] = local
          }
        }
      }
    }
    if environment.isCancelled { return WalkState() }

    var merged = WalkState()
    var subIdx = 0
    for (pos, entry) in frontier.enumerated() {
      if subIdx < remainingPositions.count, remainingPositions[subIdx] == pos {
        merged.confirmed.append(contentsOf: subtreeResults[subIdx].confirmed)
        merged.pending.append(contentsOf: subtreeResults[subIdx].pending)
        subIdx += 1
      } else if case .resolved(let confirmed, let pending) = entry {
        merged.confirmed.append(contentsOf: confirmed)
        merged.pending.append(contentsOf: pending)
      }
    }
    return merged
  }

  /// Visit one node during shallow frontier expansion, returning any admitted
  /// target on that node plus its direct children to walk.
  private func visitSingleNode(
    _ item: WalkItem, environment: WalkEnvironment, idSlot: String
  ) -> (confirmed: [AdmittedTarget], pending: [AdmittedTarget], children: [WalkItem]) {
    var local = WalkState()
    let children = inspectNode(item, environment: environment, idPrefix: idSlot, state: &local)
    return (local.confirmed, local.pending, children)
  }

  private func walkSubtreeSerial(
    _ root: WalkItem, environment: WalkEnvironment, idPrefix: String, state: inout WalkState
  ) {
    var worklist = AXTraversalWorklist(root: root)
    while !environment.isCancelled, let item = worklist.pop() {
      let children = inspectNode(item, environment: environment, idPrefix: idPrefix, state: &state)
      if !children.isEmpty {
        worklist.appendForDepthFirstVisit(children) { $0 }
      }
    }
  }

  /// Tier-1 inspection of a single AX node: reads only lightweight geometry and
  /// structure attributes (`walkAttrs`), prunes `hidden == true` and offscreen
  /// native subtrees before descending, admits targets without fetching ARIA
  /// strings, and returns child `WalkItem`s to visit.
  private func inspectNode(
    _ item: WalkItem,
    environment: WalkEnvironment,
    idPrefix: String,
    state: inout WalkState
  ) -> [WalkItem] {
    let screenH = environment.screenH
    let visible = environment.visible
    let currentClip = item.clipRect
    let pid = environment.pid
    let element = item.element
    let depth = item.depth
    let insideClickable = item.insideClickable
    let insideWebArea = item.insideWebArea
    let insideScrollArea = item.insideScrollArea
    let insideScrollOrWeb = insideWebArea || insideScrollArea
    let insideExtensionDocument = item.insideExtensionDocument
    let insideIOSContent = item.insideIOSContent
    let insideAdmittedRow = item.insideAdmittedRow
    let insideTextInput = item.insideTextInput
    let insideListbox = item.insideListbox

    if depth > Self.maxDepth { return [] }
    if state.confirmed.count >= Self.maxTargets { return [] }

    guard let vals = AXBatchValues.read(element, attributes: Self.walkAttrs, expectedCount: 8)
    else { return [] }

    // Prune hidden subtrees before decoding geometry or descending.
    if vals.bool(5) == true { return [] }

    let role = vals.string(0)
    let posValue = vals.axValue(1)
    let sizeValue = vals.axValue(2)
    let enabled = vals.bool(3) ?? true
    let allChildren = vals.elements(4)
    let subrole = vals.string(6)
    let editable = vals.bool(7)
    let isEditable = editable == true

    let frame: CGRect? =
      if let posValue, let sizeValue {
        Self.frameFromAX(pos: posValue, size: sizeValue, screenH: screenH)
      } else {
        nil
      }

    // Only inspect URL/Document on the window root or top-level document
    // containers (`AXWebArea` / `AXDocument`) outside an already-entered web
    // area — nested `<iframe>` documents inside a regular page are never
    // browser-extension popups.
    let currentOrAncestorInsideExtensionDocument: Bool
    if insideExtensionDocument {
      currentOrAncestorInsideExtensionDocument = true
    } else if !insideWebArea && (depth == 0 || role == "AXWebArea" || role == "AXDocument") {
      currentOrAncestorInsideExtensionDocument = Self.isExtensionDocumentURL(
        Self.readURLOrDocument(of: element))
    } else {
      currentOrAncestorInsideExtensionDocument = false
    }

    let isRowOrCellRole = role == "AXRow" || role == "AXCell"
    let isOutlineRow = role == "AXRow" && subrole == "AXOutlineRow"
    let isListboxOption =
      insideWebArea && insideListbox
      && (role == "AXStaticText" || role == "AXGroup" || role == "AXListItem"
        || role == "AXOption")
    let isEditableGroup = role == "AXGroup" && !insideTextInput && isEditable
    let isSearchFieldStaticText = role == "AXStaticText" && subrole == "AXSearchField"
    let isTextInput =
      isEditableGroup
      || EditableTextClassifier.isTextInput(
        role: role,
        subrole: subrole,
        editable: role.map(EditableTextClassifier.textInputRoles.contains) == true ? editable : nil)
    let isExtensionPopupPressRole =
      insideWebArea
      && currentOrAncestorInsideExtensionDocument
      && (role.map { Self.webExtensionPopupPressRoles.contains($0) } ?? false)
    var isAppWebPressContainer = false
    if insideWebArea, !isListboxOption,
      let role, Self.webAppPressContainerRoles.contains(role), let frame
    {
      isAppWebPressContainer = Self.pressContainerFits(frame, in: visible)
    }
    var isIOSContentCell = false
    if insideIOSContent, !insideWebArea, role == IOSContent.cellRole,
      allChildren?.isEmpty ?? true, let frame
    {
      isIOSContentCell = Self.pressContainerFits(frame, in: visible)
    }
    let baseAllowlist = insideWebArea ? Self.webClickableRoles : Self.roles
    var roleAllowed =
      role.map { baseAllowlist.contains($0) } ?? false
      || (insideWebArea && isOutlineRow)
      || (insideWebArea && !environment.webAreasArePages && isRowOrCellRole)
      || isListboxOption
      || isExtensionPopupPressRole
      || isAppWebPressContainer
      || isIOSContentCell
      || isEditableGroup
      || isSearchFieldStaticText
    if roleAllowed, !isSearchFieldStaticText, role == "AXImage" || isIOSContentCell,
      insideClickable
    {
      roleAllowed = false
    }
    if roleAllowed, insideWebArea, role == "AXLink", let frame,
      frame.width < 13, frame.height < 13
    {
      roleAllowed = false
    }

    var admittedConfirmed = false
    if let frame, roleAllowed,
      let visibleFrame = Self.admittedVisibleFrame(
        for: frame, in: currentClip, subrole: subrole, depth: depth,
        insideScrollOrWeb: insideScrollOrWeb, isTextInput: isTextInput)
    {
      let capturedRole = role ?? "AXUnknown"
      let isTabAnchor =
        capturedRole == "AXTab"
        || (subrole == "AXTabButton"
          && (capturedRole == "AXRadioButton" || capturedRole == "AXButton"))
      let isWindowChrome =
        depth <= 2 && !insideScrollOrWeb
        && (subrole.map { Self.windowChromeSubroles.contains($0) } ?? false)

      let decision = Self.admissionDecision(
        role: capturedRole,
        subrole: subrole,
        enabled: enabled,
        insideWebArea: insideWebArea,
        insideAdmittedRow: insideAdmittedRow,
        insideIOSContent: insideIOSContent,
        isTextInput: isTextInput,
        isEditableGroup: isEditableGroup,
        isExtensionPopupPressRole: isExtensionPopupPressRole,
        isAppWebPressContainer: isAppWebPressContainer,
        isListboxOption: isListboxOption)

      switch decision {
      case .reject:
        break
      case .confirmed:
        admittedConfirmed = true
        state.idCounter += 1
        state.confirmed.append(
          AdmittedTarget(
            id: "ax-\(pid)-\(idPrefix)-\(state.idCounter)",
            element: element,
            frame: frame,
            visibleFrame: visibleFrame,
            clipRect: currentClip,
            role: capturedRole,
            subrole: subrole,
            enabled: enabled,
            insideWebArea: insideWebArea,
            isTabAnchor: isTabAnchor,
            isTextInput: isTextInput,
            isWindowChrome: isWindowChrome,
            pendingCheck: nil))
      case .pending(let check):
        state.idCounter += 1
        state.pending.append(
          AdmittedTarget(
            id: "ax-\(pid)-\(idPrefix)-\(state.idCounter)",
            element: element,
            frame: frame,
            visibleFrame: visibleFrame,
            clipRect: currentClip,
            role: capturedRole,
            subrole: subrole,
            enabled: enabled,
            insideWebArea: insideWebArea,
            isTabAnchor: isTabAnchor,
            isTextInput: isTextInput,
            isWindowChrome: isWindowChrome,
            pendingCheck: check))
      }
    }

    // Descent pruning (`skipsOffscreenSubtree`): a native container wholly
    // outside its active clip is not walked; a web container always is.
    if Self.skipsOffscreenSubtree(
      frame: frame, visible: currentClip, depth: depth, insideWebArea: insideWebArea)
    {
      return []
    }

    let nextClip = Self.childClipRect(
      currentClip: currentClip,
      role: role,
      frame: frame,
      insideWebArea: insideWebArea,
      webAreasArePages: environment.webAreasArePages)

    // Stage A web modal scoping: inside a top-level `AXWebArea`, when a
    // topmost visible `AXApplicationDialog` / `AXApplicationAlertDialog` with
    // `AXModal == true` covers non-trivial area, scope web discovery strictly
    // to that modal subtree (both browsers and Electron web apps).
    if role == "AXWebArea", !insideWebArea {
      if nextClip.isNull || nextClip.isEmpty { return [] }
      if let modal = Self.findActiveWebModal(
        in: element,
        directChildren: allChildren,
        clipRect: nextClip,
        screenH: screenH,
        cancellationToken: environment.cancellationToken)
      {
        return [
          WalkItem(
            element: modal,
            depth: depth + 1,
            insideClickable: false,
            insideWebArea: true,
            insideScrollArea: insideScrollArea,
            insideExtensionDocument: currentOrAncestorInsideExtensionDocument,
            insideIOSContent: insideIOSContent,
            insideAdmittedRow: false,
            insideTextInput: false,
            insideListbox: false,
            clipRect: nextClip,
            idPrefix: idPrefix,
            expandableInFrontier: true)
        ]
      }
    }

    // In-process browser search fast path: when reaching a top-level browser
    // page `AXWebArea` (outside extension popups), ask the browser engine for
    // visible interactive controls and links via `AXUIElementsForSearchPredicate`
    // in one IPC instead of traversing thousands of non-interactive DOM wrappers.
    if role == "AXWebArea", !insideWebArea, environment.webAreasArePages,
      !currentOrAncestorInsideExtensionDocument
    {
      if nextClip.isNull || nextClip.isEmpty { return [] }
      if let found = Self.searchWebAreaTargets(
        webArea: element,
        clipRect: nextClip,
        depth: depth + 1,
        environment: environment,
        idPrefix: idPrefix,
        startCounter: state.idCounter)
      {
        state.idCounter += found.confirmed.count + found.pending.count
        state.confirmed.append(contentsOf: found.confirmed)
        state.pending.append(contentsOf: found.pending)
        return []
      }
    }

    // Single-attribute children fallback: restricted strictly to container
    // roles and non-`.attributeUnsupported` placeholders so leaves never pay a
    // wasted second IPC.
    var children: [AXUIElement] = allChildren ?? []
    if allChildren == nil,
      Self.shouldRetryMissingChildren(role: role),
      vals.axError(4) != .attributeUnsupported
    {
      var raw: CFTypeRef?
      if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw)
        == .success,
        let arr = raw as? [AXUIElement]
      {
        children = arr
      }
    }
    children = Self.tableChildren(
      of: element,
      role: role,
      insideWebArea: insideWebArea,
      webAreasArePages: environment.webAreasArePages,
      children: children)
    if depth == 0 {
      children = Self.windowChromeButtons(missingFrom: children, of: element) + children
    }
    guard !children.isEmpty else { return [] }

    let nowInsideClickable =
      insideClickable || (role.map { Self.clickableContainerRoles.contains($0) } ?? false)
    let nowInsideWebArea = insideWebArea || role == "AXWebArea"
    let nowInsideScrollArea = insideScrollArea || role == "AXScrollArea"
    let nowInsideExtensionDocument = currentOrAncestorInsideExtensionDocument
    let nowInsideIOSContent = insideIOSContent || subrole == IOSContent.groupSubrole
    let nowInsideAdmittedRow = insideAdmittedRow || (admittedConfirmed && role == "AXRow")
    let nowInsideTextInput = insideTextInput || isTextInput
    // Only direct children of an ARIA `role="listbox"` (`AXList` with no
    // `AXContentList`/`AXDescriptionList` subrole; Gecko uses `AXUnknown`) are
    // listbox options.
    let childrenInsideListbox =
      nowInsideWebArea && Self.isListboxContainer(role: role, subrole: subrole)
    let nextDepth = depth + 1
    let childrenExpandable: Bool
    if let role, Self.frontierContainerRoles.contains(role) {
      if nowInsideWebArea {
        childrenExpandable = children.count < Self.maxWalkWorkers
      } else {
        childrenExpandable = true
      }
    } else {
      childrenExpandable = false
    }

    return children.map { child in
      WalkItem(
        element: child,
        depth: nextDepth,
        insideClickable: nowInsideClickable,
        insideWebArea: nowInsideWebArea,
        insideScrollArea: nowInsideScrollArea,
        insideExtensionDocument: nowInsideExtensionDocument,
        insideIOSContent: nowInsideIOSContent,
        insideAdmittedRow: nowInsideAdmittedRow,
        insideTextInput: nowInsideTextInput,
        insideListbox: childrenInsideListbox,
        clipRect: nextClip,
        idPrefix: idPrefix,
        expandableInFrontier: childrenExpandable)
    }
  }

  /// Predicate passed to `AXUIElementsForSearchPredicate` on browser page
  /// `AXWebArea`s (`AXVisibleOnly: true`). Using `AXAnyTypeSearchKey` executes
  /// a single in-process visible-element pass inside Gecko/WebKit/Chromium so
  /// controls omitted by narrower search keys (no-tabindex `AXMenuItem`,
  /// plain `contenteditable` `AXTextArea`, `AXRow/AXOutlineRow` treeitems,
  /// `AXList` listbox options, and `onclick` `AXGroup`/`AXListItem` targets)
  /// are never silently dropped before Tier-1 filtering.
  nonisolated(unsafe) private static let webAreaSearchPredicate: CFDictionary =
    [
      "AXDirection": "AXDirectionNext",
      "AXImmediateDescendantsOnly": false,
      "AXResultsLimit": -1,
      "AXSearchKey": "AXAnyTypeSearchKey",
      "AXVisibleOnly": true,
    ] as CFDictionary

  static let webModalSubroles: Set<String> = [
    "AXApplicationDialog",
    "AXApplicationAlertDialog",
  ]
  static let minimumWebModalWidth: CGFloat = 100
  static let minimumWebModalHeight: CGFloat = 60

  /// Pure Stage A web-modal qualification predicate: requires non-hidden,
  /// `AXModal == true`, dialog/alertdialog subrole, and non-trivial visible
  /// area inside `clipRect`.
  static func isQualifyingWebModal(
    subrole: String?,
    isModal: Bool,
    hidden: Bool,
    frame: CGRect?,
    clipRect: CGRect
  ) -> Bool {
    guard !hidden, isModal,
      let subrole, webModalSubroles.contains(subrole),
      let frame, !frame.isNull, !frame.isEmpty
    else { return false }
    let visible = frame.intersection(clipRect)
    return !visible.isNull
      && visible.width >= minimumWebModalWidth
      && visible.height >= minimumWebModalHeight
  }

  /// Pure topmost web-modal selector over an ordered list of candidates (DOM
  /// paint order: later entries sit on top of earlier ones).
  static func selectTopmostWebModal<Element>(
    candidates: [Element],
    qualifies: (Element) -> Bool
  ) -> Element? {
    candidates.reversed().first(where: qualifies)
  }

  private static let webModalScanWrapperRoles: Set<String> = [
    "AXGroup", "AXGenericContainer", "AXSection", "AXUnknown", "AXWebArea",
    "AXLandmarkMain", "AXLandmarkRegion", "AXDialog", "AXSheet", "AXScrollArea",
  ]

  /// Bounded reverse-order scan of shallow `AXWebArea` container descendants
  /// to locate a topmost visible `AXApplicationDialog` / `AXApplicationAlertDialog`
  /// with `AXModal == true` (covering native `<dialog>`, React/Radix/MUI portals).
  private static func findActiveWebModal(
    in webArea: AXUIElement,
    directChildren: [AXUIElement]?,
    clipRect: CGRect,
    screenH: CGFloat,
    cancellationToken: WalkCancellationToken?
  ) -> AXUIElement? {
    let initialChildren = directChildren ?? AXAttribute.children(webArea)
    guard !initialChildren.isEmpty else { return nil }
    var budget = 32

    func sampledReversed(_ children: [AXUIElement]) -> [AXUIElement] {
      guard children.count > 10 else { return Array(children.reversed()) }
      // Portals almost always append at the end of `body`; also check the first
      // two root wrappers (e.g. `#root` / `#app`) in case a modal lives there.
      var out: [AXUIElement] = []
      out.reserveCapacity(10)
      for element in children.suffix(8).reversed() {
        out.append(element)
      }
      for element in children.prefix(2).reversed() {
        out.append(element)
      }
      return out
    }

    func scan(children: [AXUIElement], depth: Int) -> AXUIElement? {
      guard depth <= 4, budget > 0, cancellationToken?.isCancelled != true else { return nil }
      for child in sampledReversed(children) {
        guard budget > 0, cancellationToken?.isCancelled != true else { return nil }
        budget -= 1
        guard
          let vals = AXBatchValues.read(
            child, attributes: Self.webModalScanAttrs, expectedCount: 7)
        else { continue }
        let hidden = vals.bool(4) == true
        if hidden { continue }
        let role = vals.string(0)
        let subrole = vals.string(1)
        let isModal = vals.bool(5) == true
        let frame: CGRect? =
          if let pos = vals.axValue(2), let size = vals.axValue(3) {
            Self.frameFromAX(pos: pos, size: size, screenH: screenH)
          } else {
            nil
          }
        let grandChildren = vals.elements(6) ?? []
        if isQualifyingWebModal(
          subrole: subrole, isModal: isModal, hidden: hidden, frame: frame, clipRect: clipRect)
        {
          if !grandChildren.isEmpty, let nested = scan(children: grandChildren, depth: depth + 1) {
            return nested
          }
          return child
        }
        if depth < 4, !grandChildren.isEmpty,
          let role, Self.webModalScanWrapperRoles.contains(role)
        {
          if let nested = scan(children: grandChildren, depth: depth + 1) {
            return nested
          }
        }
      }
      return nil
    }

    return scan(children: initialChildren, depth: 1)
  }

  /// Pure `!insideTextInput` ancestor check for editable `AXGroup` candidates
  /// returned by flat `AXUIElementsForSearchPredicate` queries.
  static func hasTextInputAncestor<Element>(
    of element: Element,
    maxHops: Int = 12,
    info: (Element) -> (role: String?, parent: Element?, editable: Bool)?
  ) -> Bool {
    var cursor = element
    for _ in 0..<maxHops {
      guard let current = info(cursor), let parent = current.parent else { return false }
      guard let parentInfo = info(parent) else { return false }
      if parentInfo.role == "AXWebArea" || parentInfo.role == "AXWindow"
        || parentInfo.role == "AXApplication"
      {
        return false
      }
      if EditableTextClassifier.isTextInput(role: parentInfo.role, subrole: nil)
        || (parentInfo.role == "AXGroup" && parentInfo.editable)
      {
        return true
      }
      cursor = parent
    }
    return false
  }

  /// Query visible interactive web targets in-process via
  /// `AXUIElementsForSearchPredicate` and read their lightweight geometry/role
  /// batch in parallel across `maxWalkWorkers` workers (no `AXChildren`).
  /// Returns `nil` when the browser engine does not support the parameterized
  /// attribute so the caller seamlessly falls back to `walkRootsFlat`.
  private static func searchWebAreaTargets(
    webArea: AXUIElement,
    clipRect: CGRect,
    depth: Int,
    environment: WalkEnvironment,
    idPrefix: String,
    startCounter: Int
  ) -> (confirmed: [AdmittedTarget], pending: [AdmittedTarget])? {
    var raw: CFTypeRef?
    let status = AXUIElementCopyParameterizedAttributeValue(
      webArea,
      "AXUIElementsForSearchPredicate" as CFString,
      webAreaSearchPredicate,
      &raw)
    guard status == .success, let found = raw as? [AXUIElement] else {
      return nil
    }
    if found.isEmpty || environment.isCancelled { return ([], []) }

    // Deduplicate identical AXUIElement handles while preserving document order.
    var seen: [UInt: [AXUIElement]] = [:]
    seen.reserveCapacity(found.count)
    var unique: [AXUIElement] = []
    unique.reserveCapacity(found.count)
    for element in found {
      let hash = CFHash(element)
      if let bucket = seen[hash], bucket.contains(where: { CFEqual($0, element) }) {
        continue
      }
      seen[hash, default: []].append(element)
      unique.append(element)
    }

    let uniqueElements = unique
    let screenH = environment.screenH
    let pid = environment.pid
    let editableParentCache = AXEditableParentCache()
    var slots = [[AdmittedTarget]](repeating: [], count: uniqueElements.count)
    let width = min(uniqueElements.count, Self.maxWalkWorkers)
    let cursor = OSAllocatedUnfairLock(initialState: 0)
    slots.withUnsafeMutableBufferPointer { buf in
      nonisolated(unsafe) let targetSlots = buf
      DispatchQueue.concurrentPerform(iterations: width) { _ in
        while !environment.isCancelled {
          let idx = cursor.withLock { next -> Int in
            let current = next
            next += 1
            return current
          }
          guard idx < uniqueElements.count else { break }
          let element = uniqueElements[idx]
          guard
            let vals = AXBatchValues.read(
              element, attributes: Self.webSearchAttrs, expectedCount: 7)
          else { continue }
          if vals.bool(4) == true { continue }
          guard let role = vals.string(0) else { continue }
          let enabled = vals.bool(3) ?? true
          guard enabled else { continue }
          let subrole = vals.string(5)
          let editable = vals.bool(6)
          let isEditable = editable == true

          // ARIA `role="listbox"` (`AXList` with nil/empty/`AXUnknown` subrole):
          // Chromium and Gecko expose `<div role="option">` children as
          // `AXStaticText`/`AXGroup` rather than `AXOption`. Admit direct
          // non-allowlisted option children here without paying parent lookups
          // on every text node.
          if Self.isListboxContainer(role: role, subrole: subrole) {
            var listboxTargets: [AdmittedTarget] = []
            for (childIdx, child) in AXAttribute.children(element).enumerated() {
              guard
                let childVals = AXBatchValues.read(
                  child, attributes: Self.webSearchAttrs, expectedCount: 7)
              else { continue }
              if childVals.bool(4) == true { continue }
              guard let childRole = childVals.string(0),
                !Self.webClickableRoles.contains(childRole),
                childRole == "AXStaticText" || childRole == "AXGroup" || childRole == "AXListItem"
                  || childRole == "AXOption",
                childVals.bool(3) ?? true,
                let cPos = childVals.axValue(1), let cSize = childVals.axValue(2),
                let cFrame = Self.frameFromAX(pos: cPos, size: cSize, screenH: screenH),
                let cVis = Self.admittedVisibleFrame(
                  for: cFrame, in: clipRect, subrole: childVals.string(5), depth: depth + 1,
                  insideScrollOrWeb: true, isTextInput: false)
              else { continue }
              listboxTargets.append(
                AdmittedTarget(
                  id: "ax-\(pid)-\(idPrefix)-s\(startCounter + idx + 1)o\(childIdx + 1)",
                  element: child,
                  frame: cFrame,
                  visibleFrame: cVis,
                  clipRect: clipRect,
                  role: childRole,
                  subrole: childVals.string(5),
                  enabled: true,
                  insideWebArea: true,
                  isTabAnchor: false,
                  isTextInput: false,
                  isWindowChrome: false,
                  pendingCheck: nil))
            }
            if !listboxTargets.isEmpty {
              targetSlots[idx] = listboxTargets
            }
            continue
          }

          let isOutlineRow = role == "AXRow" && subrole == "AXOutlineRow"
          let isEditableGroup =
            role == "AXGroup" && isEditable
            && !Self.hasTextInputAncestor(of: element, info: editableParentCache.info(of:))
          let isSearchFieldStaticText = role == "AXStaticText" && subrole == "AXSearchField"
          let isTextInput =
            isEditableGroup
            || EditableTextClassifier.isTextInput(
              role: role,
              subrole: subrole,
              editable: EditableTextClassifier.textInputRoles.contains(role) ? editable : nil)
          let isConfirmedRole =
            Self.webClickableRoles.contains(role)
            || isOutlineRow
            || isEditableGroup
            || isSearchFieldStaticText
          let isPressCandidate =
            !isConfirmedRole && Self.webAppPressContainerRoles.contains(role)
          guard isConfirmedRole || isPressCandidate else { continue }
          guard let posValue = vals.axValue(1), let sizeValue = vals.axValue(2),
            let frame = Self.frameFromAX(pos: posValue, size: sizeValue, screenH: screenH)
          else { continue }
          if isPressCandidate, !Self.pressContainerFits(frame, in: clipRect) { continue }
          if role == "AXLink", frame.width < 13, frame.height < 13 { continue }
          guard
            let visibleFrame = Self.admittedVisibleFrame(
              for: frame, in: clipRect, subrole: subrole, depth: depth,
              insideScrollOrWeb: true, isTextInput: isTextInput)
          else { continue }
          let isTabAnchor =
            role == "AXTab"
            || (subrole == "AXTabButton" && (role == "AXRadioButton" || role == "AXButton"))
          targetSlots[idx] = [
            AdmittedTarget(
              id: "ax-\(pid)-\(idPrefix)-s\(startCounter + idx + 1)",
              element: element,
              frame: frame,
              visibleFrame: visibleFrame,
              clipRect: clipRect,
              role: role,
              subrole: subrole,
              enabled: enabled,
              insideWebArea: true,
              isTabAnchor: isTabAnchor,
              isTextInput: isTextInput,
              isWindowChrome: false,
              pendingCheck: isPressCandidate ? .pressAction : nil)
          ]
        }
      }
    }
    if environment.isCancelled { return ([], []) }
    var confirmed: [AdmittedTarget] = []
    var pending: [AdmittedTarget] = []
    confirmed.reserveCapacity(uniqueElements.count)
    for bucket in slots {
      for item in bucket {
        if item.pendingCheck == nil {
          confirmed.append(item)
        } else {
          pending.append(item)
        }
      }
    }
    return (confirmed, pending)
  }

  /// Whether the walk skips an element and its whole subtree for lying outside
  /// the visible clip.
  static func skipsOffscreenSubtree(
    frame: CGRect?, visible: CGRect, depth: Int, insideWebArea: Bool
  ) -> Bool {
    guard depth > 0, !insideWebArea, let frame, !frame.isEmpty else { return false }
    return !visible.intersects(frame)
  }

  struct PreDedupCandidate {
    let frame: CGRect
    let semanticTier: Int
    let isGenericContainer: Bool
    let isTextInput: Bool
    let isPressAction: Bool

    init(frame: CGRect, semanticTier: Int, isPressAction: Bool) {
      self.frame = frame
      self.semanticTier = semanticTier
      self.isGenericContainer = semanticTier >= 4
      self.isTextInput = semanticTier == 0
      self.isPressAction = isPressAction
    }

    init(
      frame: CGRect,
      isGenericContainer: Bool,
      isTextInput: Bool,
      isPressAction: Bool
    ) {
      let tier = isTextInput ? 0 : (isGenericContainer ? 4 : 1)
      self.init(frame: frame, semanticTier: tier, isPressAction: isPressAction)
    }
  }

  /// Indexes in `pending` that are NOT already strictly shadowed by a
  /// confirmed target under `TargetFinalizer`'s 5-tier substantial-overlap and
  /// padded-wrapper rules. Dropping shadowed `.pressAction` candidates before
  /// calling `AXUIElementCopyActionNames` saves hundreds of AX IPCs on
  /// Electron/web wrappers without altering finalizer output.
  static func unshadowedPendingIndices(
    confirmed: [PreDedupCandidate],
    pending: [PreDedupCandidate]
  ) -> [Int] {
    guard !confirmed.isEmpty, !pending.isEmpty else { return Array(pending.indices) }
    let cellSize: CGFloat = 256
    func gridKey(_ x: Int, _ y: Int) -> Int64 {
      (Int64(x) << 32) | (Int64(y) & 0xffff_ffff)
    }
    func bucketRange(_ rect: CGRect) -> (xMin: Int, xMax: Int, yMin: Int, yMax: Int)? {
      let left = (rect.minX / cellSize).rounded(.down)
      let right = (rect.maxX / cellSize).rounded(.down)
      let bottom = (rect.minY / cellSize).rounded(.down)
      let top = (rect.maxY / cellSize).rounded(.down)
      guard (right - left + 1) * (top - bottom + 1) <= 256,
        let xMin = Int(exactly: left), let xMax = Int(exactly: right),
        let yMin = Int(exactly: bottom), let yMax = Int(exactly: top)
      else { return nil }
      return (xMin, xMax, yMin, yMax)
    }
    func confirmedBeats(_ c: PreDedupCandidate, _ p: PreDedupCandidate) -> Bool {
      // Never pre-drop a semantic pending candidate when both are tier <= 1:
      // Tier-2 URL/label/PopUpButton protections haven't been read yet.
      if c.semanticTier <= 1 && p.semanticTier <= 1 { return false }
      let inter = c.frame.intersection(p.frame)
      guard !inter.isNull else { return false }
      let cArea = max(0, c.frame.width) * max(0, c.frame.height)
      let pArea = max(0, p.frame.width) * max(0, p.frame.height)
      let smaller = min(cArea, pArea)
      let larger = max(cArea, pArea)
      guard smaller > 0, larger > 0, larger.isFinite else { return false }
      let interArea = inter.width * inter.height
      if interArea / smaller > 0.6 && smaller / larger > 0.5 {
        if c.semanticTier != p.semanticTier {
          return c.semanticTier < p.semanticTier
        }
        return cArea <= pArea
      }
      if p.semanticTier == 4 && c.semanticTier <= 1 {
        if interArea / cArea > 0.85,
          p.frame.width - c.frame.width <= 32,
          p.frame.height - c.frame.height <= 24
        {
          return true
        }
      }
      return false
    }

    var buckets: [Int64: [PreDedupCandidate]] = [:]
    var oversized: [PreDedupCandidate] = []
    for c in confirmed {
      guard let range = bucketRange(c.frame) else {
        oversized.append(c)
        continue
      }
      for x in range.xMin...range.xMax {
        for y in range.yMin...range.yMax {
          buckets[gridKey(x, y), default: []].append(c)
        }
      }
    }

    var kept: [Int] = []
    kept.reserveCapacity(pending.count)
    for (index, p) in pending.enumerated() {
      guard p.isPressAction else {
        kept.append(index)
        continue
      }
      var shadowed = oversized.contains { confirmedBeats($0, p) }
      if !shadowed, let range = bucketRange(p.frame) {
        outer: for x in range.xMin...range.xMax {
          for y in range.yMin...range.yMax {
            guard let list = buckets[gridKey(x, y)] else { continue }
            for c in list where confirmedBeats(c, p) {
              shadowed = true
              break outer
            }
          }
        }
      }
      if !shadowed { kept.append(index) }
    }
    return kept
  }

  /// Tier-2 resolution: confirms pending targets (`AXPress` or UIKit keyboard
  /// focus) and batch-fetches `Title`/`Description`/`Value`/`URL`/`Document`
  /// ONLY for surviving targets in one flat bounded worker pool.
  private func resolveTargets(
    confirmed: [AdmittedTarget],
    pending: [AdmittedTarget],
    environment: WalkEnvironment
  ) -> [JumpTarget] {
    let total = confirmed.count + pending.count
    guard total > 0 else { return [] }
    let confirmedCount = confirmed.count
    var resolved = [JumpTarget?](repeating: nil, count: total)
    let width = min(total, Self.maxWalkWorkers)
    let cursor = OSAllocatedUnfairLock(initialState: 0)
    resolved.withUnsafeMutableBufferPointer { buf in
      nonisolated(unsafe) let slots = buf
      DispatchQueue.concurrentPerform(iterations: width) { _ in
        while !environment.isCancelled {
          let idx = cursor.withLock { next -> Int in
            let current = next
            next += 1
            return current
          }
          guard idx < total else { break }
          let item = idx < confirmedCount ? confirmed[idx] : pending[idx - confirmedCount]
          var isTextInput = item.isTextInput
          if let check = item.pendingCheck {
            switch check {
            case .pressAction:
              guard AXClick.hasPressAction(item.element) else { continue }
            case .keyboardFocus:
              if !IOSContent.canTakeKeyboardFocus(item.element) {
                isTextInput = false
              }
            }
          }
          if environment.isCancelled { break }
          slots[idx] = self.materializeTarget(
            item, isTextInput: isTextInput, environment: environment)
        }
      }
    }
    if environment.isCancelled { return [] }
    var out: [JumpTarget] = []
    out.reserveCapacity(total)
    for target in resolved {
      if let target { out.append(target) }
    }
    return out
  }

  private func materializeTarget(
    _ item: AdmittedTarget, isTextInput: Bool, environment: WalkEnvironment
  ) -> JumpTarget {
    let details = AXBatchValues.read(item.element, attributes: Self.detailAttrs, expectedCount: 5)
    let title = details?.trimmedString(0)
    let description = details?.trimmedString(1)
    let valueText = details?.trimmedString(2)
    let url = details?.url(3) ?? details?.url(4)
    let label = title ?? description ?? valueText
    let snapshot = AXHintTargetSnapshot(
      role: item.role,
      subrole: item.subrole,
      title: title,
      description: description,
      value: valueText ?? details?.numberString(2),
      url: url,
      enabled: item.enabled,
      hidden: false,
      frame: item.frame)
    var anchorRect: CGRect?
    if item.insideWebArea, item.role == "AXLink",
      item.frame.height > Self.singleLineWebControlMaxHeight
    {
      let firstChar = AXAttribute.boundsForRange(
        item.element, location: 0, length: 1, screenH: environment.screenH)
      anchorRect = Self.multilineAnchorRect(
        frame: item.frame, visibleFrame: item.visibleFrame, firstChar: firstChar)
    }
    let captured = item.element
    let pid = environment.pid
    let bundleIdentifier = environment.bundleIdentifier
    let screenH = environment.screenH
    let insideWebArea = item.insideWebArea
    let capturedClip = item.clipRect
    let windowFrame = environment.visible
    let resolveClickPoint: (CGPoint) -> CGPoint? = { preferred in
      GeckoAccessibility.withTree(
        pid: pid,
        bundleIdentifier: bundleIdentifier
      ) { _ in
        Self.resolveHintPoint(
          element: captured, captured: snapshot, preferred: preferred,
          pid: pid, screenH: screenH, insideWebArea: insideWebArea,
          capturedClip: capturedClip, windowFrame: windowFrame)
      }
    }
    return JumpTarget(
      id: item.id,
      frame: item.frame,
      visibleFrame: item.visibleFrame == item.frame ? nil : item.visibleFrame,
      anchorRect: anchorRect,
      role: item.role,
      accessibilityLabel: label,
      url: url,
      pid: pid,
      resolveClickPoint: resolveClickPoint,
      isTextInput: isTextInput,
      isWindowChrome: item.isWindowChrome,
      priority: item.isTabAnchor ? .urgent : .normal,
      providerID: identifier)
  }

  /// Whether `value` is an extension document URL. A scheme prefix test on
  /// the raw string: this runs for every walked node, and parsing a `URL`
  /// per node cost more than the rest of the node's CPU work.
  public static func isExtensionDocumentURL(_ value: String?) -> Bool {
    guard let value else { return false }
    let head = value.utf8.prefix(extensionDocumentSchemeMaxLength)
    for scheme in extensionDocumentSchemePrefixes {
      if head.count >= scheme.count,
        zip(head, scheme).allSatisfy({ Self.asciiLowercase($0) == $1 })
      {
        return true
      }
    }
    return false
  }

  /// Scheme prefixes, lowercase, each ending in the `:` that closes a scheme.
  private static let extensionDocumentSchemePrefixes: [[UInt8]] = [
    Array("chrome-extension:".utf8),
    Array("moz-extension:".utf8),
    Array("safari-web-extension:".utf8),
  ]
  private static let extensionDocumentSchemeMaxLength =
    extensionDocumentSchemePrefixes.map(\.count).max() ?? 0

  @inline(__always)
  private static func asciiLowercase(_ byte: UInt8) -> UInt8 {
    (byte >= 65 && byte <= 90) ? byte + 32 : byte
  }

  /// The children a table or outline is walked through. A native table's
  /// scrolled-off rows (`kAXRowsAttribute` minus `kAXVisibleRowsAttribute`) are
  /// left out: they lie outside the table's clip, so they could only yield
  /// targets the user cannot see, and each would otherwise cost one batched
  /// read before the offscreen prune dropped it — a 5,000-row list paid 5,000.
  /// Two list reads replace them. Web tables keep every child: a page lays out
  /// and reports its rows its own way.
  nonisolated(unsafe) private static let tableRowAttrs: CFArray =
    [kAXVisibleRowsAttribute, kAXRowsAttribute] as CFArray

  static func tableChildren(
    of element: AXUIElement,
    role: String?,
    insideWebArea: Bool,
    webAreasArePages: Bool = false,
    children: [AXUIElement]
  ) -> [AXUIElement] {
    guard role == "AXTable" || role == "AXOutline" else { return children }
    if insideWebArea {
      // Browser HTML tables already expose all their rows in `children`; skip
      // the extra `kAXVisibleRowsAttribute` IPC on web pages.
      if webAreasArePages { return children }
      guard let visibleRows = elementsAttribute(element, kAXVisibleRowsAttribute as String),
        !visibleRows.isEmpty
      else { return children }
      return tableChildren(children: children, rows: nil, visibleRows: visibleRows)
    }
    guard let vals = AXBatchValues.read(element, attributes: tableRowAttrs, expectedCount: 2),
      let visibleRows = vals.elements(0), !visibleRows.isEmpty
    else { return children }
    return tableChildren(children: children, rows: vals.elements(1), visibleRows: visibleRows)
  }

  /// `children` without the rows missing from `visibleRows`, then any visible
  /// row the children lack (virtualised lists report rows only there), each
  /// element once, in child order. An empty or unknown `visibleRows` is no
  /// evidence that a row is off screen, so it drops nothing; unknown `rows`
  /// drops nothing either.
  static func tableChildren<Element: Hashable>(
    children: [Element], rows: [Element]?, visibleRows: [Element]?
  ) -> [Element] {
    guard let visibleRows, !visibleRows.isEmpty else { return children }
    let offscreen = Set(rows ?? []).subtracting(visibleRows)
    var seen = Set<Element>()
    var combined: [Element] = []
    combined.reserveCapacity(visibleRows.count)
    for child in children where !offscreen.contains(child) && seen.insert(child).inserted {
      combined.append(child)
    }
    for row in visibleRows where seen.insert(row).inserted {
      combined.append(row)
    }
    return combined
  }

  private static func elementsAttribute(_ element: AXUIElement, _ name: String) -> [AXUIElement]? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success else {
      return nil
    }
    return raw as? [AXUIElement]
  }

  static func frameFromAX(
    pos: AXValue, size: AXValue, screenH: CGFloat, minimumSide: CGFloat = 3
  ) -> CGRect? {
    guard AXValueGetType(pos) == .cgPoint, AXValueGetType(size) == .cgSize else { return nil }
    var origin = CGPoint.zero
    var sz = CGSize.zero
    AXValueGetValue(pos, .cgPoint, &origin)
    AXValueGetValue(size, .cgSize, &sz)
    // Minimum visual area gate. 1x1 anchors are a common tracking-
    // pixel idiom that Vimium correctly skips (Utils.areClientRectsTooSmall);
    // 3x3 is the conservative threshold that drops them without
    // touching real icon-only buttons (16x16+).
    if minimumSide > 0
      ? (sz.width < minimumSide || sz.height < minimumSide)
      : (sz.width <= 0 || sz.height <= 0)
    {
      return nil
    }
    return ScreenRect<AXSpace>(CGRect(origin: origin, size: sz)).toNS(primaryHeight: screenH).cgRect
  }
}

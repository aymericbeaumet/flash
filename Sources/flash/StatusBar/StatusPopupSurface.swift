import AppKit
import FlashTerminal

private final class StatusPopupPanel: NSPanel {
  var focusLost: (() -> Void)?
  var acceptsKeyboardFocus = false
  override var canBecomeKey: Bool { acceptsKeyboardFocus }
  override var canBecomeMain: Bool { false }

  init() {
    super.init(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: true)
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    animationBehavior = .none
    hidesOnDeactivate = false
    acceptsMouseMovedEvents = true
    level = OverlayPanel.statusBarClickWindowLevel
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
  }

  override func resignKey() {
    super.resignKey()
    focusLost?()
  }
}

/// Owns only presentation: which popup shows, where, and in which state. The
/// registry owns every session and keeps parsing PTYs after this panel hides;
/// each showing tells it once, on dismissal, that the showing ended.
final class StatusPopupSurface {
  let terminals: StatusTerminalRegistry
  private(set) var presentation: StatusPopupPresentation = .hidden
  private(set) var content: String = ""
  private(set) var isContentSnapshot = false
  private let panel = StatusPopupPanel()
  private let windowActionsEnabled: Bool
  private let container = NSView(frame: .zero)
  let terminalView = TerminalView(frame: .zero)
  private var lastLifecycleName: String?
  private var lastLifecycleFields: [String: String] = [:]
  private var lastLayoutName: String?
  private var lastLayoutFields: [String: String] = [:]
  private let exitLabel = NSTextField(labelWithString: "")
  /// The label a preview or pinned popup hangs from, or a standalone popup's
  /// label-less stand-in.
  private var region: StatusBarPopupRegion?
  /// Where this showing hangs from its label (`hangingFrame`), cleared when
  /// it ends.
  private var hang: PopupHang?
  private var visibleFrame = CGRect.zero
  private var style = Config.PopupStyle()
  private var font = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
  /// A hover preview whose panel waits for its first frame.
  private(set) var isAwaitingFirstFrame = false
  private var firstFrameFallback: DispatchWorkItem?
  /// A standalone showing whose session had no frame yet: measured to its
  /// first one as `[latency] popup_show state=cold`.
  private var showProbe: LatencyProbe?
  /// `resignKey` can re-enter while dismissal orders the panel out.
  private var resigningFocus = false
  /// Until when, on `clock`, a focused or standalone text popup follows its
  /// document; nil once it keeps the one it has.
  private var followsUntil: TimeInterval?
  /// Uptime seconds; a test's own clock.
  var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  var documentVTEncoder: ([FlashStatusTextSegment]) -> Data = StatusPopupController.documentVT
  /// Document representation kept unencoded while a frozen pager waits for
  /// an explicit restart (`registryWillChange(.replace)`).
  private enum StagedDocument: Equatable {
    case segments([FlashStatusTextSegment])
    case content(String)

    func encodedVT(using encoder: ([FlashStatusTextSegment]) -> Data) -> Data {
      switch self {
      case .segments(let segments):
        return encoder(segments)
      case .content(let content):
        return encoder(FlashStatusBarRenderer.segments(from: content))
      }
    }
  }
  private var encodedPagerDocument: (name: String, document: StagedDocument, data: Data)?
  private var pendingStagedDocument: (name: String, document: StagedDocument)?
  /// Reusable in-memory VT emulator for read-only hover previews of text
  /// popups: renders ANSI VT bytes straight into a `TerminalFrame` with zero
  /// temp file, zero `forkpty`, and zero `/usr/bin/less`.
  private var previewBuffer: TerminalPreviewBuffer?
  private var isDirectPreview = false
  private var hasAppliedSurfaceBackground = false
  private var appliedPaintedBackground: TerminalColor?
  private var appliedFallbackBackground: NSColor?
  private func isTextPopup(_ name: String) -> Bool { terminals.definitions[name] == nil }
  /// Whether a focused or standalone text popup still follows its document
  /// (`awaitValues`): a changed document then reloads the pager, as in a
  /// hover preview. Otherwise the popup keeps its document until an
  /// explicit restart.
  private var followsDocument: Bool {
    guard let followsUntil, presentation.isFocused, !isContentSnapshot else { return false }
    return clock() < followsUntil
  }
  var onFocusRequested: (() -> Void)?
  var willFocus: (() -> Void)?
  var willDismissFocus: (() -> Void)?
  var didDismissFocus: ((String) -> Void)?
  /// The popup panel lost key while a pinned or standalone popup was showing.
  /// The owner takes it off the screen; unset, the controller dismisses itself.
  var onFocusLost: (() -> Void)?
  /// Observation only: the registry has already been told the showing ended.
  var didDismiss: ((String) -> Void)?
  /// Observation only: the presentation or one of the registry's sessions
  /// changed.
  var didChange: (() -> Void)?
  var inputInterceptor: ((NSEvent) -> Bool)?

  var frame: CGRect { panel.frame }
  /// `[app] hide_from_capture` for the popup panel.
  var sharingType: NSWindow.SharingType {
    get { panel.sharingType }
    set { panel.sharingType = newValue }
  }
  var exitStatusText: String { exitLabel.stringValue }
  var isVisible: Bool { presentation.name != nil }
  var focusedName: String? { presentation.isFocused ? presentation.name : nil }

  func containsSnapshotAnchor(_ point: CGPoint) -> Bool {
    isContentSnapshot && region?.rect.contains(point) == true
  }

  init(terminals: StatusTerminalRegistry, windowActionsEnabled: Bool = true) {
    self.terminals = terminals
    self.windowActionsEnabled = windowActionsEnabled
    container.wantsLayer = true
    container.layer?.masksToBounds = true
    container.addSubview(terminalView)
    container.addSubview(exitLabel)
    panel.contentView = container
    panel.focusLost = { [weak self] in
      guard let self, self.presentation.isFocused, !self.resigningFocus else { return }
      self.resigningFocus = true
      defer { self.resigningFocus = false }
      if let onFocusLost = self.onFocusLost {
        onFocusLost()
      } else {
        self.dismiss(reason: "focus_lost")
      }
    }
    terminalView.onFocusRequested = { [weak self] in self?.onFocusRequested?() }
    terminalView.onFrameReceived = { [weak self] in
      self?.showAwaitedPreview()
      self?.applySurfaceBackground()
      self?.finishColdShowProbe()
    }
    terminalView.inputInterceptor = { [weak self] event in self?.inputInterceptor?(event) ?? false }
  }

  func registryWillChange(_ changes: [StatusTerminalChange]) {
    guard let name = presentation.name else { return }
    if changes.contains(.remove(name)) {
      dismiss(reason: "terminal_removed")
    } else if changes.contains(.replace(name)) {
      flushPendingStagedDocument(for: name)
      if presentation.isFocused { willDismissFocus?() }
    }
  }

  func registryDidChange() {
    guard let region, isVisible else { return }
    layout(region: region)
  }

  /// Show `region`'s popup hanging from that label; `visibleFrame` is the
  /// visible frame of the display whose bar draws it.
  func preview(
    _ region: StatusBarPopupRegion,
    visibleFrame: CGRect, style: Config.PopupStyle, font: NSFont,
    preservingContent: Bool = false
  ) {
    // A pinned popup keeps the label and screen it was pinned on (`refresh`
    // moves it with that label), and a standalone one has no label.
    guard !presentation.isFocused else { return }
    guard !isContentSnapshot || preservingContent else { return }
    if let previous = presentation.name, previous != region.name,
      terminals.isPager(previous) || isDirectPreview
    {
      dismiss(reason: "popup_changed")
    }
    isContentSnapshot = preservingContent
    self.region = region
    self.visibleFrame = visibleFrame
    self.style = style
    self.font = font
    transition(.anchor(name: region.name))
    layout(region: region)
    // A terminal popup whose session is gone dismissed itself in layout.
    guard isVisible else { return }
    terminalView.isRenderingEnabled = true
    presentPreview()
    logLifecycle(reason: "preview")
  }

  /// Order the preview's panel front once it has a frame to show, or after
  /// `firstFrameWait` at the latest.
  private func presentPreview() {
    guard terminalView.terminalFrame == nil else {
      endFirstFrameWait()
      if windowActionsEnabled { panel.orderFrontRegardless() }
      return
    }
    guard !isAwaitingFirstFrame else { return }
    isAwaitingFirstFrame = true
    let fallback = DispatchWorkItem { [weak self] in self?.showAwaitedPreview() }
    firstFrameFallback = fallback
    DispatchQueue.main.asyncAfter(
      deadline: .now() + StatusPopupController.firstFrameWait, execute: fallback)
  }

  /// The colour around the grid: the background a program paints itself
  /// (btop, tokscale), so it never sits inside a frame of the popup's own
  /// colour, else the popup's `bg`. The terminal's default background stays
  /// `bg` either way: only the surface follows the program.
  private func applySurfaceBackground() {
    let painted = terminalView.terminalFrame?.paintedBackground
    let fallback = terminalView.background
    if hasAppliedSurfaceBackground,
      appliedPaintedBackground == painted,
      painted != nil || appliedFallbackBackground == fallback
    {
      return
    }
    hasAppliedSurfaceBackground = true
    appliedPaintedBackground = painted
    appliedFallbackBackground = fallback
    let color = (painted?.nsColor ?? fallback).cgColor
    guard container.layer?.backgroundColor != color else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    container.layer?.backgroundColor = color
    CATransaction.commit()
  }

  private func showAwaitedPreview() {
    guard isAwaitingFirstFrame else { return }
    endFirstFrameWait()
    if isVisible, windowActionsEnabled { panel.orderFrontRegardless() }
  }

  private func endFirstFrameWait() {
    isAwaitingFirstFrame = false
    firstFrameFallback?.cancel()
    firstFrameFallback = nil
  }

  /// Show `name` standalone, centred on `visibleFrame` and focused. A
  /// terminal popup needs its registry session; a text popup brings the
  /// document it opens with and keeps it until an explicit restart.
  func show(
    name: String, document: [FlashStatusTextSegment]? = nil, visibleFrame: CGRect,
    style: Config.PopupStyle, font: NSFont
  ) {
    let isTerminal = terminals.definitions[name] != nil
    guard isTerminal ? terminals.session(named: name) != nil : document != nil else { return }
    let alreadyFocused = presentation == .standalone(name: name)
    if isVisible && presentation.name != name { dismiss(reason: "terminal_replaced") }
    // After the dismissal above, which ends any showing still being measured.
    if !alreadyFocused { showProbe = LatencyProbe.arm(.popupShow) }
    // Read before the layout that starts a text popup's pager.
    let wasRunning: Bool
    if case .running? = terminals.session(named: name)?.state {
      wasRunning = true
    } else {
      wasRunning = false
    }
    let standaloneRegion =
      alreadyFocused
      ? region ?? StatusBarPopupRegion(rect: .zero, name: name, content: "")
      : StatusBarPopupRegion(
        rect: .zero, name: name,
        content: document.map { $0.filter { !$0.ignore }.map(\.text).joined() } ?? "",
        document: document)
    region = standaloneRegion
    self.visibleFrame = visibleFrame
    self.style = style
    self.font = font
    transition(.standalone(name: name))
    layout(region: standaloneRegion)
    guard isVisible else {
      showProbe = nil
      return
    }
    terminalView.isRenderingEnabled = true
    if !alreadyFocused { willFocus?() }
    activateTerminalInput()
    logLifecycle(reason: "terminal_opened")
    // A process that was already running draws its screen with this showing.
    if wasRunning || Self.hasContent(terminalView.terminalFrame) {
      finishShowProbe(state: "warm")
    }
  }

  /// A started session has a frame before its program wrote anything, so a
  /// cold showing ends at the first frame that draws something.
  private func finishColdShowProbe() {
    guard showProbe != nil, Self.hasContent(terminalView.terminalFrame) else { return }
    finishShowProbe(state: "cold")
  }

  private static func hasContent(_ frame: TerminalFrame?) -> Bool {
    frame?.hasNonWhitespaceContent ?? false
  }

  /// `[latency] popup_show`: from the input that asked for a standalone popup
  /// to its content being ready to draw. `warm` attached to a process that
  /// was already running (persistent, started ahead, or previewed) and ends
  /// with the showing; `cold` started its process and ends at the first
  /// frame that program draws.
  private func finishShowProbe(state: String) {
    guard let probe = showProbe, let name = presentation.name else { return }
    showProbe = nil
    probe.finish(
      fields: [
        ("state", state), ("kind", terminals.definitions[name] != nil ? "terminal" : "text"),
        ("popup_id", StatusFormatDocument.stableID(name)),
      ],
      attributes: ["state": state])
  }

  /// A standalone popup follows its screen's visible frame: recentred, and a
  /// size given in percentages resizes its PTY.
  func repositionStandalone(visibleFrame: CGRect) {
    guard presentation.isStandalone, let region else { return }
    self.visibleFrame = visibleFrame
    layout(region: region)
  }

  /// `visibleFrameContaining` is the visible frame of the display that now
  /// holds the anchor. A monitor resize moves that display; keeping the frame
  /// from when the popup opened clamps it to a screen that no longer matches
  /// the label.
  func refresh(
    _ regions: [StatusBarPopupRegion],
    visibleFrameContaining: (CGRect) -> CGRect? = { _ in nil }
  ) {
    guard !presentation.isStandalone else { return }
    guard let name = presentation.name, let current = region else { return }
    guard let updated = StatusPopupController.span(matching: current, in: regions) else {
      if isContentSnapshot { return }
      dismiss(reason: "region_removed")
      return
    }
    let previousVisible = visibleFrame
    if let frame = visibleFrameContaining(updated.anchor) {
      visibleFrame = frame
    }
    if isTextPopup(name), followsDocument {
      region = updated
      layout(region: updated)
      return
    }
    if isTextPopup(name), presentation.isFocused || isContentSnapshot {
      let staged: StagedDocument =
        updated.document.map(StagedDocument.segments) ?? .content(updated.content)
      deferStagedDocument(staged, for: name)
      guard !isContentSnapshot else { return }
      // A focused pager keeps its document but still hangs from its label.
      var moved = current
      moved.rect = updated.rect
      moved.textBounds = updated.textBounds
      guard moved != current || visibleFrame != previousVisible else { return }
      region = moved
      layout(region: moved)
      return
    }
    if isContentSnapshot { return }
    region = updated
    layout(region: updated)
  }

  /// This showing opened on plugin values nobody was showing, so their
  /// plugins start sampling now and the document it has lacks them: for
  /// `StatusPopupController.documentSettle` it follows its document even
  /// focused or standalone, then keeps the one it has.
  func awaitValues() {
    guard isVisible else { return }
    followsUntil = clock() + StatusPopupController.documentSettle
  }

  /// A standalone text popup keeps the document it opened with, unless it
  /// still awaits the values its opening started reading (`awaitValues`);
  /// the latest collected one then waits for an explicit restart, as in a
  /// focused pager.
  func stageStandalone(_ documents: [String: [FlashStatusTextSegment]]) {
    guard presentation.isStandalone, let name = presentation.name,
      terminals.isPager(name), let document = documents[name]
    else { return }
    guard followsDocument, var following = region else {
      deferStagedDocument(.segments(document), for: name)
      return
    }
    following.document = document
    following.content = document.filter { !$0.ignore }.map(\.text).joined()
    guard following != region else { return }
    region = following
    layout(region: following)
  }

  private func deferStagedDocument(_ document: StagedDocument, for name: String) {
    if let encoded = encodedPagerDocument, encoded.name == name, encoded.document == document {
      pendingStagedDocument = nil
      return
    }
    pendingStagedDocument = (name, document)
  }

  private func flushPendingStagedDocument(for name: String) {
    guard let pending = pendingStagedDocument, pending.name == name else { return }
    pendingStagedDocument = nil
    let data = pending.document.encodedVT(using: documentVTEncoder)
    encodedPagerDocument = (name, pending.document, data)
    terminals.stagePopup(name: name, data: data)
  }

  /// A showing opens centred on its label. While the label only changes
  /// width, one edge staying put (a carousel line, a metric growing), the
  /// popup stays where it is rather than sliding sideways under a reader, as
  /// long as the label's centre is still over it. A label that moved (the
  /// bar re-laid out) or a changed screen hangs it from the label afresh.
  private func hangingFrame(region: StatusBarPopupRegion, size: CGSize) -> CGRect {
    let anchor = region.anchor
    let offset = CGFloat(style.offset)
    if let hang, hang.name == region.name, hang.visibleFrame == visibleFrame,
      abs(anchor.minX - hang.anchor.minX) < 0.5 || abs(anchor.maxX - hang.anchor.maxX) < 0.5
    {
      let kept = OverlayPanel.statusBarPopupFrame(
        span: CGRect(x: hang.x, y: anchor.minY, width: 0, height: anchor.height),
        popupSize: size, visibleFrame: visibleFrame, offset: offset)
      if kept.minX <= anchor.midX, anchor.midX <= kept.maxX {
        self.hang?.anchor = anchor
        return kept
      }
    }
    hang = PopupHang(name: region.name, visibleFrame: visibleFrame, x: anchor.midX, anchor: anchor)
    return OverlayPanel.statusBarPopupFrame(
      span: anchor, popupSize: size, visibleFrame: visibleFrame, offset: offset)
  }

  private struct PopupHang {
    var name: String
    var visibleFrame: CGRect
    /// The x the popup is centred on, before clamping to the screen.
    var x: CGFloat
    /// The label as last laid out, to tell a resize from a move.
    var anchor: CGRect
  }

  func updateStyle(_ style: Config.PopupStyle) {
    self.style = style
    if isVisible, let region { layout(region: region) }
  }

  func leaveAnchor() {
    guard presentation.applying(.leaveAnchor) != presentation else { return }
    dismiss(reason: "anchor_left")
  }

  func dismiss(reason: String = "dismiss", endsFocus: Bool = true) {
    let previousName = presentation.name
    let wasFocused = presentation.isFocused
    if wasFocused { willDismissFocus?() }
    transition(.dismiss)
    endFirstFrameWait()
    showProbe = nil
    terminalView.isRenderingEnabled = false
    terminalView.bind(session: nil)
    if windowActionsEnabled { panel.orderOut(nil) }
    logLifecycle(reason: reason)
    region = nil
    hang = nil
    isContentSnapshot = false
    encodedPagerDocument = nil
    pendingStagedDocument = nil
    isDirectPreview = false
    previewBuffer?.reset()
    hasAppliedSurfaceBackground = false
    appliedPaintedBackground = nil
    appliedFallbackBackground = nil
    if wasFocused && endsFocus { didDismissFocus?(reason) }
    guard let previousName else { return }
    terminals.hide(previousName)
    didDismiss?(previousName)
  }

  func focus() {
    guard isVisible, !presentation.isFocused, let name = presentation.name else { return }
    transition(.focus)
    if let region { layout(region: region) }
    guard isVisible, presentation.isFocused else { return }
    willFocus?()
    terminals.freezePopup(name: name) { [weak self] in
      guard let self, self.presentation.isFocused, self.presentation.name == name else {
        return
      }
      self.activateTerminalInput()
      self.logLifecycle(reason: "focus")
    }
  }

  private func activateTerminalInput() {
    endFirstFrameWait()
    guard windowActionsEnabled else { return }
    StatusPopupController.activateFlash()
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(terminalView)
  }

  private func diagnosticState() -> [String: String] {
    [
      "state":
        !isVisible
        ? "hidden"
        : presentation.isStandalone ? "standalone" : presentation.isFocused ? "focused" : "preview",
      "rendering_enabled": String(terminalView.isRenderingEnabled),
      "frame_ready": String(terminalView.terminalFrame != nil),
      "panel_visible": String(panel.isVisible),
      "window_actions_enabled": String(windowActionsEnabled),
    ]
  }

  private func logLifecycle(reason: String) {
    let fields = diagnosticState()
    let name = presentation.name
    guard lastLifecycleName != name || lastLifecycleFields != fields else { return }
    let popupName = name ?? lastLifecycleName
    lastLifecycleName = name
    lastLifecycleFields = fields
    var details = fields
    details["reason"] = reason
    details["popup_id"] = popupName.map(StatusFormatDocument.stableID) ?? "none"
    details["content_bytes"] = String(content.utf8.count)
    FlashLog.debug(
      "[popup] presentation_changed", fields: details,
      source: "core:StatusPopupController.presentation")
    if !isVisible {
      lastLayoutName = nil
      lastLayoutFields = [:]
    }
  }

  private func transition(_ event: StatusPopupPresentation.Event) {
    let next = presentation.applying(event)
    guard next != presentation else { return }
    // What one showing awaited is not owed to the next.
    if next.name != presentation.name {
      followsUntil = nil
      encodedPagerDocument = nil
      pendingStagedDocument = nil
      isDirectPreview = false
      previewBuffer?.reset()
    }
    presentation = next
    panel.acceptsKeyboardFocus = next.isFocused
    terminalView.drawsCursor = next.isFocused || next.isStandalone
    if next == .hidden {
      terminalView.isRenderingEnabled = false
      if windowActionsEnabled { panel.orderOut(nil) }
    }
    didChange?()
  }

  private func layout(region: StatusBarPopupRegion) {
    guard isVisible else { return }
    terminalView.drawsCursor = presentation.isFocused || presentation.isStandalone
    if terminalView.font != font { terminalView.font = font }
    let colors = StatusPopupColors(style)
    let foreground = colors.foreground
    let background = colors.background
    if terminalView.foreground != foreground { terminalView.foreground = foreground }
    if terminalView.background != background { terminalView.background = background }
    let cell = terminalView.cellSize
    let inset = CGFloat(style.padding + style.borderWidth)
    let maximumColumns = max(1, Int((visibleFrame.width - inset * 2) / max(1, cell.width)))
    let maximumRows = max(1, Int((visibleFrame.height - inset * 2) / max(1, cell.height)))
    let columns: Int
    let rows: Int
    /// `less` owns the last row for its prompt. A hover preview is a rendered
    /// document, so that row is a blank strip under the text; clip it instead
    /// of showing it. A focused pager keeps it — that is where `/` search
    /// input and less's own messages appear.
    var clippedRows = 0
    var exitText = ""
    var footerHeight: CGFloat = 0
    var sourceKind = "terminal"
    if let definition = terminals.definitions[region.name] {
      isDirectPreview = false
      guard let session = terminals.session(named: region.name) else {
        dismiss(reason: "terminal_missing")
        return
      }
      exitText = StatusPopupController.exitFooter(session.state, lifecycle: definition.lifecycle)
      footerHeight =
        exitText.isEmpty
        ? 0 : min(cell.height, max(0, visibleFrame.height - inset * 2 - cell.height))
      let grid = definition.size.grid(
        visible: visibleFrame.size, cell: cell, inset: inset, reservedHeight: footerHeight)
      columns = grid.columns
      rows = grid.rows
      // Bound first, so the rows judged are the screen the showing draws.
      terminalView.bind(session: session)
      var ended = terminals.hasEnded(region.name)
      if case .failed(let failure) = session.state, failure.isPermanent { ended = true }
      if ended { terminalView.drawsCursor = false }
      clippedRows = StatusPopupController.clippedTrailingRows(
        frame: terminalView.terminalFrame, rows: rows,
        interactive: presentation.isFocused || presentation.isStandalone, ended: ended)
      session.setColors(foreground: foreground, background: background)
      session.resize(columns: columns, rows: rows)
    } else {
      let interactive = presentation.isFocused || presentation.isStandalone
      let segments = region.document ?? FlashStatusBarRenderer.segments(from: region.content)
      let text = segments.filter { !$0.ignore }.map(\.text).joined()
      let available = min(
        maximumColumns,
        max(1, Int((CGFloat(style.maxWidth) - inset * 2) / max(1, cell.width))))
      // As wide as the widest line, from `min_width` (room for less's
      // prompt, and for wider data after Command-R) up to `max_width` and the
      // screen, where longer lines wrap.
      let grid = StatusPopupController.documentGrid(
        text: text, availableColumns: available, maximumRows: max(1, maximumRows - 1))
      columns = min(
        available,
        max(grid.columns, Int((CGFloat(style.minWidth) - inset * 2) / max(1, cell.width))))
      rows = min(maximumRows, grid.rows + 1)
      clippedRows =
        StatusPopupController.hidesPagerPromptRow(rows: rows, interactive: interactive) ? 1 : 0
      let staged: StagedDocument =
        region.document.map(StagedDocument.segments) ?? .content(region.content)
      func encodedData() -> Data {
        if let cached = encodedPagerDocument, cached.name == region.name, cached.document == staged
        {
          return cached.data
        }
        let data = documentVTEncoder(segments)
        encodedPagerDocument = (region.name, staged, data)
        return data
      }
      if !interactive {
        sourceKind = "preview"
        let data = encodedData()
        if !isContentSnapshot { pendingStagedDocument = nil }
        let previewRows = max(1, rows - clippedRows)
        let buffer = previewBuffer ?? TerminalPreviewBuffer(columns: columns, rows: previewRows)
        previewBuffer = buffer
        isDirectPreview = true
        let frame = buffer.render(
          data: data, columns: columns, rows: previewRows, foreground: foreground,
          background: background)
        terminalView.display(frame: frame, sourceID: ObjectIdentifier(buffer))
      } else {
        sourceKind = "pager"
        let wasDirectPreview = isDirectPreview
        isDirectPreview = false
        let session: TerminalSession
        if let existing = terminals.session(named: region.name), !followsDocument {
          session = existing
        } else {
          let data = encodedData()
          if !isContentSnapshot
            || (pendingStagedDocument?.name == region.name
              && pendingStagedDocument?.document == staged)
          {
            pendingStagedDocument = nil
          }
          session = terminals.preparePager(
            name: region.name, data: data, columns: columns, rows: rows)
        }
        terminalView.bind(session: session, preserveCurrentFrame: wasDirectPreview)
        session.setColors(foreground: foreground, background: background)
        session.resize(columns: columns, rows: rows)
      }
    }
    content = region.content
    // The session keeps every row; only the drawn height shrinks, so the
    // clipped prompt row never reaches the screen.
    let visibleRows = rows - clippedRows
    let layout = OverlayPanel.statusBarPopupLayout(
      textSize: CGSize(
        width: CGFloat(columns) * cell.width,
        height: CGFloat(visibleRows) * cell.height + footerHeight),
      padding: CGFloat(style.padding), borderWidth: CGFloat(style.borderWidth))
    let target: CGRect
    if presentation.isStandalone {
      target = CGRect(
        x: visibleFrame.midX - layout.popupSize.width / 2,
        y: visibleFrame.midY - layout.popupSize.height / 2,
        width: layout.popupSize.width, height: layout.popupSize.height)
    } else {
      target = hangingFrame(region: region, size: layout.popupSize)
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let painted = terminalView.terminalFrame?.paintedBackground
    hasAppliedSurfaceBackground = true
    appliedPaintedBackground = painted
    appliedFallbackBackground = background
    container.layer?.backgroundColor = (painted?.nsColor ?? background).cgColor
    container.layer?.borderColor = colors.border.cgColor
    container.layer?.borderWidth = CGFloat(style.borderWidth)
    container.layer?.cornerRadius = CGFloat(style.cornerRadius)
    if panel.frame != target { panel.setFrame(target, display: false) }
    terminalView.frame = CGRect(
      x: layout.labelFrame.minX, y: layout.labelFrame.minY + footerHeight,
      width: layout.labelFrame.width, height: CGFloat(visibleRows) * cell.height)
    exitLabel.stringValue = exitText
    exitLabel.isHidden = exitText.isEmpty
    exitLabel.font = font
    exitLabel.textColor = foreground
    exitLabel.frame = CGRect(
      x: layout.labelFrame.minX, y: layout.labelFrame.minY,
      width: layout.labelFrame.width, height: footerHeight)
    CATransaction.commit()
    let fields = [
      "source_kind": sourceKind,
      "columns": String(columns),
      "rows": String(rows),
      "content_bytes": String(region.content.utf8.count),
      "width": String(Double(target.width)),
      "height": String(Double(target.height)),
      "footer_visible": String(!exitText.isEmpty),
    ]
    if lastLayoutName != region.name || lastLayoutFields != fields {
      lastLayoutName = region.name
      lastLayoutFields = fields
      var details = fields.merging(diagnosticState()) { _, state in state }
      details["reason"] = "layout"
      details["popup_id"] = StatusFormatDocument.stableID(region.name)
      FlashLog.debug(
        "[popup] layout_changed", fields: details,
        source: "core:StatusPopupController.layout")
    }
  }

}

struct StatusPopupColors {
  let foreground: NSColor
  let background: NSColor
  let border: NSColor

  init(_ style: Config.PopupStyle) {
    background = Self.color(style.background) ?? .windowBackgroundColor
    border = Self.color(style.borderColor) ?? .clear
    // Terminal text is opaque: a translucent foreground is mixed over the
    // background it is drawn on.
    let foreground = Self.color(style.foreground) ?? .textColor
    let opaqueBackground = background.withAlphaComponent(1)
    self.foreground =
      foreground.alphaComponent < 1
      ? opaqueBackground.blended(
        withFraction: foreground.alphaComponent, of: foreground.withAlphaComponent(1))
        ?? foreground
      : foreground
  }

  private static func color(_ hex: String) -> NSColor? {
    guard hex.hasPrefix("#"), let number = UInt32(hex.dropFirst(), radix: 16) else { return nil }
    let rgba = hex.count == 9 ? number : (number << 8) | 255
    return NSColor(
      srgbRed: CGFloat((rgba >> 24) & 255) / 255,
      green: CGFloat((rgba >> 16) & 255) / 255, blue: CGFloat((rgba >> 8) & 255) / 255,
      alpha: CGFloat(rgba & 255) / 255)
  }
}

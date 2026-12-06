import AppKit
import FlashCore
import FlashProviders

/// Host wiring for native local dictation (`dictate start|stop|toggle|cancel`):
/// owns the `DictationController`, pushes live snapshots into the status bar
/// and overlay pill, routes completed transcripts into an open Flashlight /
/// command field or borrows the pasteboard for the focused app, and hooks bare
/// Escape cancellation while recording.
extension AppDelegate {
  func makeDictationController() -> DictationController {
    let postProcessor = PluginDictationPostProcessor(pluginManager: pluginManager)
    let controller = DictationController(
      config: config.dictation,
      makePipeline: {
        DictationPipeline(config: $0.pipelineConfig, postProcessor: postProcessor)
      })
    controller.isCommandLineOpen = { [weak self] in
      guard let overlay = self?.overlay else { return false }
      return MainActor.assumeIsolated { overlay.commandPromptVisible }
    }
    controller.onSnapshotChanged = { [weak self] snapshot in
      self?.handleDictationSnapshot(snapshot)
    }
    controller.onAlert = { [weak self] alert in
      guard let overlay = self?.overlay else { return }
      MainActor.assumeIsolated { overlay.displayAlert(alert) }
    }
    controller.onDeliverText = { [weak self] text in
      self?.deliverDictationText(text)
    }
    return controller
  }

  func performDictationCommand(_ command: DictationCommand) {
    let controller = ensureDictationController()
    switch command {
    case .start:
      controller.start()
    case .stop:
      controller.stop()
    case .toggle:
      controller.toggle()
    case .cancel:
      controller.cancel()
    }
  }

  /// Lazily ensures `dictationController` exists (e.g., if a test invokes a
  /// dictation command without running `applicationDidFinishLaunching`).
  func ensureDictationController() -> DictationController {
    if let existing = dictationController { return existing }
    let created = makeDictationController()
    dictationController = created
    return created
  }

  /// True when the status bar template explicitly references `#{flash.dictation}`
  /// elsewhere, so the mode pill should keep its mode text instead of duplicating.
  var statusBarTemplateHasExplicitDictation: Bool {
    config.statusBar.template.program.dependencies.values.contains("flash.dictation")
  }

  /// True when the visible status bar already displays dictation (either by
  /// substituting `#{flash.mode}` in place or via an explicit `#{flash.dictation}`),
  /// so the redundant floating overlay pill can stay hidden.
  var statusBarDisplaysDictation: Bool {
    guard statusBarVisible, !frontmostAppIsFullScreen, config.statusBar.enabled else {
      return false
    }
    let deps = config.statusBar.template.program.dependencies.values
    return deps.contains("flash.mode") || deps.contains("flash.dictation")
  }

  func handleDictationSnapshot(_ snapshot: DictationSnapshot) {
    let text = DictationStatusFormatter.statusText(for: snapshot)
    let inlineText = DictationStatusFormatter.inlineModeText(for: snapshot)
    let state = DictationStatusFormatter.statusState(for: snapshot.state)
    statusBarController?.updateDictation(text: text, state: state)
    statusItemController.refreshIcon()
    guard let overlay else { return }
    let suppressed = statusBarDisplaysDictation
    let modeOverride = statusBarTemplateHasExplicitDictation ? "" : inlineText
    let pillVisual: ModePillDictationVisual =
      statusBarTemplateHasExplicitDictation
      ? .none
      : DictationStatusFormatter.pillVisual(for: snapshot)
    MainActor.assumeIsolated {
      overlay.setModeDictationText(modeOverride, visual: pillVisual)
      overlay.updateDictationPill(snapshot, suppressedByStatusBar: suppressed)
    }
  }

  /// Smart delivery router:
  /// - When Flashlight / command line is open, insert directly at the caret
  ///   without touching the pasteboard or dismissing Flashlight.
  /// - Otherwise, borrow the pasteboard (`org.nspasteboard.TransientType`) and
  ///   dispatch the focused app's `clipboard paste`, restoring the user's
  ///   previous clipboard after `PasteboardSnapshot.returnDelayMs`.
  func deliverDictationText(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    if let overlay {
      let insertedIntoPrompt = MainActor.assumeIsolated { () -> Bool in
        guard overlay.commandPromptVisible else { return false }
        _ = overlay.insertTextAtCommandCursor(trimmed)
        return true
      }
      if insertedIntoPrompt { return }
    }

    guard let giveBack = borrowPasteboard(for: trimmed) else {
      FlashLog.warn("[dictation] pasteboard_lend_failed")
      return
    }
    performMappedCommand(.clipboardPaste) { _ in giveBack() }
  }

  func overlayDidCancelDictationIfRecording() -> Bool {
    guard dictationController?.cancelRecordingIfActive() == true else { return false }
    resetPendingNormalSequence(reason: "escape")
    return true
  }
}

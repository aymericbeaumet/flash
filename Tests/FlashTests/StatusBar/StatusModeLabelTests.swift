import XCTest

@testable import flash

final class StatusModeLabelTests: XCTestCase {
  func testOnlyModeInterpolationIsLiveAlongsideIdenticalLiteralAndAppText() {
    let model = FlashStatusBarTemplateEngine.render(
      template: .init(
        template:
          "#[pill]NORMAL #{flash.mode} NORMAL#[nopill] | #{flash.mode} | #{flash.focused_app_name}"),
      context: .init(focusedAppName: "NORMAL", modeLabel: "NORMAL"))

    let live = model.document.runs.filter(\.isModeLabel)
    XCTAssertEqual(live.map(\.text), ["NORMAL", "NORMAL"])
    XCTAssertEqual(live.map(\.pill), [true, false])
    XCTAssertEqual(
      model.document.runs.filter { !$0.isModeLabel }.map(\.text).joined(),
      "NORMAL  NORMAL |  | NORMAL")
  }

  func testModeInterpolationSurvivesConditionalExpansion() {
    let model = FlashStatusBarTemplateEngine.render(
      template: .init(template: "#[pill]#{?flash.focused_app_name,#{flash.mode},NONE}#[nopill]"),
      context: .init(focusedAppName: "App", modeLabel: "NØRMÅL"))

    let live = model.document.runs.filter(\.isModeLabel)
    XCTAssertEqual(live.count, 1)
    XCTAssertEqual(live.first?.text, "NØRMÅL")
    XCTAssertEqual(live.first?.pill, true)
  }

  func testTransformedModeValuesKeepTheirEvaluatedText() {
    let model = FlashStatusBarTemplateEngine.render(
      template: .init(template: "#{=/1:flash.mode} #{n:flash.mode} #{s/N/X/:flash.mode}"),
      context: .init(modeLabel: "NORMAL"))

    XCTAssertFalse(model.document.runs.contains(where: \.isModeLabel))
    XCTAssertEqual(model.document.runs.map(\.text).joined(), "N 6 XORMAL")
  }

  func testEmptyModeInterpolationKeepsItsPositionAndPillStyle() {
    let model = FlashStatusBarTemplateEngine.render(
      template: .init(template: "before#[pill]#{flash.mode}#[nopill]after"),
      context: .init(modeLabel: " "))

    let live = model.document.runs.filter(\.isModeLabel)
    XCTAssertEqual(live.count, 1)
    XCTAssertEqual(live.first?.text, "")
    XCTAssertEqual(live.first?.pill, true)
    XCTAssertEqual(live.first?.isStyleBoundary, false)
    XCTAssertEqual(model.modeDocument.filter(\.isModeLabel).count, 1)
    let resolved = model.document.runs.map { $0.isModeLabel ? "INSERT" : $0.text }.joined()
    XCTAssertEqual(resolved, "beforeINSERTafter")
  }

  func testAdjacentModeInterpolationsRemainSeparateIncludingEmptyValues() {
    for label in ["NORMAL", ""] {
      let model = FlashStatusBarTemplateEngine.render(
        template: .init(template: "#{flash.mode}#{flash.mode}"),
        context: .init(modeLabel: label))

      XCTAssertEqual(model.document.runs.filter(\.isModeLabel).count, 2)
      XCTAssertEqual(
        model.document.runs.map { $0.isModeLabel ? "INSERT" : $0.text }.joined(),
        "INSERTINSERT")
    }
  }

  /// The focused app's values say "focused", as every command does; the
  /// old `active` spellings are unknown values, never a silent blank.
  func testTheFocusedAppValuesAreTheOnlySpelling() {
    let config = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      template = "#{flash.active_app_name} #{flash.active_bundle_identifier}"
      """)
    let messages = config.loadingDiagnostics.map(\.message).joined(separator: "\n")
    XCTAssertTrue(messages.contains("unknown Flash value flash.active_app_name"), messages)
    XCTAssertTrue(messages.contains("unknown Flash value flash.active_bundle_identifier"), messages)
    XCTAssertEqual(
      FlashStatusBarTemplateEngine.sdkValue(for: "flash.focused_app_bundle_id"), .focusedAppBundleID
    )
  }

  func testNormalModeLabelStaysPlainWhenTextScopeIsEngaged() {
    let delegate = AppDelegate()
    delegate.config.mode.labels.normal = "NORMAL"
    _ = delegate.modeStore.dispatch(.startup(advancedEnabled: true))
    XCTAssertEqual(delegate.modeStore.mode, .normal)
    let element = TextScope.Element(pid: 42, identity: 1)
    _ = delegate.textScope.engage(element, in: "com.apple.Safari", reason: .click)

    XCTAssertEqual(delegate.mappingScope(for: .normal), .text)
    XCTAssertEqual(delegate.modeLabelText(.normal), "NORMAL")

    delegate.config.mode.labels.normal = "NRM"
    XCTAssertEqual(delegate.modeLabelText(.normal), "NRM")
  }

  func testDictationTextReplacesModePillInlineAndRestoresModeName() {
    _ = NSApplication.shared
    let panel = OverlayPanel()
    panel.modeLabels = Config.Mode.Labels(normal: "NORMAL", insert: "INSERT", command: "COMMAND")
    defer {
      panel.setModeDictationText("")
      panel.setModeSurface(
        .init(label: "NORMAL", style: .normal, barVisible: false, capturesInput: false))
      panel.orderOut(nil)
    }
    panel.setStatusBarModel(
      FlashStatusBarTemplateEngine.render(
        template: .init(template: "#[pill]#{flash.mode}#[nopill]"),
        context: .init(modeLabel: "NORMAL")))
    panel.setModeSurface(
      .init(label: "NORMAL", style: .normal, barVisible: true, capturesInput: false))
    XCTAssertEqual(
      panel.primaryStatusBarSurface.visibleRuns.first(where: \.segment.isModeLabel)?.segment.text
        .trimmingCharacters(in: .whitespaces),
      "NORMAL")

    panel.setModeDictationText(
      "▁▂▄█▆▃▁", visual: .levelBars([0.1, 0.25, 0.55, 1.0, 0.75, 0.4, 0.1]))
    XCTAssertEqual(
      panel.primaryStatusBarSurface.visibleRuns.first(where: \.segment.isModeLabel)?.segment.text
        .trimmingCharacters(in: .whitespaces),
      "▁▂▄█▆▃▁")

    panel.setModeDictationText("⠋", visual: .loadingSpinner(phase: 2, eightDot: false))
    XCTAssertEqual(
      panel.primaryStatusBarSurface.visibleRuns.first(where: \.segment.isModeLabel)?.segment.text
        .trimmingCharacters(in: .whitespaces),
      "⠋")

    panel.setModeDictationText("")
    XCTAssertEqual(
      panel.primaryStatusBarSurface.visibleRuns.first(where: \.segment.isModeLabel)?.segment.text
        .trimmingCharacters(in: .whitespaces),
      "NORMAL")
  }
}

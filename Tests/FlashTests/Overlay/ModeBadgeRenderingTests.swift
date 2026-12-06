import AppKit
import XCTest

@testable import flash

final class ModeBadgeRenderingTests: XCTestCase {
  func testOldStatusPublicationsCannotChangeLiveModeLabelOrPaletteOnEitherScreen() throws {
    let panel = OverlayPanel()
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let secondary = CGRect(x: -1200, y: 0, width: 1200, height: 800)
    let snapshot = OverlayPanel.ScreenSnapshot(
      screens: [
        (scale: 2, frame: primary, visibleFrame: primary, notch: nil),
        (scale: 1, frame: secondary, visibleFrame: secondary, notch: nil),
      ], unionFrame: primary.union(secondary), mainFrame: primary, mainScale: 2,
      mainVisibleFrame: primary, nativeStatusBarFallbackHeight: 26)
    let staleModel = FlashStatusBarTemplateEngine.render(
      template: .init(template: "#[pill]#{flash.mode}#[nopill] OLD #[pill]OLD#[nopill]"),
      context: .init(modeLabel: "OLD"))

    for labels in [
      Config.Mode.Labels(normal: "READY", insert: " TYPE ", command: "COMMAND"),
      .init(normal: "MODE", insert: "MODE", command: "PROMPT"),
    ] {
      panel.modeLabels = labels
      for (text, style, palette) in [
        (labels.normal, OverlayModeBadgeStyle.normal, OverlayPanel.normalPalette),
        (labels.insert, .insert, OverlayPanel.insertPalette),
        (labels.command, .command, OverlayPanel.commandPaletteValue),
        (labels.terminal, .command, OverlayPanel.commandPaletteValue),
        (labels.normal, .normal, OverlayPanel.normalPalette),
      ] {
        panel.modeSurface.label = text
        panel.modeSurface.style = style
        let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<2 {
          panel.setStatusBarModel(staleModel)
          panel.configureModeBadge(panelFrame: snapshot.unionFrame, screenSnapshot: snapshot)
          XCTAssertEqual(panel.secondaryStatusBars.count, 1)
          for surface in [panel.primaryStatusBarSurface] + panel.secondaryStatusBars {
            let modeIndex = try XCTUnwrap(surface.visibleRuns.firstIndex { $0.segment.isModeLabel })
            let item = surface.renderedItems[modeIndex]
            let pill = try XCTUnwrap(item.pill)
            XCTAssertEqual(item.style.text, label)
            XCTAssertEqual(pill.bottomCG, palette.bottomCG)
            XCTAssertEqual(pill.topCG, palette.topCG)
            XCTAssertEqual(pill.borderWidth, style == .normal ? 1 : 0)
            XCTAssertEqual(
              pill.borderCG,
              style == .normal ? OverlayPanel.statusModeNormalBorderCG : palette.borderCG)
            XCTAssertEqual(pill.foregroundCG, palette.foregroundCG)
            XCTAssertTrue(
              surface.canvasLayers.values.allSatisfy { $0.animationKeys()?.isEmpty != false })
            let literals = zip(surface.visibleRuns, surface.renderedItems).filter {
              !$0.0.segment.isModeLabel && !$0.0.segment.text.allSatisfy(\.isWhitespace)
            }
            XCTAssertEqual(literals.map(\.1.style.text), [" OLD ", "OLD"])
            surface.setHoverHighlight(surface.runFrames[modeIndex])
            XCTAssertEqual(surface.renderedItems[modeIndex].style.text, label)
            XCTAssertEqual(surface.renderedItems[modeIndex].pill?.bottomCG, palette.bottomCG)
            XCTAssertEqual(surface.renderedItems[modeIndex].pill?.topCG, palette.topCG)
            surface.setHoverHighlight(nil)
          }
        }
      }
    }
    XCTAssertFalse(panel.isVisible)
    XCTAssertFalse(panel.modeSurface.barVisible)
  }
}

import AppKit
import FlashProviders
import XCTest

@testable import flash

final class StatusItemTests: XCTestCase {
  func testIconSymbolAndSummaryReflectModeDictationAndHealthPrecedence() {
    let normal = StatusItemState(mode: .normal, modeLabel: "NORMAL")
    XCTAssertEqual(normal.symbolName, "bolt.fill")
    XCTAssertEqual(normal.statusSummary, "Flash · NORMAL")
    XCTAssertNil(normal.primaryHealthIssue)
    XCTAssertEqual(StatusItemController.iconImage(for: normal)?.isTemplate, true)

    let insert = StatusItemState(mode: .insert, modeLabel: "INSERT")
    XCTAssertEqual(insert.symbolName, "bolt")
    XCTAssertEqual(insert.statusSummary, "Flash · INSERT")

    let disabled = StatusItemState(mode: .disabled, advancedModeEnabled: false)
    XCTAssertEqual(disabled.symbolName, "bolt")
    XCTAssertEqual(disabled.statusSummary, "Flash · Ready")

    let recording = StatusItemState(
      mode: .insert, dictationEnabled: true, dictationState: .recording)
    XCTAssertEqual(recording.symbolName, "waveform")
    XCTAssertEqual(recording.statusSummary, "Flash · Dictating")

    let transcribing = StatusItemState(
      mode: .normal, dictationEnabled: true, dictationState: .transcribing)
    XCTAssertEqual(transcribing.symbolName, "waveform")
    XCTAssertEqual(transcribing.statusSummary, "Flash · Transcribing…")

    // Health precedence: accessibility > config diagnostics > failed plugins > dictation.
    let failedPlugin = StatusItemState(
      mode: .normal, dictationEnabled: true, dictationState: .recording, failedPluginCount: 2)
    XCTAssertEqual(failedPlugin.primaryHealthIssue, .failedPlugins(count: 2))
    XCTAssertEqual(failedPlugin.symbolName, "bolt.trianglebadge.exclamationmark")
    XCTAssertEqual(failedPlugin.statusSummary, "Flash · Dictating (2 Plugins Failed)")

    let configErr = StatusItemState(
      mode: .normal, configDiagnosticCount: 1, failedPluginCount: 3)
    XCTAssertEqual(configErr.primaryHealthIssue, .configDiagnostics(count: 1))
    XCTAssertEqual(configErr.symbolName, "bolt.trianglebadge.exclamationmark")

    let noAccessibility = StatusItemState(
      mode: .normal, accessibilityGranted: false, configDiagnosticCount: 2, failedPluginCount: 1)
    XCTAssertEqual(noAccessibility.primaryHealthIssue, .accessibilityRequired)
    XCTAssertEqual(noAccessibility.symbolName, "bolt.trianglebadge.exclamationmark")
    XCTAssertEqual(noAccessibility.statusSummary, "Flash · NORMAL (Accessibility Needed)")
  }

  func testMenuBuilderReflectsLiveStateAndConditionalEntries() {
    let controller = StatusItemController()

    // 1. Healthy NORMAL mode without dictation or update actions.
    let base = StatusItemState(
      mode: .normal, modeLabel: "NORMAL", advancedModeEnabled: true,
      dictationEnabled: false, statusBarVisible: true)
    let baseItems = controller.buildMenuItems(for: base)
    XCTAssertEqual(baseItems.first?.title, "Flash · NORMAL")
    XCTAssertEqual(baseItems.first?.isEnabled, false)

    let normalItem = baseItems.first { $0.title == "Normal Mode" }
    let insertItem = baseItems.first { $0.title == "Insert Mode" }
    let barItem = baseItems.first { $0.title == "Show Status Bar" }
    XCTAssertEqual(normalItem?.state, .on)
    XCTAssertEqual(insertItem?.state, .off)
    XCTAssertEqual(barItem?.state, .on)
    XCTAssertNil(baseItems.first { $0.title.contains("Dictation") })
    XCTAssertNil(baseItems.first { $0.title.contains("Updates") })
    XCTAssertNotNil(baseItems.first { $0.title == "Open Flashlight…" })
    XCTAssertNotNil(baseItems.first { $0.title == "Open Configuration…" })
    XCTAssertNotNil(baseItems.first { $0.title == "Reload Configuration" })
    XCTAssertNotNil(baseItems.first { $0.title == "Help & Inspector…" })
    XCTAssertNotNil(baseItems.first { $0.title == "Run Doctor" })
    XCTAssertNotNil(baseItems.first { $0.title == "About Flash" })
    XCTAssertNotNil(baseItems.first { $0.title == "Restart Flash" })
    XCTAssertNotNil(baseItems.first { $0.title == "Quit Flash" })

    // 2. INSERT mode with dictation enabled, update available, and accessibility warning.
    controller.updateActions = AboutUpdateActions(check: { _ in }, install: { _ in })
    let busy = StatusItemState(
      mode: .insert, modeLabel: "INSERT", advancedModeEnabled: true,
      dictationEnabled: true, dictationState: .recording,
      statusBarVisible: false, accessibilityGranted: false,
      availableUpdateVersion: "v1.9.0")
    let busyItems = controller.buildMenuItems(for: busy)
    XCTAssertEqual(busyItems[0].title, "Flash · Dictating (Accessibility Needed)")
    XCTAssertEqual(busyItems[1].title, "Grant Accessibility Permission…")
    XCTAssertEqual(busyItems.first { $0.title == "Normal Mode" }?.state, .off)
    XCTAssertEqual(busyItems.first { $0.title == "Insert Mode" }?.state, .on)
    XCTAssertEqual(busyItems.first { $0.title == "Show Status Bar" }?.state, .off)
    XCTAssertNotNil(busyItems.first { $0.title == "Stop Dictation" })
    XCTAssertNotNil(busyItems.first { $0.title == "Install Update v1.9.0…" })

    // 3. Advanced mode off omits Normal/Insert radio toggles.
    let simple = StatusItemState(mode: .disabled, advancedModeEnabled: false)
    let simpleItems = controller.buildMenuItems(for: simple)
    XCTAssertNil(simpleItems.first { $0.title == "Normal Mode" })
    XCTAssertNil(simpleItems.first { $0.title == "Insert Mode" })
  }

  func testMenuNeedsUpdateRefreshesOnOpenAndDispatchesActions() {
    let controller = StatusItemController()
    controller.updateActions = AboutUpdateActions(check: { _ in }, install: { _ in })

    var refreshPermissionsFlags: [Bool] = []
    var currentState = StatusItemState(
      mode: .normal, dictationEnabled: true, failedPluginCount: 1)
    controller.stateProvider = { refresh in
      refreshPermissionsFlags.append(refresh)
      return currentState
    }

    var fired: [String] = []
    controller.actions = StatusItemActions(
      enterNormalMode: { fired.append("normal") },
      enterInsertMode: { fired.append("insert") },
      openFlashlight: { fired.append("flashlight") },
      toggleDictation: { fired.append("dictation") },
      toggleStatusBar: { fired.append("statusbar") },
      openConfiguration: { fired.append("config_open") },
      reloadConfiguration: { fired.append("config_reload") },
      openHelp: { fired.append("help") },
      openPluginsInspector: { fired.append("plugins") },
      runDoctor: { fired.append("doctor") },
      openAccessibilitySettings: { fired.append("accessibility") },
      checkForUpdates: { fired.append("updates") },
      restartFlash: { fired.append("restart") },
      quit: { fired.append("quit") })

    let menu = NSMenu()
    controller.menuNeedsUpdate(menu)
    XCTAssertEqual(refreshPermissionsFlags, [true])
    XCTAssertNotNil(menu.items.first { $0.title == "1 Plugin Failed — Open Inspector…" })

    func trigger(_ title: String) {
      guard let item = menu.items.first(where: { $0.title == title }),
        let action = item.action, let target = item.target
      else {
        XCTFail("missing menu item \(title)")
        return
      }
      _ = target.perform(action, with: item)
    }

    trigger("1 Plugin Failed — Open Inspector…")
    trigger("Normal Mode")
    trigger("Insert Mode")
    trigger("Open Flashlight…")
    trigger("Start Dictation")
    trigger("Show Status Bar")
    trigger("Open Configuration…")
    trigger("Reload Configuration")
    trigger("Help & Inspector…")
    trigger("Run Doctor")
    trigger("Check for Updates…")
    trigger("Restart Flash")
    trigger("Quit Flash")

    XCTAssertEqual(
      fired,
      [
        "plugins", "normal", "insert", "flashlight", "dictation", "statusbar",
        "config_open", "config_reload", "help", "doctor", "updates", "restart", "quit",
      ])

    // Dynamic update on next menu open switches warning to Accessibility.
    currentState = StatusItemState(mode: .insert, accessibilityGranted: false)
    controller.menuNeedsUpdate(menu)
    XCTAssertEqual(refreshPermissionsFlags, [true, true])
    trigger("Grant Accessibility Permission…")
    XCTAssertEqual(fired.last, "accessibility")
  }
}

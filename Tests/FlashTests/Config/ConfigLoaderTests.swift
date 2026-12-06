import AppKit
import FlashCore
import Foundation
import XCTest

@testable import flash

final class ConfigLoaderTests: XCTestCase {
  func testAppMappingsParseWithExactBundleIDAndLayeredRemoval() {
    let config = ConfigLoader.parseLayers(
      [
        .init(
          text: """
            [mode.apps."com.apple.Safari".normal.mappings]
            "u" = ["flash", "tab", "new"]
            "cmd+shift+]" = ["flash", "tab", "next"]
            """),
        .init(
          text: """
            [mode.apps."com.apple.Safari".normal.mappings]
            "u" = false
            "cmd+shift+}" = ["flash", "tab", "previous"]
            """),
      ], environment: [:])
    XCTAssertTrue(config.diagnostics.isEmpty, "\(config.diagnostics)")
    let safari = config.mode.appMappings["com.apple.Safari"]
    XCTAssertEqual(safari?.normal.first?.action.command, .tabPrev)
    XCTAssertTrue(safari?.unmapped[.normal]?.contains("u") == true)
  }

  func testAppMappingsRejectUnknownScopeAndUnmodifiedCommandKey() {
    let config = ConfigLoader.parse(
      """
      [mode.apps."com.apple.Safari".unknown.mappings]
      "x" = ["flash", "tab", "new"]
      [mode.apps."com.apple.Safari".command.mappings]
      "x" = ["flash", "tab", "new"]
      """)
    XCTAssertEqual(config.diagnostics.count, 2)
    XCTAssertTrue(config.diagnostics.map(\.message).contains { $0.contains("unknown") })
    XCTAssertTrue(config.diagnostics.map(\.message).contains { $0.contains("single modified key") })
  }

  /// `[mode.text] enabled` and `[mode.apps."<bundle>".text] enabled` decide where
  /// NORMAL engages a field: the switch beside the global or app text
  /// mappings. A value of another type is rejected and
  /// the default kept.
  func testTextEngagementKeysParseAndReject() {
    let config = ConfigLoader.parse(
      """
      [mode.text]
      enabled = false
      [mode.text.mappings]
      "H" = ["flash", "history", "back"]
      [mode.apps."com.microsoft.VSCode".text]
      enabled = true
      [mode.apps."com.apple.Safari".text]
      enabled = false
      [mode.apps."com.apple.Safari".normal.mappings]
      "r" = false
      """)
    XCTAssertTrue(config.diagnostics.isEmpty, "\(config.diagnostics.map(\.message))")
    XCTAssertFalse(config.mode.textEnabled)
    XCTAssertEqual(
      config.mode.text.first { $0.key == "H" }?.action, .flashCommand(.historyBack),
      "the table keeps its place under the switch")
    XCTAssertEqual(config.mode.appMappings["com.microsoft.VSCode"]?.engagesText, true)
    XCTAssertEqual(config.mode.appMappings["com.apple.Safari"]?.engagesText, false)
    XCTAssertTrue(
      config.mode.appMappings["com.apple.Safari"]?.unmapped[.normal]?.contains("r") == true)
    XCTAssertTrue(Config.default.mode.textEnabled)
    XCTAssertTrue(Config.default.mode.appMappings.values.allSatisfy { $0.engagesText == nil })

    let rejected = ConfigLoader.parse(
      """
      [mode.text]
      enabled = "yes"
      [mode.apps."com.apple.Safari".text]
      enabled = "yes"
      """)
    let messages = rejected.diagnostics.map(\.message)
    XCTAssertEqual(messages.count, 2, "\(messages)")
    XCTAssertTrue(messages.contains { $0.contains("mode.text.enabled") }, "\(messages)")
    XCTAssertTrue(
      messages.contains { $0.contains("mode.apps.com.apple.Safari.text.enabled") }, "\(messages)")
    XCTAssertTrue(rejected.mode.textEnabled, "a rejected value keeps the default")
    XCTAssertNil(rejected.mode.appMappings["com.apple.Safari"]?.engagesText)
  }

  func testConfigCheckLocatesInvalidAppBundleID() {
    let file = URL(fileURLWithPath: "/tmp/flash-app-mappings.toml")
    let result = ConfigCheck.run(
      fileURL: file,
      text: """
        [mode.apps."not a bundle".normal.mappings]
        "x" = ["flash", "undo"]
        """,
      defaultLayer: nil, pluginSettings: nil)
    XCTAssertEqual(result.exitCode, 1)
    XCTAssertEqual(result.lines.count, 1)
    XCTAssertTrue(result.lines[0].contains("/tmp/flash-app-mappings.toml:1:1:"))
    XCTAssertTrue(result.lines[0].contains("bundle ID"))
  }

  func testAppTextSwitchAndMappingsShareOneTable() {
    let config = ConfigLoader.parse(
      """
      [mode.apps."com.microsoft.VSCode".text]
      enabled = true
      [mode.apps."com.microsoft.VSCode".text.mappings]
      "H" = ["flash", "history", "back"]
      """)
    XCTAssertEqual(config.loadingDiagnostics.map(\.message), [])
    let app = config.mode.appMappings["com.microsoft.VSCode"]
    XCTAssertEqual(app?.engagesText, true)
    XCTAssertEqual(app?.text.first { $0.key == "H" }?.action, .flashCommand(.historyBack))
  }

  func testAppTextSwitchRejectsABooleanInPlaceOfItsTable() {
    let config = ConfigLoader.parse(
      """
      [mode.apps."com.microsoft.VSCode"]
      text = true
      """)
    XCTAssertEqual(config.loadingDiagnostics.count, 1)
    XCTAssertTrue(config.loadingDiagnostics.first?.message.contains("must be a table") == true)
    XCTAssertNil(config.mode.appMappings["com.microsoft.VSCode"]?.engagesText)
  }

  func testWindowRulesRequireCompleteValidGeometry() {
    let config = ConfigLoader.parse(
      """
      [[window_rules]]
      bundle_id = "com.apple.Safari"
      title_contains = "Inbox"
      position = "lefthalf"
      screen = 1
      [[window_rules]]
      bundle_id = "com.apple.Terminal"
      x = 5
      y = 10
      width = 90
      height = 80
      """)
    XCTAssertTrue(config.diagnostics.isEmpty, "\(config.diagnostics)")
    XCTAssertEqual(config.windowRules.count, 2)
    XCTAssertEqual(config.windowRules[0].bundleID, "com.apple.Safari")
    XCTAssertEqual(config.windowRules[0].titleContains, "Inbox")
    XCTAssertEqual(config.windowRules[0].move?.screen, 1)
    XCTAssertEqual(config.windowRules[1].bundleID, "com.apple.Terminal")

    let invalid = ConfigLoader.parse(
      """
      [[window_rules]]
      bundle_id = "com.apple.Safari"
      x = 20
      width = 80
      """)
    XCTAssertEqual(invalid.windowRules.count, 0)
    XCTAssertTrue(
      invalid.diagnostics.map(\.message).contains { $0.contains("x, y, width, and height") })
  }
  func testModeScrollLineDefaultsAndOverrides() {
    let defaults = ConfigLoader.parse("")
    XCTAssertEqual(defaults.mode.scrollStep, 60)
    XCTAssertEqual(defaults.mode.scrollStepLines, 3)
    XCTAssertEqual(defaults.mode.scrollPageLines, 20)
    let configured = ConfigLoader.parse(
      """
      [mode]
      scroll_step = 90
      scroll_step_lines = 1
      scroll_page_lines = 1000
      """)
    XCTAssertTrue(configured.diagnostics.isEmpty)
    XCTAssertEqual(configured.mode.scrollStep, 90)
    XCTAssertEqual(configured.mode.scrollStepLines, 1)
    XCTAssertEqual(configured.mode.scrollPageLines, 1000)
  }

  func testModeScrollLineCountsRejectOutOfRangeAndNonIntegerValues() {
    for field in ["scroll_step_lines", "scroll_page_lines"] {
      for invalid in ["0", "-1", "1001", "1.5", "\"3\""] {
        let config = ConfigLoader.parse("[mode]\n\(field) = \(invalid)")
        XCTAssertEqual(config.diagnostics.count, 1, "\(field) = \(invalid)")
        XCTAssertEqual(config.mode.scrollStepLines, 3)
        XCTAssertEqual(config.mode.scrollPageLines, 20)
      }
    }
  }

  func testModeRejectsObsoleteScrollPageFraction() {
    let config = ConfigLoader.parse("[mode]\nscroll_page_fraction = 0.5")
    XCTAssertEqual(config.diagnostics.count, 1)
    XCTAssertTrue(config.diagnostics[0].message.contains("scroll_page_fraction"))
    XCTAssertEqual(config.mode.scrollPageLines, 20)
  }

  func testHyperDefaultsAreTheAppleFunctionRow() throws {
    let root = TestPaths.repoRoot
    let toml = try String(
      contentsOf: root.appendingPathComponent("config.default.toml"), encoding: .utf8)
    let config = ConfigLoader.parse(toml)
    XCTAssertTrue(
      config.diagnostics.isEmpty, config.diagnostics.map(\.message).joined(separator: "\n"))
    let byKey = Dictionary(
      uniqueKeysWithValues: config.mode.hyper.map {
        ($0.key, $0.action.diagnosticDescription)
      })
    XCTAssertEqual(byKey["1"], "flash key system --key=brightness_down")
    XCTAssertEqual(byKey["2"], "flash key system --key=brightness_up")
    XCTAssertEqual(byKey["3"], "flash missioncontrol toggle")
    XCTAssertEqual(byKey["4"], "flash key system --key=spotlight")
    XCTAssertEqual(byKey["5"], "flash key system --key=dictation")
    XCTAssertEqual(byKey["6"], "flash key system --key=focus")
    XCTAssertEqual(byKey["7"], "flash key system --key=media_previous")
    XCTAssertEqual(byKey["8"], "flash key system --key=media_play")
    XCTAssertEqual(byKey["9"], "flash key system --key=media_next")
    XCTAssertEqual(byKey["0"], "flash key system --key=mute")
    XCTAssertEqual(byKey["-"], "flash key system --key=volume_down")
    XCTAssertEqual(byKey["="], "flash key system --key=volume_up")
    XCTAssertEqual(byKey["shift+1"], "flash key function --key=f1")
    XCTAssertEqual(byKey["shift+0"], "flash key function --key=f10")
    XCTAssertEqual(byKey["shift+-"], "flash key function --key=f11")
    XCTAssertEqual(byKey["shift+="], "flash key function --key=f12")
    XCTAssertNil(byKey["+"])
  }

  /// The only mode transitions bound by default are NORMAL's vim keys: `i`
  /// enters INSERT, and only it (Flash never edits text), and `:` opens the
  /// command line.
  /// `mode leave` (but for TERMINAL's Command-W), `mode terminal` and a
  /// pre-filled command line are the user's to bind.
  func testModeTransitionDefaultsAreNormalsVimKeys() {
    let closePopup = NormalModeInterpreter.canonicalizeMappingKey("cmd+w")
    let insertKeys = Set(["i"].map(key))
    let commandLineKey = key(":")
    for config in [Config.default, ConfigLoader.parse("")] {
      var insertEntries: Set<String> = []
      for (scope, mappings) in [
        ("all", config.mode.all), ("normal", config.mode.normal), ("insert", config.mode.insert),
        ("command", config.mode.command), ("terminal", config.mode.terminal),
        ("hyper", config.mode.hyper),
      ] {
        for mapping in mappings {
          switch mapping.action.command {
          case .leaveMode? where scope == "terminal" && mapping.key == closePopup:
            // TERMINAL is a focused popup: Command-W leaves it, closing the popup.
            break
          case .insertMode? where scope == "normal" && insertKeys.contains(mapping.key):
            insertEntries.insert(mapping.key)
          case .commandMode? where scope == "normal" && mapping.key == commandLineKey:
            break
          case .leaveMode?, .insertMode?, .commandMode?, .enterCommand?, .terminalMode?:
            XCTFail("Mode transition must be explicitly configured: \(scope) \(mapping.key)")
          default:
            break
          }
        }
      }
      XCTAssertEqual(insertEntries, insertKeys)
      XCTAssertEqual(
        config.mode.normal.first { $0.key == commandLineKey }?.action.command, .commandMode)
      XCTAssertEqual(
        config.mode.terminal.first { $0.key == closePopup }?.action.command, .leaveMode)
    }
  }

  func testPolymorphicVRoutesHoldOutsideTextAndVisualInText() {
    for config in [Config.default, ConfigLoader.parse("")] {
      XCTAssertNil(config.mode.all.first { $0.key == key("cmd+ctrl+h") })
      XCTAssertNil(config.mode.all.first { $0.key == key("cmd+ctrl+d") })
      XCTAssertEqual(
        config.mode.compiledNormal.mapping(for: key("v"))?.action.command, .holdMode(.primary))
      XCTAssertEqual(
        config.mode.compiledText.mapping(for: key("v"))?.action.command, .visualMode(.charwise))
      XCTAssertEqual(
        config.mode.compiledNormal.mapping(for: key("V"))?.action.command, .visualMode(.linewise))
    }
  }

  /// No default chord opens the window switcher: Option-Tab is swallowed
  /// unmapped in NORMAL and reaches the app in INSERT, like any other chord.
  /// `:ls` and `window switch` open it.
  func testNoDefaultChordOpensTheWindowSwitcher() throws {
    let root = TestPaths.repoRoot
    let bundled = ConfigLoader.parse(
      try String(contentsOf: root.appendingPathComponent("config.default.toml"), encoding: .utf8))
    for config in [Config.default, ConfigLoader.parse(""), bundled] {
      for mappings in [config.mode.all, config.mode.normal, config.mode.insert] {
        XCTAssertNil(mappings.first { $0.action.command == .windowSwitch() })
        XCTAssertNil(mappings.first { $0.key == key("alt+tab") })
      }
    }
  }

  func testExplicitModeTransitionMappingsAreAccepted() {
    let config = ConfigLoader.parse(
      """
      [mode.all.mappings]
      "cmd+ctrl+<escape>" = ["flash", "mode", "leave"]
      [mode.normal.mappings]
      "i" = ["flash", "mode", "insert"]
      ":" = ["flash", "mode", "command"]
      "<leader><space>" = ["flash", "mode", "command", "--input=flashlight "]
      """
    )
    XCTAssertTrue(config.diagnostics.isEmpty)
    XCTAssertEqual(
      config.mode.all.first { $0.key == key("cmd+ctrl+<escape>") }?.action.command, .leaveMode)
    XCTAssertEqual(config.mode.normal.first { $0.key == "i" }?.action.command, .insertMode)
    XCTAssertEqual(config.mode.normal.first { $0.key == key(":") }?.action.command, .commandMode)
    XCTAssertEqual(
      config.mode.normal.first { $0.key == key("\\<space>") }?.action.command,
      .enterCommand(input: "flashlight ", restoreMode: false))
  }

  func testRestoreModeFlagSurvivesMappingParsingSoInsertResumesAfterThePicker() {
    // The emoji picker case: fired from INSERT, the command surface must hand
    // the user back to INSERT instead of dropping them into NORMAL mid-typing.
    let config = ConfigLoader.parse(
      """
      [mode.all.mappings]
      "cmd+ctrl+<space>" = ["flash", "mode", "command", \
        "--input=:flashlight @emojis ", "--restore-mode"]
      "cmd+<space>" = ["flash", "mode", "command", "--input=:flashlight "]
      """
    )
    XCTAssertTrue(config.diagnostics.isEmpty)
    XCTAssertEqual(
      config.mode.all.first { $0.key == key("cmd+ctrl+<space>") }?.action.command,
      .enterCommand(input: "flashlight @emojis ", restoreMode: true))
    // Without the flag the surface still returns to NORMAL.
    XCTAssertEqual(
      config.mode.all.first { $0.key == key("cmd+<space>") }?.action.command,
      .enterCommand(input: "flashlight ", restoreMode: false))
  }

  func testCommandMappingsOverrideAllWithoutReplacingCommandTyping() {
    let config = ConfigLoader.parse(
      """
      [mode.all.mappings]
      "cmd+ctrl+<escape>" = ["flash", "mode", "leave"]
      [mode.command.mappings]
      "cmd+ctrl+<escape>" = ["flash", "mode", "insert"]
      "ctrl+j" = ["flash", "mode", "normal"]
      "x" = ["flash", "mode", "leave"]
      "gg" = ["flash", "mode", "leave"]
      "<leader>x" = ["flash", "mode", "leave"]
      """)
    XCTAssertEqual(config.mode.command.count, 2)
    XCTAssertEqual(
      config.mode.command.first { $0.key == "cmd+ctrl+escape" }?.action.command, .insertMode)
    XCTAssertEqual(config.mode.command.first { $0.key == "ctrl-j" }?.action.command, .normalMode)
    XCTAssertEqual(config.diagnostics.count, 3)
    XCTAssertTrue(
      config.diagnostics.map(\.message).contains {
        $0.contains("must be a single modified key")
      })
    XCTAssertTrue(ConfigLoader.parse("").mode.command.isEmpty)
  }

  func testAllModeLeaveMappingEnablesAdvancedMode() {
    let config = ConfigLoader.parse(
      """
      [mode.all.mappings]
      "cmd+ctrl+<escape>" = ["flash", "mode", "leave"]
      """)
    XCTAssertTrue(config.warnings.isEmpty)
    XCTAssertTrue(config.mode.containsNormalModeMapping)
    XCTAssertTrue(config.mode.containsAdvancedModeMapping)
  }

  func testDefaultsWhenEmpty() {
    let c = ConfigLoader.parse("")
    XCTAssertEqual(c.hints.keys, "<qwerty_homerow+qwerty_toprow>")
    XCTAssertEqual(c.resolvedAlphabet.layoutName, "qwerty")
    XCTAssertEqual(c.hints.minLength, 1)
    XCTAssertEqual(c.hints.magicModifiers, ["cmd", "ctrl", "alt", "shift"])
    XCTAssertEqual(c.overlay.fontSize, 12)
    XCTAssertEqual(c.overlay.hintFG, "#302505")
    XCTAssertEqual(c.overlay.hintBGTop, "#FFF785")
    XCTAssertEqual(c.overlay.hintBGBottom, "#FFC542")
    XCTAssertEqual(c.overlay.hintBorder, "#E3BE23")
    for rawKey in ["c", "d", "m"] {
      XCTAssertNil(c.mode.normal.first { $0.key == key(rawKey) })
    }
    XCTAssertEqual(c.mode.normal.first { $0.key == "j" }?.action.command, .move(.down))
    XCTAssertEqual(c.mode.normal.first { $0.key == "k" }?.action.command, .move(.up))
    XCTAssertEqual(c.mode.normal.first { $0.key == "u" }?.action.command, .undo)
    XCTAssertEqual(c.mode.normal.first { $0.key == key("ctrl+r") }?.action.command, .redo)
    XCTAssertEqual(c.mode.normalLeader, "\\")
    XCTAssertEqual(c.mode.hyperKey, "<leader>")
    XCTAssertEqual(c.mode.resolvedHyperKey, "\\")
    XCTAssertNil(c.mode.normal.first(where: { $0.key == key("\\<space>") }))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("cf") })?.action.command,
      .mouseTarget(.click(.rightClick, modifiers: [])))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("ctrl+f") })?.action.command,
      .move(.pageDown))
    XCTAssertNil(c.mode.normal.first(where: { $0.key == key("sf") }))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("df") })?.action.command,
      .mouseTarget(.click(.doubleClick, modifiers: [])))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("mf") })?.action.command,
      .mouseTarget(.move))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == "s" })?.action.command,
      .mouseText(.click(.leftClick, modifiers: [])))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("cs") })?.action.command,
      .mouseText(.click(.rightClick, modifiers: [])))
    XCTAssertNil(c.mode.normal.first(where: { $0.key == key("ctrl+s") }))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("ds") })?.action.command,
      .mouseText(.click(.doubleClick, modifiers: [])))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("ms") })?.action.command,
      .mouseText(.move))
    for gone in ["gw", "cgw", "dgw", "mgw", "S", "C"] {
      XCTAssertNil(c.mode.normal.first(where: { $0.key == key(gone) }), gone)
    }
    XCTAssertEqual(
      c.mode.normal.first { $0.key == "s" }?.origin, ModeMapping.defaultOrigin)
    XCTAssertEqual(c.mode.normal.first { $0.key == "j" }?.origin, ModeMapping.defaultOrigin)
    // `F` is the grid twin of `f`.
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("cF") })?.action.command,
      .mouseGrid(.init(.click(.rightClick, modifiers: []))))
    XCTAssertNil(c.mode.normal.first(where: { $0.key == key("ctrl+shift+f") }))
    XCTAssertNil(c.mode.normal.first(where: { $0.key == key("sF") }))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == "F" })?.action.command,
      .mouseGrid(.init(.click(.leftClick, modifiers: []))))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("dF") })?.action.command,
      .mouseGrid(.init(.click(.doubleClick, modifiers: []))))
    // Triple click ships unbound: `t` is the new-tab mapping, and a key that
    // is both a mapping and the prefix of a longer one waits for the sequence
    // timeout before it fires.
    XCTAssertNil(c.mode.normal.first(where: { $0.key == key("tf") }))
    XCTAssertNil(c.mode.normal.first(where: { $0.key == key("tF") }))
    XCTAssertNotNil(c.mode.normal.first(where: { $0.key == key("t") }))
    // Primary click has no modified chord of its own: magic modifiers on the
    // final hint key cover that. Right-click is the `c` prefix: cf / cF / cs.
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("mF") })?.action.command,
      .mouseGrid(.init(.move)))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == "y" })?.action.command,
      .yankSelection(register: nil))
    // `i` is the explicit INSERT entry, and vim's other insert keys are
    // unbound; `gi` focuses an input and keeps NORMAL. No other scope enters
    // INSERT by default.
    XCTAssertEqual(c.mode.normal.first(where: { $0.key == "i" })?.action.command, .insertMode)
    for unbound in ["I", "a", "A", "o", "O"] {
      XCTAssertNil(c.mode.normal.first(where: { $0.key == key(unbound) }), unbound)
    }
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("gi") })?.action.command, .focusInput)
    for mapping in c.mode.all + c.mode.insert + c.mode.command + c.mode.terminal {
      XCTAssertNotEqual(mapping.action.command, .insertMode, mapping.key)
      XCTAssertNotEqual(mapping.action.command, .focusInput, mapping.key)
    }
    XCTAssertNil(c.mode.normal.first(where: { $0.key == "cmd+space" }))
    XCTAssertEqual(c.mode.normal.first(where: { $0.key == "n" })?.action.command, .findNext)
    XCTAssertEqual(c.mode.normal.first(where: { $0.key == "N" })?.action.command, .findPrevious)
    for rawKey in ["gN", "yy", "e"] {
      XCTAssertNil(c.mode.normal.first { $0.key == key(rawKey) })
    }
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == "ctrl-o" })?.action.command,
      .movementBack)
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == "ctrl-i" })?.action.command,
      .movementForward)
    XCTAssertEqual(c.mode.normal.first { $0.key == key("H") }?.action.command, .historyBack)
    XCTAssertEqual(c.mode.normal.first { $0.key == key("L") }?.action.command, .historyForward)
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("[a") })?.action.command,
      .appPrev)
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("]a") })?.action.command,
      .appNext)
    XCTAssertEqual(c.mode.normal.first { $0.key == key("[t") }?.action.command, .tabPrev)
    XCTAssertEqual(c.mode.normal.first { $0.key == key("]t") }?.action.command, .tabNext)
    XCTAssertEqual(c.mode.normal.first { $0.key == "t" }?.action.command, .tabNew)
    XCTAssertEqual(c.mode.normal.first { $0.key == key("[m") }?.action.command, .tabMovePrev)
    XCTAssertEqual(c.mode.normal.first { $0.key == key("]m") }?.action.command, .tabMoveNext)
    XCTAssertEqual(
      c.mode.normal.first { $0.key == key("[w") }?.action.command, .focusWindow(.app(.previous)))
    XCTAssertEqual(
      c.mode.normal.first { $0.key == key("]w") }?.action.command, .focusWindow(.app(.next)))
    for rawKey in ["[a", "]a", "[w", "]w", "[t", "]t", "[m", "]m"] {
      XCTAssertEqual(
        c.mode.normal.first(where: { $0.key == key(rawKey) })?.repeatsOnFinalKey,
        true,
        "expected default bracket mapping \(rawKey) to repeat")
    }
    for rawKey in [
      "[[", "]]", "[b", "T", "[p", "]p", "[h", "]h", "]b", "[B", "]B",
      "[e", "]e", "[s", "]s",
    ] {
      XCTAssertNil(
        c.mode.normal.first(where: { $0.key == key(rawKey) }),
        "expected removed default mapping \(rawKey) to stay unbound")
    }
    XCTAssertEqual(c.mode.labels.normal, "NORMAL")
    XCTAssertEqual(c.mode.labels.insert, "INSERT")
    XCTAssertEqual(c.mode.labels.command, "COMMAND")
    XCTAssertTrue(c.mode.all.isEmpty)
    XCTAssertTrue(c.mode.insert.isEmpty)
    XCTAssertTrue(c.flashlight.ignoredApps.isEmpty)
    XCTAssertEqual(c.flashlight.appDirectories, Config.Flashlight.defaultAppDirectories)
    XCTAssertTrue(c.plugins.thirdParty.isEmpty)
    XCTAssertEqual(
      c.statusBar.template.template,
      "#[align=left]#[pill]#{flash.mode}#[nopill]#[align=right]#[fg=#EBCB8B]#{flash.date}")
    XCTAssertEqual(c.statusBar.template.variables.count, 2)
    XCTAssertTrue(c.flashlight.aliases.isEmpty)
    XCTAssertEqual(c.flashlight.suggestionCount, 10)
    XCTAssertTrue(c.flashlight.precedence.isEmpty)
    XCTAssertEqual(c.flashlight.precedenceAliveBonus, 10)
    XCTAssertFalse(c.debug.httpInspectorEnabled)
    XCTAssertEqual(c.debug.httpInspectorHost, "localhost")
    XCTAssertEqual(c.debug.httpInspectorPort, 4242)
  }

  func testDefaultNormalModeOmitsCmdChords() {
    let c = ConfigLoader.parse("")
    func command(_ raw: String) -> URLCommand? {
      c.mode.normal.first(where: { $0.key == key(raw) })?.action.command
    }
    for chord in [
      "cmd+tab", "cmd+shift+tab", "cmd+1", "cmd+9", "cmd+r", "cmd+shift+r",
      "cmd+<lbracket>", "cmd+<rbracket>", "cmd+shift+<lbracket>",
      "cmd+shift+<rbracket>", "cmd+t", "cmd+shift+t", "cmd+w", "cmd+n", "cmd+f",
    ] {
      XCTAssertNil(command(chord), "expected no default ⌘ binding for \(chord)")
    }
    XCTAssertNil(command("ctrl+tab"))
    XCTAssertNil(command("ctrl+shift+tab"))
  }

  func testParsesStatusBarTemplateAndExplicitSources() {
    let c = ConfigLoader.parse(
      """
      [statusbar]
      template = "#[align=left]#{flash.focused_app_bundle_id} #{flash.mode}#[align=right]#{flash.plugins.ready_count} | #{flash.sysinfo.power_summary} | #{flash.source.script} | #(date +%H:%M)"
      [statusbar.sources.script]
      command = ["/bin/sh", "~/bin/right-status.sh"]
      interval = 30
      cycle_interval = 5
      """)

    XCTAssertEqual(
      c.statusBar.sources["script"],
      FlashStatusBarSourceDefinition(
        command: ["/bin/sh", "~/bin/right-status.sh"],
        intervalSeconds: 30, cycleIntervalSeconds: 5))
    XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")
    let sources = Dictionary(
      uniqueKeysWithValues: c.statusBar.template.variables.map { ($0.token, $0.source) })
    XCTAssertEqual(sources["flash.focused_app_bundle_id"], .sdk(.focusedAppBundleID))
    XCTAssertEqual(sources["flash.mode"], .sdk(.modeLabel))
    XCTAssertEqual(sources["flash.plugins.ready_count"], .plugin(.readyCount))
    XCTAssertEqual(
      sources["flash.sysinfo.power_summary"],
      .plugin(.statusSegment(pluginID: "sysinfo", name: "power_summary")))
    XCTAssertEqual(c.statusBar.template.sourceNames, ["script"])
    XCTAssertTrue(
      StatusFormatProgram.compile(source: c.statusBar.template.template).dependencies.containsJobs)
  }

  func testObservedPluginsAreThoseTheEnabledBarOrItsPopupsShow() {
    let toml = """
      [statusbar]
      enabled = true
      template = "#{flash.sysinfo.cpu_summary} #{flash.plugins.ready_count}"
      [popup.details]
      text = "#{flash.sysinfo.memory_details} #{flash.sysinfo.cpu_label}"
      """
    // The built-in monitors observe on their own (`MonitorTests`).
    var config = ConfigLoader.parse(toml)
    config.monitors = [:]
    XCTAssertEqual(Set(config.statusSegmentsRead().keys), ["sysinfo"])
    XCTAssertEqual(
      config.statusSegmentsRead(),
      ["sysinfo": ["cpu_summary", "cpu_label", "memory_details"]])
    var hidden = ConfigLoader.parse(
      toml.replacingOccurrences(of: "enabled = true", with: "enabled = false"))
    hidden.monitors = [:]
    XCTAssertEqual(hidden.statusSegmentsRead(), [:], "a hidden bar observes nothing")
  }

  func testDeclaredWindowLayoutsAreTheProportionalWindowMoveMappings() {
    let config = ConfigLoader.parse(
      """
      [mode.all.mappings]
      "alt+m" = ["flash", "window", "move", "--position=maximized"]
      "alt+z" = ["flash", "window", "move", "--x=10.6925%", "--y=10.6925%", "--width=78.615%", "--height=78.615%"]
      [mode.normal.mappings]
      "z" = ["flash", "window", "move", "--x=10.6925%", "--y=10.6925%", "--width=78.615%", "--height=78.615%"]
      """)
    XCTAssertEqual(
      config.mode.declaredWindowLayouts,
      [
        .proportional(
          ProportionalWindowFrame(
            xPercent: 10.6925, yPercent: 10.6925, widthPercent: 78.615, heightPercent: 78.615))
      ])
  }

  func testShownPopupNamesComeFromTheEnabledBarsMarkers() {
    let toml = """
      [statusbar]
      enabled = true
      template = \"\"\"
      #[popup=feed]x#[nopopup] #[fg=red,popup=cpu]y #[popup=inline:%41]z
       #[popup=date]%H:%M#[nopopup]
      \"\"\"
      """
    XCTAssertEqual(ConfigLoader.parse(toml).statusBar.shownPopupNames, ["feed", "cpu", "date"])
    XCTAssertEqual(
      ConfigLoader.parse(toml.replacingOccurrences(of: "enabled = true", with: "enabled = false"))
        .statusBar.shownPopupNames, [])
  }

  func testStatusBarEnabledIsTheSoleVisibilitySwitch() {
    // Off by default, and a template alone does NOT imply visibility —
    // `enabled` is the only condition for the bar to appear.
    XCTAssertFalse(ConfigLoader.parse("").statusBar.enabled)
    XCTAssertFalse(
      ConfigLoader.parse(
        """
        [statusbar]
        template = "#{flash.mode}"
        """
      ).statusBar.enabled)

    let on = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      """)
    XCTAssertTrue(on.statusBar.enabled)
    XCTAssertTrue(on.loadingDiagnostics.isEmpty)

    // Non-boolean values are rejected with a diagnostic and leave the
    // default (off) in place.
    let bad = ConfigLoader.parse(
      """
      [statusbar]
      enabled = "yes"
      """)
    XCTAssertFalse(bad.statusBar.enabled)
    XCTAssertFalse(bad.loadingDiagnostics.isEmpty)
  }

  func testParsesStatusBarTemplateAsTripleQuotedMultiline() {
    let c = ConfigLoader.parse(
      """
      [statusbar]
      template = \"\"\"
        #[align=left]#{flash.mode}\\
        #[align=right]#{flash.plugins.ready_count} | #{flash.date}
        \"\"\"
      """)

    let t = c.statusBar.template
    // Status templates ignore newlines before rendering, so multi-line TOML
    // strings become one continuous template.
    XCTAssertEqual(
      t.template.trimmingCharacters(in: .whitespacesAndNewlines),
      "#[align=left]#{flash.mode}#[align=right]#{flash.plugins.ready_count} | #{flash.date}")
    XCTAssertEqual(
      Set(t.variables.map(\.token)), ["flash.mode", "flash.plugins.ready_count", "flash.date"])
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testStatusBarTemplateIgnoresNewlines() {
    let c = ConfigLoader.parse(
      """
      [statusbar]
      template = \"\"\"
      #[align=left]#{flash.mode}
      #[align=centre]#{flash.focused_app_name}
      #[align=right]#{flash.date}
      \"\"\"
      """)

    let model = FlashStatusBarTemplateEngine.render(
      template: c.statusBar.template, context: .init(focusedAppName: "App", modeLabel: "NORMAL"))
    XCTAssertEqual(model.modeDocument.map(\.text).joined(), "NORMAL")
    XCTAssertEqual(model.appDocument.map(\.text).joined(), "App")
    XCTAssertFalse(model.document.runs.contains { $0.text.contains("\n") })
    XCTAssertEqual(
      Set(c.statusBar.template.variables.map(\.token)),
      ["flash.mode", "flash.focused_app_name", "flash.date"])
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testParsesHostPrimitiveStatusBarVariables() {
    let c = ConfigLoader.parse(
      """
      [statusbar]
      template = "#[align=left]#H#h #{host} #{host_short} #{user} #{uid} #{pid}"
      """)

    let sources = Dictionary(
      uniqueKeysWithValues: c.statusBar.template.variables.map { ($0.token, $0.source) })
    XCTAssertEqual(sources["host"], .sdk(.host))
    XCTAssertEqual(sources["host_short"], .sdk(.hostShort))
    XCTAssertEqual(sources["user"], .sdk(.user))
    XCTAssertEqual(sources["uid"], .sdk(.uid))
    XCTAssertEqual(sources["pid"], .sdk(.pid))
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testSecureInputIsAFlashValueThatReadsOneOrEmpty() {
    let c = ConfigLoader.parse(
      """
      [statusbar]
      template = "#{?flash.secure_input,SECURE,}"
      """)
    XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")
    XCTAssertEqual(
      c.statusBar.template.variables.first { $0.token == "flash.secure_input" }?.source,
      .sdk(.secureInput))
    for secure in [true, false] {
      let model = FlashStatusBarTemplateEngine.evaluate(
        template: c.statusBar.template, context: FlashStatusBarContext(secureInput: secure)
      ).model
      XCTAssertEqual(
        (model.modeText + model.appText + model.rightText).contains("SECURE"), secure,
        "secure=\(secure)")
    }
    XCTAssertEqual(
      FlashStatusBarTemplateEngine.formatContext(FlashStatusBarContext(secureInput: true))
        .values["flash.secure_input"], "1")
  }

  func testNativeTmuxValuesWithoutFlashContextAreValidAndEmpty() {
    for token in [
      "session_name", "window_name", "window_index", "pane_index", "pane_id", "sesion_name",
    ] {
      let c = ConfigLoader.parse(
        """
        [statusbar]
        template = "#{\(token)}"
        """)
      XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")
      XCTAssertEqual(
        StatusFormatProgram.compile(source: c.statusBar.template.template).evaluate().text, "")
    }
  }

  func testUnknownFlashValueIsAConfigError() {
    let c = ConfigLoader.parse(
      """
      [statusbar]
      template = "#{flash.focused_ap_name}"
      """)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("unknown Flash value flash.focused_ap_name")
      })
  }

  func testComparatorLiteralArgumentsAreNotValidatedAsVariables() {
    // Comparator arguments are format strings — the literal NORMAL must
    // not be rejected as an unknown variable name.
    let c = ConfigLoader.parse(
      """
      [statusbar]
      template = "#{?#{==:#{flash.mode},NORMAL},N,-}"
      """)

    XCTAssertTrue(c.statusBar.template.variables.contains { $0.token == "flash.mode" })
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testInvalidStatusBarTemplateReportsCompilerDiagnostics() {
    let c = ConfigLoader.parse(
      """
      [statusbar]
      template = "#{?#{flash.mode},yes,no"
      """)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.hasPrefix("statusbar.template:") && $0.message.contains("format byte")
      }, "\(c.loadingDiagnostics.map(\.message))")
  }

  func testUndefinedStatusSourceReportsItsName() {
    let c = ConfigLoader.parse(
      """
      [statusbar]
      template = "#{flash.source.missing}"
      """)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("references undefined source missing")
      })
  }

  func testParsesModeLabelsInlineTable() {
    let c = ConfigLoader.parse(
      """
      [mode]
      labels = { normal = "N", insert = "I", command = "C" }
      """)

    XCTAssertEqual(c.mode.labels.normal, "N")
    XCTAssertEqual(c.mode.labels.insert, "I")
    XCTAssertEqual(c.mode.labels.command, "C")
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testInvalidModeLabelsReportDiagnostic() {
    let c = ConfigLoader.parse(
      """
      [mode]
      labels = { normal = "N", insert = "I" }
      """)

    XCTAssertEqual(c.mode.labels.normal, "NORMAL")
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("mode.labels must be")
      })
  }

  func testKeyboardLayoutIsAutoOrAnInputSourceID() {
    XCTAssertEqual(ConfigLoader.parse("").app.keyboardLayout, "auto")
    let explicit = ConfigLoader.parse(
      """
      [app]
      keyboard_layout = "com.apple.keylayout.Colemak"
      """)
    XCTAssertTrue(explicit.loadingDiagnostics.isEmpty)
    XCTAssertEqual(explicit.app.keyboardLayout, "com.apple.keylayout.Colemak")

    for invalid in ["\"qwerty\"", "\"\"", "true"] {
      let c = ConfigLoader.parse(
        """
        [app]
        keyboard_layout = \(invalid)
        """)
      XCTAssertEqual(c.app.keyboardLayout, "auto", invalid)
      XCTAssertTrue(
        c.loadingDiagnostics.contains {
          $0.message.contains("app.keyboard_layout must be \"auto\" or an input-source ID")
            && $0.location?.line == 2
        }, invalid)
    }
  }

  func testParsesHintsSection() {
    let toml = """
      [hints]
      keys = "<colemak_homerow+colemak_toprow>"
      min_length = 2
      magic_modifiers = ["cmd", "alt"]
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertEqual(c.hints.keys, "<colemak_homerow+colemak_toprow>")
    XCTAssertEqual(c.resolvedAlphabet.layoutName, "colemak")
    XCTAssertEqual(c.hints.minLength, 2)
    XCTAssertEqual(c.hints.magicModifiers, ["cmd", "alt"])
  }

  func testParsesFlashlightIgnoredApps() {
    let c = ConfigLoader.parse(
      """
      [flashlight]
      ignored_apps = ["Flash", "com.flash.app", "/Applications/Flash.app"]
      """)

    XCTAssertEqual(
      c.flashlight.ignoredApps,
      ["Flash", "com.flash.app", "/Applications/Flash.app"])
  }

  func testParsesMultilineFlashlightIgnoredApps() {
    let c = ConfigLoader.parse(
      """
      [flashlight]
      ignored_apps = [
        "com.flash.app",
        "com.flash.native-fixture",
        "com.flash.native-oracle",
        "com.flash.vimium-oracle",
      ]
      """)

    XCTAssertEqual(
      c.flashlight.ignoredApps,
      [
        "com.flash.app",
        "com.flash.native-fixture",
        "com.flash.native-oracle",
        "com.flash.vimium-oracle",
      ])
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testParsesPluginReferences() throws {
    let source = URL(fileURLWithPath: "/Users/test/.config/flash/flash.toml")
    let sha = "1234567890abcdef1234567890abcdef12345678"
    let c = ConfigLoader.parse(
      """
      [plugins]
      enabled = ["defaults", "TMUX"]
      third_party = ["github:user/project@\(sha)", "file:../plugins/spotify"]
      """,
      sourceURL: source)

    XCTAssertEqual(c.plugins.enabled, ["defaults", "tmux"])
    XCTAssertEqual(c.plugins.thirdParty.count, 2)
    XCTAssertEqual(c.plugins.thirdParty[0].raw, "github:user/project@\(sha)")
    if case .github(let owner, let repository, let commit) = c.plugins.thirdParty[0].kind {
      XCTAssertEqual(owner, "user")
      XCTAssertEqual(repository, "project")
      XCTAssertEqual(commit, sha)
    } else {
      XCTFail("expected github plugin reference")
    }
    if case .file(let path) = c.plugins.thirdParty[1].kind {
      XCTAssertEqual(path, "/Users/test/.config/plugins/spotify")
    } else {
      XCTFail("expected file plugin reference")
    }
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testGithubPluginRequiresCommitSHA() throws {
    // Branch / tag references are rejected: only a full 40-char commit SHA
    // pin protects against silent upstream-controlled updates.
    XCTAssertNil(PluginReference.parse("github:user/project"))
    XCTAssertNil(PluginReference.parse("github:user/project@main"))
    XCTAssertNil(PluginReference.parse("github:user/project@v1.2.3"))
    XCTAssertNil(PluginReference.parse("github:user/project@1234567"))  // short SHA
    XCTAssertNotNil(
      PluginReference.parse("github:user/project@1234567890abcdef1234567890abcdef12345678"))
    // Uppercase hex is normalized to lowercase so users can paste straight
    // from any tool without surprises.
    let upper = PluginReference.parse(
      "github:user/project@1234567890ABCDEF1234567890ABCDEF12345678")
    if case .github(_, _, let commit)? = upper?.kind {
      XCTAssertEqual(commit, "1234567890abcdef1234567890abcdef12345678")
    } else {
      XCTFail("expected normalized lowercase commit")
    }
  }

  func testParsesFlashlightAliasesAndPrecedence() {
    let c = ConfigLoader.parse(
      #"""
      [flashlight.aliases]
      "!g" = "!google"
      "@t" = "@tabs"
      gh = "!github"

      [flashlight.precedence]
      Terminals = 200
      tabs = 120
      notes = -10

      [flashlight]
      suggestion_count = 12
      precedence_alive_bonus = 25
      """#)

    XCTAssertEqual(c.flashlight.aliases["!g"], "!google")
    XCTAssertEqual(c.flashlight.aliases["@t"], "@tabs")
    XCTAssertEqual(c.flashlight.aliases["gh"], "!github")
    XCTAssertEqual(c.flashlight.precedence["terminals"], 200)
    XCTAssertEqual(c.flashlight.precedence["tabs"], 120)
    XCTAssertEqual(c.flashlight.precedence["notes"], -10)
    XCTAssertEqual(c.flashlight.suggestionCount, 12)
    XCTAssertEqual(c.flashlight.precedenceAliveBonus, 25)
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testParsesFlashlightBangs() {
    let c = ConfigLoader.parse(
      #"""
      [flashlight.bangs]
      jira = "https://example.atlassian.net/browse/{query}"
      docs = { url = "https://docs.example.com/search?q={query}", description = "Search the docs" }
      home = "https://intranet.example.com"
      """#)
    XCTAssertEqual(c.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(
      c.flashlight.bangs,
      [
        "jira": .init(url: "https://example.atlassian.net/browse/{query}", description: ""),
        "docs": .init(
          url: "https://docs.example.com/search?q={query}", description: "Search the docs"),
        "home": .init(url: "https://intranet.example.com", description: ""),
      ])
    XCTAssertEqual(c.valueLocations["flashlight.bangs.jira"], ConfigLocation(line: 2, column: 8))
    XCTAssertEqual(c.valueLocations["flashlight.bangs.docs"], ConfigLocation(line: 3, column: 8))
    XCTAssertTrue(Config.default.flashlight.bangs.isEmpty)
  }

  /// A bang's name is one lowercase word, its URL http or https with
  /// `{query}` as its only braces, and its trigger nobody else's: Flash's own
  /// `!f` and `!clip` and a bundled plugin's bang keep their owners.
  func testFlashlightBangsAreValidatedWithTheirPositions() {
    let c = ConfigLoader.parse(
      #"""
      [flashlight.bangs]
      Jira = "https://x.example/{query}"
      ftp = "ftp://x.example/{query}"
      bare = "x.example/{query}"
      typo = "https://x.example/{q}"
      empty = ""
      nourl = { description = "no url" }
      extra = { url = "https://x.example", kind = "search" }
      f = "https://x.example/{query}"
      clip = "https://x.example/{query}"
      fh = "https://x.example/{query}"
      num = 42
      ok = "https://x.example/{query}"
      """#)
    XCTAssertEqual(c.flashlight.bangs.keys.sorted(), ["ok"])
    func diagnostic(_ prefix: String) -> ConfigDiagnostic? {
      c.loadingDiagnostics.first { $0.message.hasPrefix(prefix) }
    }
    let all = c.loadingDiagnostics.map(\.logMessage).joined(separator: "\n")
    XCTAssertEqual(
      diagnostic("flashlight.bangs.Jira: a bang name is lowercase letters and digits")?.location,
      ConfigLocation(line: 2, column: 8), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.ftp must be an http or https URL")?.location,
      ConfigLocation(line: 3, column: 7), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.bare must be an http or https URL")?.location,
      ConfigLocation(line: 4, column: 8), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.typo takes no braces but {query}")?.location,
      ConfigLocation(line: 5, column: 8), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.empty must be an http or https URL")?.location,
      ConfigLocation(line: 6, column: 9), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.nourl needs url = \"https://")?.location,
      ConfigLocation(line: 7, column: 9), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.extra: unknown key 'kind'; known keys: url, description")?
        .location,
      ConfigLocation(line: 8, column: 9), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.f is one of Flash's own bangs (!f)")?.location,
      ConfigLocation(line: 9, column: 5), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.clip is the clipboard plugin's bang")?.location,
      ConfigLocation(line: 10, column: 8), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.fh is the firefox plugin's bang")?.location,
      ConfigLocation(line: 11, column: 6), all)
    XCTAssertEqual(
      diagnostic("flashlight.bangs.num must be a URL string or a table { url =")?.location,
      ConfigLocation(line: 12, column: 7), all)
    XCTAssertEqual(c.loadingDiagnostics.count, 11, all)
  }

  /// `@<type>` is one word: a dotted source name from before resource types
  /// is rejected where a configuration writes one, naming the type it meant.
  func testADottedSourceNameIsRejectedWithTheTypeItMeant() {
    let c = ConfigLoader.parse(
      #"""
      [flashlight.aliases]
      "@ft" = "@firefox.tabs"

      [flashlight.precedence]
      "notes.notes" = -10

      [mode.all.mappings]
      "cmd+ctrl+e" = ["flash", "mode", "flashlight", "--query=@emojis.glyphs"]
      "cmd+ctrl+o" = ["flash", "mode", "command", "--input=:flashlight @clipboard.history "]
      """#)
    let messages = c.loadingDiagnostics.map(\.message).joined(separator: "\n")
    XCTAssertNil(c.flashlight.aliases["@ft"])
    XCTAssertNil(c.flashlight.precedence["notes.notes"])
    XCTAssertTrue(messages.contains("did you mean @tabs?"), messages)
    XCTAssertTrue(messages.contains("notes.notes is not a resource type"), messages)
    XCTAssertTrue(messages.contains("did you mean @notes?"), messages)
    XCTAssertTrue(messages.contains("did you mean @emojis?"), messages)
    XCTAssertTrue(messages.contains("did you mean @clipboard?"), messages)
    XCTAssertNil(c.mode.all.first { $0.key == self.key("cmd+ctrl+e") })
  }

  func testInvalidFlashlightConfigReportsDiagnosticsAndKeepsDefaults() {
    let c = ConfigLoader.parse(
      #"""
      [flashlight.aliases]
      "!g" = ""
      "@ft" = 42

      [flashlight.precedence]
      firefox = "high"

      [flashlight]
      suggestion_count = 0
      precedence_alive_bonus = -1
      """#)

    XCTAssertTrue(c.flashlight.aliases.isEmpty)
    XCTAssertEqual(c.flashlight.suggestionCount, 10)
    XCTAssertNil(c.flashlight.precedence["firefox"])
    XCTAssertEqual(c.flashlight.precedenceAliveBonus, 10)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("flashlight.aliases.!g must be a non-empty quoted string")
      })
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("flashlight.aliases.@ft must be a non-empty quoted string")
      })
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains(
          "flashlight.precedence.firefox must be an integer between -10000 and 10000")
      })
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("flashlight.suggestion_count must be an integer between 1 and 100")
      })
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains(
          "flashlight.precedence_alive_bonus must be an integer between 0 and 10000")
      })
  }

  func testParsesPluginSettingsTables() throws {
    let c = ConfigLoader.parse(
      """
      [plugins.player]
      cli = "/opt/homebrew/bin/player"
      retries = 3
      verbose = true

      [plugins.websearch]
      engines = ["google", "ddg"]
      """)

    XCTAssertEqual(c.plugins.settings["player"]?["cli"], .string("/opt/homebrew/bin/player"))
    XCTAssertEqual(c.plugins.settings["player"]?["retries"], .int(3))
    XCTAssertEqual(c.plugins.settings["player"]?["verbose"], .bool(true))
    XCTAssertEqual(
      c.plugins.settings["websearch"]?["engines"], .stringArray(["google", "ddg"]))

    let playerJSON = c.pluginConfigJSON(for: "player")
    let data = try XCTUnwrap(playerJSON.data(using: .utf8))
    let object = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(object["cli"] as? String, "/opt/homebrew/bin/player")
    XCTAssertEqual(object["retries"] as? Int, 3)
    XCTAssertEqual(object["verbose"] as? Bool, true)
    XCTAssertEqual(c.pluginConfigJSON(for: "absent"), "{}")
  }

  /// A plugin's settings are flat values riding one environment variable, so
  /// a table under them is rejected: the snippets plugin's snippets live in
  /// the file its `file` setting names, never in `[plugins.snippets.snippets]`.
  func testPluginSettingsAreFlatSoSnippetsLiveInTheirFile() {
    let inline = ConfigLoader.parse(
      """
      [plugins.snippets.snippets]
      sig = "Best regards"
      """)
    XCTAssertEqual(
      inline.loadingDiagnostics.map(\.message),
      ["plugins.snippets.snippets must be a string, number, boolean, or array of strings"])
    XCTAssertNil(inline.plugins.settings["snippets"]?["snippets"])
    let file = ConfigLoader.parse(
      """
      [plugins.snippets]
      file = "~/.config/flash/snippets.toml"
      """)
    XCTAssertEqual(file.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(
      file.plugins.settings["snippets"]?["file"], .string("~/.config/flash/snippets.toml"))
  }

  func testInvalidPluginReferenceReportsDiagnostic() {
    let c = ConfigLoader.parse(
      """
      [plugins]
      third_party = ["github:user", "https://example.com/plugin"]
      """)

    XCTAssertTrue(c.plugins.thirdParty.isEmpty)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("plugins.third_party entries must be")
      })
  }

  func testParsesInspectorEnabledHostPort() {
    let cfg = ConfigLoader.parse(
      """
      [debug]
      http_inspector_enabled = true
      http_inspector_host = "127.0.0.1"
      http_inspector_port = 4343
      """)
    XCTAssertTrue(cfg.debug.httpInspectorEnabled)
    XCTAssertEqual(cfg.debug.httpInspectorHost, "127.0.0.1")
    XCTAssertEqual(cfg.debug.httpInspectorPort, 4343)
    XCTAssertTrue(cfg.loadingDiagnostics.isEmpty)
  }

  func testRejectsNonLoopbackInspectorHost() {
    let cfg = ConfigLoader.parse(
      """
      [debug]
      http_inspector_host = "example.com"
      """)
    XCTAssertEqual(cfg.debug.httpInspectorHost, "localhost")
    XCTAssertTrue(
      cfg.loadingDiagnostics.contains { $0.message.contains("http_inspector_host") })
  }

  func testRejectsOutOfRangeInspectorPort() {
    let cfg = ConfigLoader.parse(
      """
      [debug]
      http_inspector_port = 70000
      """)
    XCTAssertEqual(cfg.debug.httpInspectorPort, 4242)
    XCTAssertTrue(
      cfg.loadingDiagnostics.contains { $0.message.contains("http_inspector_port") })
  }

  func testParsesMultilineStringArrayComments() {
    let c = ConfigLoader.parse(
      """
      [hints]
      magic_modifiers = [
        "cmd",
        "alt", # keep option-click support
      ]
      """)

    XCTAssertEqual(c.hints.magicModifiers, ["cmd", "alt"])
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testInvalidFlashlightIgnoredAppsReportDiagnostic() {
    let c = ConfigLoader.parse(
      """
      [flashlight]
      ignored_apps = "Flash"
      """)

    XCTAssertTrue(c.flashlight.ignoredApps.isEmpty)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message == "flashlight.ignored_apps must be an array of strings"
      })
  }

  func testParsesEmptyMagicModifiersArray() {
    let c = ConfigLoader.parse(
      """
      [hints]
      magic_modifiers = []
      """)
    XCTAssertEqual(c.hints.magicModifiers, [])
  }

  func testShiftMagicModifierIsRemovedWhenResolvedKeysContainNonLetters() {
    let c = ConfigLoader.parse(
      """
      [hints]
      keys = "as;d"
      """)
    XCTAssertEqual(String(c.resolvedAlphabet.chars), "as;d")
    XCTAssertEqual(c.effectiveMagicModifiers, ["cmd", "ctrl", "alt"])
    XCTAssertEqual(c.warnings.count, 1)
    XCTAssertTrue(c.warnings[0].contains("removed \"shift\""))
    XCTAssertTrue(c.warnings[0].contains("as;d"))
  }

  func testShiftMagicModifierWarningIsNotDuplicatedByOverrides() {
    let base = ConfigLoader.parse(
      """
      [hints]
      keys = "as;d"
      """)
    var c = base
    c.prepareDerivedValues()
    XCTAssertEqual(c.effectiveMagicModifiers, ["cmd", "ctrl", "alt"])
    XCTAssertEqual(c.warnings.filter { $0.contains("removed \"shift\"") }.count, 1)
  }

  func testResolvedConfigJSONIncludesDefaultsAndOverrides() throws {
    let c = ConfigLoader.parse(
      """
      [hints]
      magic_modifiers = ["shift"]
      [mode.all.mappings]
      "alt+shift+c" = ["sh", "~/.dotfiles/scripts/toggle-colors"]
      [debug]
      log_level = "debug"
      """)
    let json = c.resolvedConfigJSON
    XCTAssertFalse(json.contains("\n"))
    let root = try XCTUnwrap(Self.parseJSONObject(json))
    let hints = try XCTUnwrap(root["hints"] as? [String: Any])
    let overlay = try XCTUnwrap(root["overlay"] as? [String: Any])
    let debug = try XCTUnwrap(root["debug"] as? [String: Any])
    let flashlight = try XCTUnwrap(root["flashlight"] as? [String: Any])
    let mode = try XCTUnwrap(root["mode"] as? [String: Any])
    let plugins = try XCTUnwrap(root["plugins"] as? [String: Any])
    let statusBar = try XCTUnwrap(root["statusbar"] as? [String: Any])
    let allMappings = try XCTUnwrap(mode["all"] as? [[String: Any]])
    XCTAssertEqual(hints["keys"] as? String, "<qwerty_homerow+qwerty_toprow>")
    XCTAssertEqual(hints["min_length"] as? Int, 1)
    XCTAssertEqual(hints["magic_modifiers"] as? [String], ["shift"])
    XCTAssertEqual(overlay["font_size"] as? Double, 12)
    XCTAssertEqual(debug["log_level"] as? String, "debug")
    XCTAssertTrue(debug.keys.contains("http_inspector_enabled"))
    XCTAssertTrue(debug.keys.contains("http_inspector_host"))
    XCTAssertTrue(debug.keys.contains("http_inspector_port"))
    XCTAssertEqual(flashlight["suggestion_count"] as? Int, 10)
    XCTAssertEqual(flashlight["precedence_alive_bonus"] as? Int, 10)
    XCTAssertNotNil(mode["normal"] as? [[String: Any]])
    XCTAssertNotNil(mode["hold"] as? [[String: Any]])
    let customMapping = allMappings.first {
      ($0["command"] as? [String]) == ["sh", "~/.dotfiles/scripts/toggle-colors"]
    }
    XCTAssertNotNil(customMapping)
    XCTAssertEqual(customMapping?["repeat"] as? Bool, false)
    XCTAssertEqual(flashlight["ignored_apps"] as? [String], [])
    XCTAssertNil(root["open"])
    XCTAssertTrue(plugins["enabled"] is NSNull)
    XCTAssertEqual(plugins["third_party"] as? [String], [])
    XCTAssertEqual(
      statusBar["template"] as? String,
      "#[align=left]#[pill]#{flash.mode}#[nopill]#[align=right]#[fg=#EBCB8B]#{flash.date}")
  }

  func testResolvedConfigJSONCommandsAreArgv() throws {
    let c = ConfigLoader.parse(
      """
      [mode.all.mappings]
      "alt+j" = ["flash", "window", "move", "--position=bottomhalf"]
      "alt+n" = ["flash", "window", "move", "--screen=+1"]
      "alt+z" = ["flash", "window", "move", "--x=10.6925%", "--y=10.6925%", "--width=78.615%", "--height=78.615%"]
      "o" = ["flash", "app", "open", "--name=My App"]
      "alt+h" = { command = ["flash", "window", "move", "--position=lefthalf"], repeat = true }
      """)
    let json = c.resolvedConfigJSON
    XCTAssertFalse(json.contains("\"flash window move"))
    XCTAssertFalse(json.contains("\"flash app open"))
    let root = try XCTUnwrap(Self.parseJSONObject(json))
    let mode = try XCTUnwrap(root["mode"] as? [String: Any])
    let all = try XCTUnwrap(mode["all"] as? [[String: Any]])
    let byKey = Dictionary(
      uniqueKeysWithValues: all.compactMap { row -> (String, [String: Any])? in
        guard let key = row["key"] as? String else { return nil }
        return (key, row)
      })
    XCTAssertEqual(
      byKey["alt+j"]?["command"] as? [String],
      ["flash", "window", "move", "--position=bottomhalf", "--screen=0"])
    XCTAssertEqual(
      byKey["alt+n"]?["command"] as? [String],
      ["flash", "window", "move", "--screen=1"])
    XCTAssertEqual(
      byKey["alt+z"]?["command"] as? [String],
      [
        "flash", "window", "move", "--x=10.6925%", "--y=10.6925%", "--width=78.615%",
        "--height=78.615%", "--screen=0",
      ])
    // A space inside one flag stays one element. Joining and splitting would not.
    XCTAssertEqual(
      byKey["o"]?["command"] as? [String],
      ["flash", "app", "open", "--name=My App"])
    XCTAssertEqual(
      byKey["alt+h"]?["command"] as? [String],
      ["flash", "window", "move", "--position=lefthalf", "--screen=0"])
    XCTAssertEqual(byKey["alt+h"]?["repeat"] as? Bool, true)
    let normal = try XCTUnwrap(mode["normal"] as? [[String: Any]])
    let mouse = normal.first { ($0["key"] as? String) == "f" }
    XCTAssertEqual(mouse?["command"] as? [String], ["flash", "mouse", "target"])
  }

  func testResolvedConfigJSONNeverIncludesPluginSettingValues() throws {
    let config = ConfigLoader.parse(
      """
      [plugins.answers]
      target_currencies = ["USD"]
      api_token = "top-secret"
      """)

    XCTAssertFalse(config.resolvedConfigJSON.contains("top-secret"))
    let root = try XCTUnwrap(Self.parseJSONObject(config.resolvedConfigJSON))
    let plugins = try XCTUnwrap(root["plugins"] as? [String: Any])
    XCTAssertEqual(plugins["configured"] as? [String], ["answers"])
    XCTAssertNil(plugins["settings"])
  }

  func testResolvedHintsKeysJSONIncludesDefaultAndResolvedAlphabet() throws {
    let c = ConfigLoader.parse(
      """
      [hints]
      keys = "<colemak_homerow>"
      """)
    let json = c.resolvedHintsKeysJSON
    XCTAssertFalse(json.contains("\n"))
    let root = try XCTUnwrap(Self.parseJSONObject(json))
    XCTAssertEqual(root["default"] as? String, "<qwerty_homerow+qwerty_toprow>")
    XCTAssertEqual(root["raw"] as? String, "<colemak_homerow>")
    XCTAssertEqual(root["layout"] as? String, "colemak")
    XCTAssertEqual(root["chars"] as? String, "tnseridhao")
    XCTAssertEqual(root["left_hand"] as? String, "abcdfgpqrstvwxz")
  }

  func testParsesInvalidLayoutKeysIntoPreparedFallback() {
    // An unresolvable selector is rejected at load with a located
    // diagnostic; the default alphabet stays (previously the bad value was
    // stored and Alphabet.resolve silently fell back).
    let c = ConfigLoader.parse("[hints]\nkeys = \"<colemak_homerow+qwerty_toprow>\"")
    XCTAssertEqual(c.hints.keys, Config().hints.keys)
    XCTAssertEqual(c.resolvedAlphabet.layoutName, "qwerty")
    XCTAssertNil(c.resolvedAlphabet.warning)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("hints.keys must be a layout selector")
      })
  }

  func testParsesValidLayoutCombinationIntoPreparedAlphabet() {
    let c = ConfigLoader.parse(
      """
      [hints]
      keys = "<dvorak_homerow_lefthand+dvorak_toprow_righthand>"
      """)
    XCTAssertEqual(c.resolvedAlphabet.layoutName, "dvorak")
    XCTAssertEqual(String(c.resolvedAlphabet.chars), "ueoiagcrfl")
    XCTAssertNil(c.resolvedAlphabet.warning)
  }

  func testParsesLiteralKeys() {
    let c = ConfigLoader.parse("[hints]\nkeys = \"asdfghjkl\"")
    XCTAssertEqual(c.hints.keys, "asdfghjkl")
    XCTAssertEqual(String(c.resolvedAlphabet.chars), "asdfghjkl")
    XCTAssertNil(c.resolvedAlphabet.layoutName)
    XCTAssertEqual(c.resolvedAlphabet.keyScores["a"], 9)
    XCTAssertEqual(c.resolvedAlphabet.keyScores["l"], 1)
  }

  func testLayoutIsInferredFromPresetKeys() {
    let c = ConfigLoader.parse("[hints]\nkeys = \"<colemak_homerow>\"")
    XCTAssertEqual(c.resolvedAlphabet.layoutName, "colemak")
  }

  func testResolvedAlphabetIsPreparedAndOnlyRefreshedExplicitly() {
    var c = ConfigLoader.parse("[hints]\nkeys = \"zsaq\"")
    XCTAssertEqual(String(c.resolvedAlphabet.chars), "zsaq")
    c.hints.keys = "<colemak_homerow>"
    XCTAssertEqual(
      String(c.resolvedAlphabet.chars),
      "zsaq",
      "direct mutation should not recompute hot-path derived data")
    c.prepareDerivedValues()
    XCTAssertEqual(c.resolvedAlphabet.layoutName, "colemak")
    XCTAssertEqual(String(c.resolvedAlphabet.chars), "tnseridhao")
  }

  func testLayoutKeyIsNotAVisibleConfigProperty() {
    let c = ConfigLoader.parse(
      """
      [hints]
      keys = "<colemak_homerow>"
      layout = "<qwerty>"
      """)
    XCTAssertEqual(c.resolvedAlphabet.layoutName, "colemak")
  }

  func testIgnoresComments() {
    let toml = """
      # a comment
      [hints]
      # another
      keys = "<dvorak>"  # inline
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertEqual(c.hints.keys, "<dvorak>")
  }

  // MARK: Environment overrides

  func testEnvOverridesEveryField() {
    let env = [
      "FLASH_HINTS_KEYS": "qwer",
      "FLASH_HINTS_MIN_LENGTH": "2",
      "FLASH_HINTS_MAGIC_MODIFIERS": "[\"ctrl\", \"alt\"]",
      "FLASH_FLASHLIGHT_IGNORED_APPS": "[\"Flash\", \"com.flash.app\"]",
      "FLASH_OVERLAY_FONT_SIZE": "18",
      "FLASH_OVERLAY_HINT_FG": "#DDEEFF",
      "FLASH_OVERLAY_HINT_BG_TOP": "#AABBCC",
      "FLASH_OVERLAY_HINT_BG_BOTTOM": "#998877",
      "FLASH_OVERLAY_HINT_BORDER": "#665544",
      "FLASH_FLASHLIGHT_SUGGESTION_COUNT": "13",
      "FLASH_DEBUG_SHOW_HINTS_BOUNDS": "true",
      "FLASH_DEBUG_HINTS_BOUNDS_BG": "#11111111",
      "FLASH_DEBUG_HINTS_BOUNDS_FG": "#22222222",
      "FLASH_DEBUG_LOG_LEVEL": "fatal",
    ]
    let c = ConfigLoader.parse("", environment: env)
    XCTAssertEqual(c.hints.keys, "qwer")
    XCTAssertEqual(String(c.resolvedAlphabet.chars), "qwer")
    XCTAssertEqual(c.hints.minLength, 2)
    XCTAssertEqual(c.hints.magicModifiers, ["ctrl", "alt"])
    XCTAssertEqual(c.flashlight.ignoredApps, ["Flash", "com.flash.app"])
    XCTAssertEqual(c.overlay.fontSize, 18)
    XCTAssertEqual(c.overlay.hintFG, "#DDEEFF")
    XCTAssertEqual(c.overlay.hintBGTop, "#AABBCC")
    XCTAssertEqual(c.overlay.hintBGBottom, "#998877")
    XCTAssertEqual(c.overlay.hintBorder, "#665544")
    XCTAssertEqual(c.flashlight.suggestionCount, 13)
    XCTAssertTrue(c.debug.showHintsBounds)
    XCTAssertEqual(c.debug.hintsBoundsBG, "#11111111")
    XCTAssertEqual(c.debug.hintsBoundsFG, "#22222222")
    XCTAssertEqual(c.debug.logLevel, .fatal)
  }

  func testInvalidMappingValueProducesWarning() {
    let toml = """
      [mode.all.mappings]
      "cmd+ctrl+b" = "https://example.com"
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertEqual(c.warnings.count, 1)
    XCTAssertTrue(c.warnings[0].contains("cmd+ctrl+b"))
    XCTAssertTrue(c.warnings[0].contains("mapping"))
  }

  func testParsesModeCommandArrayMapping() {
    let toml = """
      [mode.all.mappings]
      "alt+shift+c" = ["sh", "~/.dotfiles/scripts/toggle-colors"]
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertTrue(c.warnings.isEmpty)
    XCTAssertEqual(c.mode.all.count, Config.default.mode.all.count + 1)
    let mapping = c.mode.all.first { $0.key == "alt+shift+c" }
    XCTAssertNotNil(mapping)
    XCTAssertEqual(
      mapping?.action, .shellCommand(["sh", "~/.dotfiles/scripts/toggle-colors"]))
    XCTAssertFalse(c.mode.containsAdvancedModeMapping)
  }

  func testRelativeCommandArrayPathsResolveFromConfigLocation() {
    let sourceURL = URL(fileURLWithPath: "/tmp/dotfiles/.config/flash/flash.toml")
    let toml = """
      [mode.normal.mappings]
      "<leader>c" = ["../../scripts/toggle_caffeinate.sh"]
      [mode.normal]
      leader = "<space>"
      """
    let c = ConfigLoader.parse(toml, sourceURL: sourceURL)
    let mapping = c.mode.normal.first { $0.key == key("<space>c") }
    XCTAssertEqual(
      mapping?.action,
      .shellCommand(["/tmp/dotfiles/scripts/toggle_caffeinate.sh"]))
  }

  func testFlashExecutablePathMappingsResolveInProcess() {
    let sourceURL = URL(fileURLWithPath: "/tmp/flash/config/flash.toml")
    let toml = """
      [mode.normal.mappings]
      "]t" = ["../../bin/flash", "tab", "next"]
      "r" = ["~/.local/bin/flash", "app", "reload", "--force"]
      "o" = ["/Applications/Flash.app/Contents/MacOS/flash", "app", "open", "--name=/Applications/Safari.app"]
      """
    let c = ConfigLoader.parse(toml, sourceURL: sourceURL)
    XCTAssertEqual(c.mode.normal.first(where: { $0.key == key("]t") })?.action.command, .tabNext)
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == "r" })?.action.command,
      .reload(force: true))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == "o" })?.action.command,
      .openApp(name: "/Applications/Safari.app"))
  }

  func testRejectsEmptyModeCommandArrayMapping() {
    let toml = """
      [mode.all.mappings]
      "cmd+ctrl+b" = []
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertEqual(c.warnings.count, 1)
    XCTAssertTrue(c.warnings[0].contains("cmd+ctrl+b"))
    XCTAssertTrue(c.warnings[0].contains("non-empty string array"))
  }

  func testRejectsStringMappingValueAndProducesArrayDiagnostic() {
    // Strings — quoted or bare — are NOT a valid mapping value. The array
    // form is the only accepted shape (`["flash", "<topic>", "<action>", "--k=v"...]` for
    // in-process commands or `[<argv>...]` for external commands). The
    // diagnostic must teach the user the array form so a port from the
    // pre-removal `flash://` syntax surfaces a clear error.
    let stringForm = ConfigLoader.parse(
      """
      [mode.all.mappings]
      "cmd+ctrl+space" = "flash://emojis"
      """)
    XCTAssertEqual(stringForm.warnings.count, 1)
    XCTAssertTrue(stringForm.warnings[0].contains("cmd+ctrl+space"))
    XCTAssertTrue(stringForm.warnings[0].contains("non-empty string array"))
    XCTAssertEqual(stringForm.mode.all.count, Config.default.mode.all.count)

    let bareVerb = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "j" = "scroll down"
      """)
    XCTAssertEqual(bareVerb.warnings.count, 1)
    XCTAssertTrue(bareVerb.warnings[0].contains("\"j\""))
    // The rejected value leaves the default `j` in place.
    XCTAssertEqual(
      bareVerb.mode.normal.first(where: { $0.key == "j" })?.action.command, .move(.down))
  }

  func testFalseRemovesADefaultMapping() {
    let c = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "t" = false
      """)
    XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")
    XCTAssertNil(c.mode.normal.first(where: { $0.key == "t" }))
    XCTAssertNil(c.mode.compiledNormal.mapping(for: "t"))
    XCTAssertEqual(c.mode.unmapped[.normal], ["t"])
    // Only that key goes: the rest of the defaults stay.
    XCTAssertNotNil(c.mode.compiledNormal.mapping(for: key("[t")))
    XCTAssertEqual(c.mode.compiledNormal.mapping(for: "u")?.action.command, .undo)
  }

  func testLaterLayerRemovesAndAnotherLayerReaddsAMapping() {
    let bundled = ConfigLoader.Layer(
      text: """
        [mode.normal.mappings]
        "t" = ["flash", "tab", "new"]
        """,
      diagnosticLabel: "config.default.toml")
    let user = ConfigLoader.Layer(
      text: """
        [mode.normal.mappings]
        "t" = false
        """)
    let removed = ConfigLoader.parseLayers([bundled, user])
    XCTAssertNil(removed.mode.compiledNormal.mapping(for: "t"))
    XCTAssertEqual(removed.mode.unmapped[.normal], ["t"])

    let override = ConfigLoader.Layer(
      text: """
        [mode.normal.mappings]
        "t" = ["flash", "tab", "close"]
        """,
      diagnosticLabel: "FLASH_TEST")
    let readded = ConfigLoader.parseLayers([bundled, user, override])
    XCTAssertEqual(readded.mode.compiledNormal.mapping(for: "t")?.action.command, .tabClose)
    XCTAssertEqual(readded.mode.unmapped[.normal] ?? [], [])
    XCTAssertTrue(readded.loadingDiagnostics.isEmpty)
  }

  func testRemovalIsScopedToItsTableAndResolvesTheLeader() {
    let c = ConfigLoader.parse(
      """
      [mode.normal]
      leader = ","
      [mode.normal.mappings]
      ",x" = ["flash", "app", "undo"]
      "<leader>x" = false
      [mode.terminal.mappings]
      "cmd+q" = false
      """)
    XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")
    XCTAssertNil(c.mode.compiledNormal.mapping(for: key(",x")))
    XCTAssertNil(c.mode.terminal.first(where: { $0.key == key("cmd+q") }))
    XCTAssertNotNil(c.mode.terminal.first(where: { $0.key == key("cmd+w") }))
  }

  /// `s` is the built-in jump. Removing it drops the jump. Right-click is
  /// `cf`, so a `<leader>s` removal does not touch `s`.
  func testRemovingTheBuiltinBigramDropsIt() {
    let removed = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "s" = false
      """)
    XCTAssertTrue(
      removed.loadingDiagnostics.isEmpty, "\(removed.loadingDiagnostics.map(\.message))")
    XCTAssertNil(removed.mode.normal.first { $0.key == "s" })
    XCTAssertNil(removed.mode.compiledNormal.mapping(for: "s"))
    XCTAssertNotNil(removed.mode.compiledNormal.mapping(for: key("cf")))
    XCTAssertNotNil(removed.mode.compiledNormal.mapping(for: key("cs")))

    let leaderOnly = ConfigLoader.parse(
      """
      [mode.normal]
      leader = ","
      [mode.normal.mappings]
      "<leader>s" = false
      """)
    XCTAssertEqual(
      leaderOnly.mode.compiledNormal.mapping(for: "s")?.action.command,
      .mouseText(.click(.leftClick, modifiers: [])))
  }

  func testMappingOriginNamesTheUserFileAndKeepsBundledDefaults() {
    let bundled = ConfigLoader.Layer(
      text: """
        [mode.normal.mappings]
        "s" = ["flash", "mouse", "text"]
        """,
      sourceURL: URL(fileURLWithPath: "/tmp/Flash.app/Contents/Resources/config.default.toml"),
      diagnosticLabel: "config.default.toml")
    let user = ConfigLoader.Layer(
      text: """
        [mode.normal.mappings]
        "q" = ["flash", "tab", "close"]
        [mode.apps."com.apple.Safari".normal.mappings]
        "f" = ["flash", "mouse", "target", "--search"]
        """,
      sourceURL: URL(fileURLWithPath: "/Users/example/.config/flash/flash.toml"))
    let config = ConfigLoader.parseLayers([bundled, user])
    XCTAssertEqual(config.mode.normal.first { $0.key == "s" }?.origin, ModeMapping.defaultOrigin)
    XCTAssertEqual(config.mode.normal.first { $0.key == "q" }?.origin, "config:flash.toml")
    XCTAssertEqual(
      config.mode.appMappings["com.apple.Safari"]?.normal.first { $0.key == "f" }?.origin,
      "config:flash.toml")
    XCTAssertEqual(config.mode.normal.first { $0.key == "f" }?.origin, ModeMapping.defaultOrigin)
  }

  func testTrueAndCommandFalseAreRejectedWithTheRemovalSpelling() {
    let bare = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "t" = true
      """)
    XCTAssertEqual(bare.warnings.count, 1)
    XCTAssertTrue(bare.warnings[0].contains("\"t\""), bare.warnings[0])
    XCTAssertTrue(bare.warnings[0].contains("false to remove it"), bare.warnings[0])
    XCTAssertNotNil(bare.mode.compiledNormal.mapping(for: "t"), "an invalid value removes nothing")

    let table = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "t" = { command = false }
      """)
    XCTAssertEqual(table.warnings.count, 1)
    XCTAssertTrue(table.warnings[0].contains("false to remove it"), table.warnings[0])
    XCTAssertNotNil(table.mode.compiledNormal.mapping(for: "t"))
  }

  func testQueryCommandsCannotBeMapped() {
    for query in ["resident status", "resident doctor", "config check"] {
      let words = query.split(separator: " ")
      let c = ConfigLoader.parse(
        """
        [mode.normal.mappings]
        "zq" = ["flash", "\(words[0])", "\(words[1])"]
        """)
      XCTAssertEqual(c.warnings.count, 1, query)
      XCTAssertTrue(c.warnings[0].contains("flash \(query)"), c.warnings[0])
      XCTAssertTrue(c.warnings[0].contains("the command line"), c.warnings[0])
      XCTAssertNil(c.mode.compiledNormal.mapping(for: key("zq")))
    }
  }

  func testParsesModeMappings() {
    let toml = """
      [mode.insert.mappings]
      "ctrl+alt+n" = [\"flash\", \"mode\", \"normal\"]
      [mode.normal.mappings]
      "j" = [\"flash\", \"scroll\", \"up\"]
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertEqual(c.mode.insert.count, 1)
    XCTAssertEqual(c.mode.insert[0].action.command, .normalMode)
    XCTAssertEqual(c.mode.normal.first(where: { $0.key == "j" })?.action.command, .scroll(.up))
    XCTAssertTrue(c.mode.containsNormalModeMapping)
    XCTAssertFalse(c.mode.containsAdvancedModeMapping)
  }

  func testParsesRepeatableModeMappingInlineTable() {
    let c = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "[a" = { command = ["flash", "app", "previous"], repeat = true }
      "zz" = { command = ["sh", "-c", "echo ok"] }
      """)

    let previous = c.mode.normal.first(where: { $0.key == key("[a") })
    XCTAssertEqual(previous?.action.command, .appPrev)
    XCTAssertEqual(previous?.repeatsOnFinalKey, true)
    let shell = c.mode.normal.first(where: { $0.key == key("zz") })
    XCTAssertEqual(shell?.action, .shellCommand(["sh", "-c", "echo ok"]))
    XCTAssertEqual(shell?.repeatsOnFinalKey, false)
    XCTAssertTrue(c.warnings.isEmpty)
  }

  func testRejectsInvalidRepeatableModeMappingMetadata() {
    let invalidRepeat = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "[a" = { command = ["flash", "app", "previous"], repeat = "yes" }
      """)
    XCTAssertTrue(invalidRepeat.warnings.contains { $0.contains(".repeat must be true or false") })

    let unknownOption = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "[a" = { command = ["flash", "app", "previous"], repeats = true }
      """)
    XCTAssertTrue(
      unknownOption.warnings.contains {
        $0.contains("unknown option 'repeats'")
          && $0.contains("command, commands, repeat and label")
      })
  }

  func testMouseGridMappingsRejectAZeroZoomBisectSearchAndRetiredAliases() {
    for argv in [
      "[\"flash\", \"mouse\", \"grid\", \"--zoom-to-depth=0\"]",
      "[\"flash\", \"mouse\", \"grid\", \"--bisect\"]",
      "[\"flash\", \"mouse\", \"grid\", \"--search\"]",
      "[\"flash\", \"mouse\", \"snipe\"]",
      "[\"flash\", \"mouse\", \"click\"]",
    ] {
      let config = ConfigLoader.parse("[mode.normal.mappings]\n\"zz\" = \(argv)")
      XCTAssertNil(config.mode.normal.first { $0.key == key("zz") }, argv)
      XCTAssertEqual(config.warnings.count, 1, argv)
    }
    let zoom = ConfigLoader.parse(
      "[mode.normal.mappings]\n\"zz\" = [\"flash\", \"mouse\", \"grid\", \"--zoom-to-depth=2\"]"
    )
    XCTAssertEqual(zoom.warnings, [])
    XCTAssertEqual(
      zoom.mode.normal.first { $0.key == key("zz") }?.action.command,
      .mouseGrid(.init(.click(.leftClick, modifiers: []), zoomToDepth: 2)))
  }

  func testRestorePointerParsesValidatesAndResolves() throws {
    XCTAssertFalse(Config().hints.restorePointer, "a click leaves the pointer on its target")
    let enabled = ConfigLoader.parse("[hints]\nrestore_pointer = true")
    XCTAssertEqual(enabled.warnings, [])
    XCTAssertTrue(enabled.hints.restorePointer)
    let hints = try XCTUnwrap(
      try Self.parseJSONObject(enabled.resolvedConfigJSON)?["hints"] as? [String: Any])
    XCTAssertEqual(hints["restore_pointer"] as? Bool, true)

    let invalid = ConfigLoader.parse("[hints]\nrestore_pointer = \"yes\"")
    XCTAssertFalse(invalid.hints.restorePointer)
    XCTAssertTrue(
      invalid.loadingDiagnostics.contains {
        $0.message.contains("hints.restore_pointer must be true or false")
      }, "\(invalid.loadingDiagnostics.map(\.message))")
  }

  func testHintsOCRFallbackAndRecognitionLevelParseAndValidate() throws {
    XCTAssertTrue(Config().hints.ocrFallback)
    XCTAssertEqual(Config().hints.ocrRecognitionLevel, .accurate)

    let parsed = ConfigLoader.parse(
      """
      [hints]
      ocr_fallback = false
      ocr_recognition_level = "fast"
      """)
    XCTAssertEqual(parsed.warnings, [])
    XCTAssertFalse(parsed.hints.ocrFallback)
    XCTAssertEqual(parsed.hints.ocrRecognitionLevel, .fast)
    let hints = try XCTUnwrap(
      try Self.parseJSONObject(parsed.resolvedConfigJSON)?["hints"] as? [String: Any])
    XCTAssertEqual(hints["ocr_fallback"] as? Bool, false)
    XCTAssertEqual(hints["ocr_recognition_level"] as? String, "fast")

    let invalid = ConfigLoader.parse(
      """
      [hints]
      ocr_fallback = "yes"
      ocr_recognition_level = "ultra"
      """)
    XCTAssertTrue(invalid.hints.ocrFallback)
    XCTAssertEqual(invalid.hints.ocrRecognitionLevel, .accurate)
    XCTAssertTrue(
      invalid.loadingDiagnostics.contains {
        $0.message.contains("hints.ocr_fallback must be true or false")
      }, "\(invalid.loadingDiagnostics.map(\.message))")
    XCTAssertTrue(
      invalid.loadingDiagnostics.contains {
        $0.message.contains("hints.ocr_recognition_level must be \"fast\" or \"accurate\"")
      }, "\(invalid.loadingDiagnostics.map(\.message))")
  }

  func testMouseGridKeysAndCursorFollowParseAndResolve() throws {
    let c = ConfigLoader.parse(
      """
      [hints]
      keys = "<dvorak>"
      mouse_grid_keys = ["ABC", "def"]
      mouse_grid_cursor_follow = true
      """)
    XCTAssertEqual(c.warnings, [])
    XCTAssertEqual(c.hints.mouseGridKeys, ["ABC", "def"], "the authored value is preserved")
    XCTAssertTrue(c.hints.mouseGridCursorFollow)
    XCTAssertEqual(c.resolvedMouseGridKeys.map { String($0) }, ["abc", "def"])
    let hints = try XCTUnwrap(
      try Self.parseJSONObject(c.resolvedConfigJSON)?["hints"] as? [String: Any])
    XCTAssertEqual(hints["mouse_grid_keys"] as? [String], ["abc", "def"])
    XCTAssertEqual(hints["mouse_grid_cursor_follow"] as? Bool, true)

    let derived = ConfigLoader.parse("[hints]\nkeys = \"<dvorak_homerow>\"")
    XCTAssertEqual(
      derived.resolvedMouseGridKeys.map { String($0) }, ["12345", "',.py", "aoeui", ";qjkx"])

    let typo = ConfigLoader.parse("[hints]\nmouse_grid_key = []")
    XCTAssertTrue(
      typo.warnings.contains { $0.contains("did you mean 'mouse_grid_keys'") }, "\(typo.warnings)")
  }

  func testRejectsOldOrMalformedVerboseMappingCommands() {
    for (value, message) in [
      ("{ action = [\"flash\", \"mouse\", \"grid\"] }", "unknown option 'action'"),
      ("{ repeat = true }", ".command must be a non-empty string array"),
      ("{ command = [] }", ".command must be a non-empty string array"),
      ("{ command = \"flash mouse grid\" }", ".command must be a non-empty string array"),
    ] {
      let config = ConfigLoader.parse("[mode.normal.mappings]\n\"zz\" = \(value)")
      XCTAssertNil(config.mode.normal.first { $0.key == key("zz") }, value)
      XCTAssertEqual(config.warnings.count, 1, value)
      XCTAssertTrue(config.warnings.first?.contains(message) == true, value)
    }
  }

  func testAdvancedModeMappingIsDetectedOnlyFromAllScope() {
    let inAll = ConfigLoader.parse(
      """
      [mode.all.mappings]
      "cmd+ctrl+n" = [\"flash\", \"mode\", \"normal\"]
      """)
    XCTAssertTrue(inAll.mode.containsAdvancedModeMapping)

    let inInsert = ConfigLoader.parse(
      """
      [mode.insert.mappings]
      "cmd+ctrl+n" = [\"flash\", \"mode\", \"normal\"]
      """)
    XCTAssertFalse(inInsert.mode.containsAdvancedModeMapping)

    let inNormalOnly = ConfigLoader.parse(
      """
      [mode.normal.mappings]
      "cmd+ctrl+n" = [\"flash\", \"mode\", \"normal\"]
      """)
    XCTAssertFalse(inNormalOnly.mode.containsAdvancedModeMapping)
  }

  func testModeTableExtendsDefaultMappingsAndOverridesSameKey() {
    let toml = """
      [mode.normal.mappings]
      "j" = [\"flash\", \"scroll\", \"up\"]
      "h" = [\"flash\", \"scroll\", \"right\"]
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertEqual(c.mode.normal.first(where: { $0.key == "j" })?.action.command, .scroll(.up))
    XCTAssertEqual(c.mode.normal.first(where: { $0.key == "h" })?.action.command, .scroll(.right))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == "u" })?.action.command, .undo)
    XCTAssertNil(c.mode.normal.first(where: { $0.key == "e" }))
    XCTAssertEqual(c.mode.normal.filter { $0.key == "j" }.count, 1)
    XCTAssertEqual(c.mode.normal.filter { $0.key == "h" }.count, 1)
  }

  func testNormalLeaderExpandsMappingsAfterParsingAllTables() {
    let toml = """
      [mode.normal.mappings]
      "<leader>c" = [\"flash\", \"app\", \"reload\"]
      "<leader><space>" = ["flash", "mode", "command", "--input=flashlight "]
      [mode.normal]
      leader = "<space>"
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertEqual(c.mode.normalLeader, "<space>")
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("<space>c") })?.action.command,
      .reload(force: false))
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("<space><space>") })?.action.command,
      .enterCommand(input: "flashlight ", restoreMode: false))
    XCTAssertNil(
      c.mode.normal.first(where: {
        $0.key == key("\\<space>")
          && $0.action.command == .enterCommand(input: "flashlight ", restoreMode: false)
      }))
    XCTAssertNil(c.mode.normal.first(where: { $0.key == "<leader>c" }))
    XCTAssertTrue(c.warnings.isEmpty)
  }

  func testNormalLeaderAcceptsBackslashFullname() {
    let toml = #"""
      [mode.normal.mappings]
      "<leader><space>" = ["flash", "mode", "command", "--input=flashlight "]
      [mode.normal]
      leader = "<backslash>"
      """#
    let c = ConfigLoader.parse(toml)
    XCTAssertEqual(c.mode.normalLeader, "<backslash>")
    XCTAssertEqual(
      c.mode.normal.first(where: { $0.key == key("\\<space>") })?.action.command,
      .enterCommand(input: "flashlight ", restoreMode: false))
    XCTAssertTrue(c.warnings.isEmpty)
  }

  func testLeaderMappingsRequireNormalScope() {
    let toml = """
      [mode.all.mappings]
      "<leader>c" = [\"flash\", \"app\", \"reload\"]
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertTrue(c.warnings.contains { $0.contains("uses <leader>") })
    XCTAssertNil(c.mode.normal.first(where: { $0.key == "<leader>c" }))
  }

  func testHyperMappingsParseVolumeKeysAndRejectLeader() {
    let toml = """
      [mode.normal]
      leader = "<space>"
      [mode.hyper.mappings]
      "-" = ["flash", "volume", "down"]
      "<plus>" = ["flash", "volume", "up"]
      "<leader>s" = ["flash", "resident", "quit"]
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertTrue(c.warnings.contains { $0.contains("uses <leader>") })
    // Entries extend the default function row and arrows; `-` replaces the
    // default volume-down binding.
    let keys = Set(c.mode.hyper.map(\.key))
    XCTAssertTrue(keys.isSuperset(of: ["+", "-"]))
    XCTAssertEqual(c.mode.hyper.filter { $0.key == "-" }.count, 1)
    // `volume` is a bundled plugin's command, bound word for word.
    XCTAssertEqual(
      c.mode.compiledHyper.mapping(for: "-")?.action.command,
      .pluginCommand(command: "volume", subcommand: "down", args: []))
    XCTAssertEqual(
      c.mode.compiledHyper.mapping(for: "+")?.action.command,
      .pluginCommand(command: "volume", subcommand: "up", args: []))
    XCTAssertNil(c.mode.hyper.first { $0.key.contains("<leader>") || $0.key.contains("space") })
    XCTAssertEqual(c.mode.resolvedHyperKey, "space")
  }

  func testHyperKeyFollowsTheLeaderAndCanBeRemapped() {
    let remapped = ConfigLoader.parse(
      """
      [mode.normal]
      leader = "<space>"
      hyper = "a"
      """)
    XCTAssertTrue(remapped.loadingDiagnostics.isEmpty, "\(remapped.loadingDiagnostics)")
    XCTAssertEqual(remapped.mode.hyperKey, "a")
    XCTAssertEqual(remapped.mode.resolvedHyperKey, "a")

    let chord = ConfigLoader.parse(
      """
      [mode.normal]
      hyper = "cmd+space"
      """)
    XCTAssertEqual(chord.mode.resolvedHyperKey, "cmd+space")
    XCTAssertTrue(chord.loadingDiagnostics.isEmpty, "\(chord.loadingDiagnostics)")

    let unset = ConfigLoader.parse(
      """
      [mode.normal]
      leader = false
      """)
    XCTAssertNil(unset.mode.normalLeader)
    XCTAssertNil(unset.mode.resolvedHyperKey)
    XCTAssertTrue(unset.loadingDiagnostics.isEmpty, "\(unset.loadingDiagnostics)")

    let concrete = ConfigLoader.parse(
      """
      [mode.normal]
      leader = false
      hyper = "<space>"
      """)
    XCTAssertNil(concrete.mode.normalLeader)
    XCTAssertEqual(concrete.mode.resolvedHyperKey, "space")
    XCTAssertTrue(concrete.loadingDiagnostics.isEmpty, "\(concrete.loadingDiagnostics)")

    let sequence = ConfigLoader.parse(
      """
      [mode.normal]
      hyper = "<leader>s"
      """)
    XCTAssertTrue(sequence.warnings.contains { $0.contains("mode.normal.hyper") })
    XCTAssertEqual(sequence.mode.hyperKey, "<leader>")

    let oldKey = ConfigLoader.parse(
      """
      [mode.hyper]
      key = "a"
      """)
    XCTAssertTrue(oldKey.warnings.contains { $0.contains("unknown key 'key'") })
    XCTAssertEqual(oldKey.mode.hyperKey, "<leader>")
  }

  func testOldModeMappingTablesAreRejected() {
    let toml = """
      [mode.normal]
      "j" = [\"flash\", \"scroll\", \"up\"]
      """
    let c = ConfigLoader.parse(toml)
    XCTAssertTrue(c.warnings.contains { $0.contains("[mode.normal.mappings]") })
    // The old table is ignored: `j` keeps its default.
    XCTAssertEqual(c.mode.normal.first(where: { $0.key == "j" })?.action.command, .move(.down))
  }

  func testEnvBeatsTOML() {
    // Simulate "TOML produced 2; env says 5".
    let env = ["FLASH_HINTS_MIN_LENGTH": "5"]
    let c = ConfigLoader.parse("", environment: env)
    XCTAssertEqual(c.hints.minLength, 5)
  }

  func testEnvVarOutsideFlashPrefixIsIgnored() {
    let env = [
      "HINTS_KEYS": "should-not-take",
      "FOO_BAR": "nope",
    ]
    let c = ConfigLoader.parse("", environment: env)
    XCTAssertEqual(c.hints.keys, Config.default.hints.keys)
  }

  // MARK: Config path resolution

  func testResolvePathFallsBackToEnv() {
    let env = ["FLASH_CONFIG": "/tmp/from-env.toml"]
    let url = ConfigLoader.resolvePath(environment: env)
    XCTAssertEqual(url.path, "/tmp/from-env.toml")
  }

  func testCandidatePathsHonourXDGHome() {
    // First candidate when XDG_CONFIG_HOME is set is XDG-rooted.
    let env = ["XDG_CONFIG_HOME": "/tmp/xdg"]
    let paths = ConfigLoader.candidatePaths(environment: env)
    XCTAssertEqual(paths.first?.path, "/tmp/xdg/flash/flash.toml")
  }

  func testCandidatePathsDefaultToCanonicalConfigOnly() {
    // No XDG -> only the home-rooted canonical path.
    let env: [String: String] = [:]
    let paths = ConfigLoader.candidatePaths(environment: env)
      .map { $0.path }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    XCTAssertEqual(
      paths,
      [
        "\(home)/.config/flash/flash.toml"
      ])
  }

  func testLoadingErrorAlertIncludesResolvedAlphabetWarning() {
    // Unresolvable selectors are now rejected by the loader itself, so the
    // alert carries the located hints.keys diagnostic (the in-resolver
    // fallback warning only survives for environment overrides).
    let c = ConfigLoader.parse("[hints]\nkeys = \"<colemak_toprow|colemak_homerow>\"")
    let message = c.loadingErrorAlertMessage
    XCTAssertNotNil(message)
    XCTAssertEqual(message?.components(separatedBy: "\n").first, "[Flash]")
    XCTAssertTrue(message?.contains("\nConfig error\n") == true)
    XCTAssertTrue(message?.contains("line 2, col 8") == true)
    XCTAssertTrue(message?.contains("hints.keys must be a layout selector") == true)
  }

  func testLoadingErrorAlertIncludesMappingWarnings() {
    let c = ConfigLoader.parse(
      """
      [mode.all.mappings]
      "cmd+ctrl+b" = "mouse target"
      """)
    let message = c.loadingErrorAlertMessage
    XCTAssertNotNil(message)
    XCTAssertEqual(message?.components(separatedBy: "\n").first, "[Flash]")
    XCTAssertTrue(message?.contains("line 2, col 16") == true)
    XCTAssertTrue(message?.contains("cmd+ctrl+b") == true)
  }

  func testLoadingErrorAlertIsNilForValidConfig() {
    let c = ConfigLoader.parse("[hints]\nkeys = \"<colemak_homerow+colemak_toprow>\"")
    XCTAssertNil(c.loadingErrorAlertMessage)
  }

  func testMalformedKnownConfigValueReportsLineAndColumn() {
    let c = ConfigLoader.parse("[hints]\nmin_length = \"big\"")
    XCTAssertEqual(c.warnings.count, 1)
    XCTAssertEqual(c.loadingDiagnostics.first?.location, ConfigLocation(line: 2, column: 14))
    XCTAssertTrue(
      c.loadingErrorAlertMessage?.contains("hints.min_length must be an integer") == true)
  }

  func testUnknownTopLevelSectionWarnsWithSuggestion() {
    let c = ConfigLoader.parse(
      """
      [hint]
      keys = "asdf"
      """)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("unknown config key 'hint'")
          && $0.message.contains("did you mean 'hints'")
      },
      "expected an unknown-section diagnostic with a suggestion, got: "
        + "\(c.loadingDiagnostics.map(\.message))")
  }

  func testUnknownKeyWithinSectionWarnsWithSuggestionAndLocation() {
    let c = ConfigLoader.parse(
      """
      [hints]
      mouse_grid_step = 3
      """)
    let diag = c.loadingDiagnostics.first {
      $0.message.contains("unknown config key 'hints.mouse_grid_step'")
    }
    XCTAssertNotNil(diag, "got: \(c.loadingDiagnostics.map(\.message))")
    XCTAssertTrue(diag?.message.contains("did you mean 'mouse_grid_steps'") == true)
    XCTAssertEqual(diag?.location?.line, 2)
  }

  func testUserDefinedPluginSettingsAreNotFlaggedAsUnknown() {
    // [plugins.<id>] tables carry user-defined keys; they must not trip the
    // unknown-key check.
    let c = ConfigLoader.parse(
      """
      [plugins.player]
      client_id = "abc"
      anything_goes = true
      """)
    XCTAssertFalse(
      c.loadingDiagnostics.contains { $0.message.contains("unknown config key") },
      "plugin settings should not be flagged: \(c.loadingDiagnostics.map(\.message))")
  }

  func testDefaultConfigHasNoUnknownKeyDiagnostics() {
    // The shipped default config must parse with zero unknown-key warnings —
    // a guard against the schema map drifting away from config.default.toml.
    let url = TestPaths.repoRoot
      .appendingPathComponent("config.default.toml")
    guard let text = try? String(contentsOf: url, encoding: .utf8) else {
      return XCTFail("could not read config.default.toml at \(url.path)")
    }
    let unknown = ConfigLoader.parse(text).loadingDiagnostics
      .filter { $0.message.contains("unknown config key") }
      .map(\.message)
    XCTAssertTrue(unknown.isEmpty, "default config produced unknown-key diagnostics: \(unknown)")
  }

  private func key(_ raw: String) -> String {
    NormalModeInterpreter.canonicalizeMappingKey(raw)!
  }

  private static func parseJSONObject(_ json: String) throws -> [String: Any]? {
    let data = Data(json.utf8)
    return try JSONSerialization.jsonObject(with: data) as? [String: Any]
  }

  /// Guard against defaults drift: `config.default.toml` is the canonical
  /// user-facing reference and every value it sets is documented as the
  /// built-in default, so parsing it must reproduce `Config()`'s defaults.
  /// This is the exact class of bug that let `debug.http_inspector_enabled`
  /// diverge (code `true`, reference `false`). When you add a scalar field,
  /// set it to its default in config.default.toml and it stays covered here.
  func testConfigDefaultTOMLMatchesBuiltinDefaults() {
    let url = TestPaths.repoRoot
      .appendingPathComponent("config.default.toml")
    guard let toml = try? String(contentsOf: url, encoding: .utf8) else {
      return XCTFail("config.default.toml not found at \(url.path)")
    }
    // `Config.default` (not `Config()`) so `prepareDerivedValues` has run on
    // both sides — it resolves `<leader>` placeholders in the built-in
    // mapping keys the same way parsing resolves them for the file's.
    let d = Config.default
    let c = ConfigLoader.parse(toml)

    XCTAssertEqual(c.app, d.app)
    XCTAssertEqual(c.keyboard, d.keyboard)
    XCTAssertEqual(c.dictation, d.dictation)
    XCTAssertEqual(c.hints, d.hints)
    XCTAssertEqual(c.overlay, d.overlay)
    XCTAssertEqual(c.plugins, d.plugins)
    XCTAssertEqual(c.flashlight, d.flashlight)
    XCTAssertEqual(c.debug, d.debug)
    XCTAssertEqual(c.telemetry, d.telemetry)
    XCTAssertEqual(c.popupStyle, d.popupStyle)
    XCTAssertEqual(c.popups, d.popups)
    XCTAssertEqual(c.invalidPopupNames, d.invalidPopupNames)
    XCTAssertEqual(c.widgets, d.widgets)
    XCTAssertEqual(c.monitors, d.monitors)
    XCTAssertEqual(c.startup, d.startup)
    var loadedMode = c.mode
    var builtinMode = d.mode
    loadedMode.all.sort { $0.key < $1.key }
    builtinMode.all.sort { $0.key < $1.key }
    loadedMode.normal.sort { $0.key < $1.key }
    builtinMode.normal.sort { $0.key < $1.key }
    loadedMode.hyper.sort { $0.key < $1.key }
    builtinMode.hyper.sort { $0.key < $1.key }
    loadedMode.hold.sort { $0.key < $1.key }
    builtinMode.hold.sort { $0.key < $1.key }
    loadedMode.text.sort { $0.key < $1.key }
    builtinMode.text.sort { $0.key < $1.key }
    loadedMode.visual.sort { $0.key < $1.key }
    builtinMode.visual.sort { $0.key < $1.key }
    loadedMode.recompileMappings()
    builtinMode.recompileMappings()
    XCTAssertEqual(loadedMode, builtinMode)
    // Compilation locations describe the defining file; compare authoring
    // values separately from those diagnostic coordinates.
    var loadedStatus = c.statusBar
    var builtinStatus = d.statusBar
    XCTAssertEqual(loadedStatus.template.template, builtinStatus.template.template)
    loadedStatus.template = .init(template: loadedStatus.template.template)
    builtinStatus.template = .init(template: builtinStatus.template.template)
    XCTAssertEqual(loadedStatus, builtinStatus)
  }

  /// Production `ConfigLoader.load` starts from Swift's parity-tested defaults
  /// and parses only the user's file + env overrides, preserving exact default
  /// parity and value-source provenance.
  func testProductionLoadOverlaysUserFileAndEnvOverSwiftDefaults() {
    let url = URL(fileURLWithPath: "/tmp/flash-prod-load.toml")
    let file = ConfigLoader.UserFile(
      url: url, contents: Data("[hints]\nmin_length = 3\n".utf8))
    let loaded = ConfigLoader.load(file, environment: ["FLASH_DEBUG_LOG_LEVEL": "debug"])
    XCTAssertEqual(loaded.loadingDiagnostics, [])
    XCTAssertEqual(loaded.hints.minLength, 3)
    XCTAssertEqual(loaded.debug.logLevel, .debug)
    XCTAssertEqual(loaded.app, Config.default.app)
    XCTAssertEqual(loaded.overlay, Config.default.overlay)
    XCTAssertEqual(loaded.monitors, Config.default.monitors)
    XCTAssertEqual(loaded.popups, Config.default.popups)
    XCTAssertEqual(
      loaded.valueSources["hints.min_length"],
      ConfigValueSource(layer: "config", detail: "flash-prod-load.toml"))
    XCTAssertEqual(
      loaded.valueSources["debug.log_level"],
      ConfigValueSource(layer: "env", detail: "FLASH_DEBUG_LOG_LEVEL"))
    XCTAssertNil(loaded.valueSources["hints.keys"])
  }

  private static func mappingsByKey(_ mappings: [ModeMapping]) -> [String: ModeMapping] {
    Dictionary(mappings.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
  }

  /// The embedded default config is parsed on every launch as the base
  /// layer; ANY diagnostic from it is a Flash bug, not user error.
  func testDefaultConfigParsesWithZeroDiagnostics() {
    let url = TestPaths.repoRoot
      .appendingPathComponent("config.default.toml")
    guard let toml = try? String(contentsOf: url, encoding: .utf8) else {
      return XCTFail("config.default.toml not found at \(url.path)")
    }
    let diagnostics = ConfigLoader.parse(toml).loadingDiagnostics.map(\.logMessage)
    XCTAssertTrue(diagnostics.isEmpty, "default config produced diagnostics: \(diagnostics)")
  }

  func testWrongTypedSectionDiagnosesInsteadOfSilentlyVanishing() {
    // `hints = 5`: the section name is known, so warnUnknownConfigKeys can't
    // catch it — the section gate must.
    let c = ConfigLoader.parse(
      """
      hints = 5
      [mode]
      normal = "x"
      """)
    XCTAssertTrue(
      c.loadingDiagnostics.contains { $0.message.contains("[hints] must be a table") },
      "\(c.loadingDiagnostics.map(\.message))")
    XCTAssertTrue(
      c.loadingDiagnostics.contains { $0.message.contains("[mode.normal] must be a table") })
  }

  func testMalformedEnabledDoesNotDropThirdParty() {
    let sha = String(repeating: "a", count: 40)
    let c = ConfigLoader.parse(
      """
      [plugins]
      enabled = 5
      third_party = ["github:user/project@\(sha)"]
      """)
    XCTAssertTrue(
      c.loadingDiagnostics.contains { $0.message.contains("plugins.enabled") })
    // The malformed sibling must not abort the section.
    XCTAssertEqual(c.plugins.thirdParty.count, 1)
  }

  func testPluginsEnabledRejectsGroupsAndRetiredDisabled() {
    let grouped = ConfigLoader.parse(
      """
      [plugins]
      enabled = ["@recommended", "defaults"]
      """)
    XCTAssertTrue(
      grouped.loadingDiagnostics.contains {
        $0.message.contains("plugin groups are not supported")
      },
      "\(grouped.loadingDiagnostics.map(\.message))")

    let legacy = ConfigLoader.parse(
      """
      [plugins]
      disabled = ["feed"]
      """)
    XCTAssertTrue(
      legacy.loadingDiagnostics.contains { $0.message.contains("plugins.disabled") },
      "\(legacy.loadingDiagnostics.map(\.message))")
  }

  func testPrecedenceValuesAreBounded() {
    let c = ConfigLoader.parse(
      """
      [flashlight]
      precedence_alive_bonus = 999999999
      [flashlight.precedence]
      tmux = 9223372036854775807
      ok = -500
      """)
    // Unbounded values used to overflow-trap in the ranking sum.
    XCTAssertEqual(c.flashlight.precedenceAliveBonus, Config().flashlight.precedenceAliveBonus)
    XCTAssertNil(c.flashlight.precedence["tmux"])
    XCTAssertEqual(c.flashlight.precedence["ok"], -500)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("flashlight.precedence.tmux must be an integer between")
      })
  }

  func testMagicModifiersDiagnoseAndFilterUnknownTokens() {
    let c = ConfigLoader.parse(
      """
      [hints]
      magic_modifiers = ["cmd", "hyper"]
      """)
    XCTAssertEqual(c.hints.magicModifiers, ["cmd"])
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("hints.magic_modifiers: unknown modifier(s) hyper")
      })
  }

  func testLeaderRejectsMultiAtomStrings() {
    let c = ConfigLoader.parse(
      """
      [mode.normal]
      leader = "abc"
      """)
    XCTAssertEqual(c.mode.normalLeader, Config().mode.normalLeader)
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.contains("mode.normal.leader must be a single key")
      })
  }

  func testModeLabelsRejectOversizeAndWarnUnknownKeys() {
    let oversize = ConfigLoader.parse(
      """
      [mode]
      labels = { normal = "\(String(repeating: "N", count: 40))", insert = "I", command = "C" }
      """)
    XCTAssertEqual(oversize.mode.labels, Config().mode.labels)
    XCTAssertTrue(
      oversize.loadingDiagnostics.contains { $0.message.contains("mode.labels") })

    let unknown = ConfigLoader.parse(
      """
      [mode]
      labels = { normal = "N", insert = "I", command = "C", foo = "X" }
      """)
    XCTAssertEqual(unknown.mode.labels.normal, "N")
    XCTAssertTrue(
      unknown.loadingDiagnostics.contains { $0.message.contains("mode.labels: unknown key 'foo'") })
  }

  func testEmptyHexColorRejectedExceptWindowBorder() {
    let c = ConfigLoader.parse(
      """
      [overlay]
      hint_fg = ""
      window_border_color = ""
      """)
    // Empty is not a color — except where it explicitly means "default".
    XCTAssertEqual(c.overlay.hintFG, Config().overlay.hintFG)
    XCTAssertTrue(
      c.loadingDiagnostics.contains { $0.message.contains("overlay.hint_fg") })
    XCTAssertEqual(c.overlay.windowBorderColor, "")
    XCTAssertFalse(
      c.loadingDiagnostics.contains { $0.message.contains("window_border_color") })
  }

  func testAppDirectoriesRejectEmptyAndRoots() {
    let empty = ConfigLoader.parse(
      """
      [flashlight]
      app_directories = []
      """)
    XCTAssertEqual(empty.flashlight.appDirectories, Config().flashlight.appDirectories)
    XCTAssertTrue(
      empty.loadingDiagnostics.contains {
        $0.message.contains("flashlight.app_directories must not be empty")
      })

    let root = ConfigLoader.parse(
      """
      [flashlight]
      app_directories = ["/"]
      """)
    XCTAssertEqual(root.flashlight.appDirectories, Config().flashlight.appDirectories)
    XCTAssertTrue(
      root.loadingDiagnostics.contains {
        $0.message.contains("flashlight.app_directories must not include a filesystem root")
      })
  }

  func testIntKeysAcceptWholeDoubles() {
    let c = ConfigLoader.parse(
      """
      [statusbar]
      interval = 30.0
      """)
    XCTAssertEqual(c.statusBar.refreshIntervalSeconds, 30)
    XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")

    let fractional = ConfigLoader.parse(
      """
      [statusbar]
      interval = 2.5
      """)
    XCTAssertEqual(fractional.statusBar.refreshIntervalSeconds, 5)
    XCTAssertTrue(
      fractional.loadingDiagnostics.contains { $0.message.contains("statusbar.interval") })
  }

  /// A plugin's settings are `[plugins.<id>]`, beside `[plugins]`' own keys,
  /// as `[popup.<name>]` sits beside `[popup]`; `[plugin.<id>]` is unknown.
  func testPluginSettingsDiagnoseBadIdsAndNonTables() {
    let c = ConfigLoader.parse(
      """
      [plugins]
      foo = 5
      [plugins.BadId]
      x = 1
      [plugins.terminals]
      socket = "/tmp/x"
      """)
    XCTAssertTrue(
      c.loadingDiagnostics.contains { $0.message.contains("unknown config key 'plugins.foo'") },
      "\(c.loadingDiagnostics.map(\.message))")
    let singular = ConfigLoader.parse("[plugin.feed]\nurl = \"https://example.com/rss\"\n")
    XCTAssertNil(singular.plugins.settings["feed"])
    XCTAssertTrue(
      singular.loadingDiagnostics.contains { $0.message.contains("unknown config key 'plugin'") },
      "\(singular.loadingDiagnostics.map(\.message))")
    let settings = ConfigLoader.parse(
      "[plugins]\nenabled = [\"feed\"]\n[plugins.feed]\nurl = \"https://example.com/rss\"\n")
    XCTAssertEqual(settings.loadingDiagnostics.map(\.message), [])
    XCTAssertNotNil(settings.plugins.settings["feed"]?["url"])
    XCTAssertNil(settings.plugins.settings["enabled"], "[plugins]' own keys are not plugins")
    XCTAssertTrue(
      c.loadingDiagnostics.contains { $0.message.contains("plugin ids must be lowercase") })
    XCTAssertNotNil(c.plugins.settings["terminals"]?["socket"])
  }

  func testClipboardHistorySizeLivesUnderPluginsClipboard() {
    let catalog = PluginSettingsCatalog.bundled()
    let configured = ConfigLoader.parseLayers(
      [ConfigLoader.Layer(text: "[plugins.clipboard]\nhistory_size = 42\n")],
      pluginSettings: catalog)
    XCTAssertEqual(configured.plugins.settings["clipboard"]?["history_size"], .int(42))
    XCTAssertTrue(configured.loadingDiagnostics.isEmpty, "\(configured.loadingDiagnostics)")

    let invalid = ConfigLoader.parseLayers(
      [ConfigLoader.Layer(text: "[plugins.clipboard]\nhistory_size = 0\n")],
      pluginSettings: catalog)
    XCTAssertTrue(
      invalid.loadingDiagnostics.contains {
        $0.message.contains("plugins.clipboard.history_size")
      },
      "\(invalid.loadingDiagnostics)")

    let retired = ConfigLoader.parse("[clipboard]\nhistory_size = 42\n")
    XCTAssertFalse(retired.loadingDiagnostics.isEmpty)
  }

  func testLayeredParseLaterLayerOverridesEarlier() {
    let base = ConfigLoader.Layer(
      text: """
        [hints]
        min_length = 2
        [statusbar]
        interval = 30
        template = "#{flash.mode}"
        """,
      diagnosticLabel: "config.default.toml")
    let user = ConfigLoader.Layer(
      text: """
        [statusbar]
        interval = 10
        """)
    let c = ConfigLoader.parseLayers([base, user])
    // Overridden by the later layer:
    XCTAssertEqual(c.statusBar.refreshIntervalSeconds, 10)
    // Inherited from the earlier layer where the later one is silent:
    XCTAssertEqual(c.hints.minLength, 2)
    XCTAssertEqual(c.statusBar.template.template, "#{flash.mode}")
    XCTAssertTrue(c.loadingDiagnostics.isEmpty)
  }

  func testLayeredParsePrefixesLabeledLayerDiagnostics() {
    let broken = ConfigLoader.Layer(
      text: """
        [statusbar]
        interval = -5
        """,
      diagnosticLabel: "config.default.toml")
    let user = ConfigLoader.Layer(
      text: """
        [hints]
        min_length = 0
        """)
    let c = ConfigLoader.parseLayers([broken, user])
    // The labeled (embedded default) layer's diagnostics name the file; the
    // primary layer's stay unprefixed, as before.
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        $0.message.hasPrefix("config.default.toml: ") && $0.message.contains("statusbar.interval")
      },
      "expected a labeled diagnostic, got: \(c.loadingDiagnostics.map(\.message))")
    XCTAssertTrue(
      c.loadingDiagnostics.contains {
        !$0.message.hasPrefix("config.default.toml: ") && $0.message.contains("hints.min_length")
      })
  }

  func testLayeredParseResolvesLeaderAcrossLayers() {
    // A <leader> mapping in a later layer resolves against a leader defined
    // in an earlier one (and vice versa: redefining the leader re-binds the
    // earlier layers' <leader> mappings).
    let base = ConfigLoader.Layer(
      text: """
        [mode.normal]
        leader = "\\\\"
        """,
      diagnosticLabel: "config.default.toml")
    let user = ConfigLoader.Layer(
      text: """
        [mode.normal.mappings]
        "<leader>x" = ["flash", "help", "show"]
        """)
    let c = ConfigLoader.parseLayers([base, user])
    XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")
    XCTAssertTrue(
      c.mode.normal.contains { $0.key.hasPrefix("\\") && $0.key.hasSuffix("x") },
      "expected a resolved <leader>x mapping, got keys: \(c.mode.normal.map(\.key))")
  }

  func testLayeredPopupSourcesResolveCommandsAgainstTheirDefiningFiles() {
    let base = ConfigLoader.Layer(
      text: """
        [popup.base]
        text = "#{flash.source.base}"
        [statusbar.sources.base]
        command = ["/bin/sh", "./details.sh"]
        working_directory = "./work"
        """,
      sourceURL: URL(fileURLWithPath: "/tmp/flash-defaults/config.default.toml"))
    let user = ConfigLoader.Layer(
      text: """
        [popup.user]
        text = "#{flash.source.user}"
        [statusbar.sources.user]
        command = ["/bin/sh", "./details.sh"]
        working_directory = "./work"
        """,
      sourceURL: URL(fileURLWithPath: "/tmp/user/flash.toml"))
    let c = ConfigLoader.parseLayers([base, user])

    XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")
    XCTAssertEqual(
      c.statusBar.sources["base"]?.command,
      ["/bin/sh", "./details.sh"])
    XCTAssertEqual(
      c.statusBar.sources["user"]?.command,
      ["/bin/sh", "./details.sh"])
    XCTAssertEqual(c.statusBar.sources["base"]?.workingDirectory, "/tmp/flash-defaults/work")
    XCTAssertEqual(c.statusBar.sources["user"]?.workingDirectory, "/tmp/user/work")
    XCTAssertEqual(c.popupSourceURLs["base"], base.sourceURL)
    XCTAssertEqual(c.popupSourceURLs["user"], user.sourceURL)
  }

  func testResolvedConfigSourcesNameTheLayerThatOverrodeTheDefault() throws {
    let bundled = ConfigLoader.Layer(
      text: """
        [debug]
        log_level = "info"
        show_hints_bounds = true
        [hints]
        min_length = 1
        [mode.normal.mappings]
        "j" = ["flash", "mouse", "target"]
        """,
      sourceURL: URL(fileURLWithPath: "/tmp/flash-defaults/config.default.toml"),
      diagnosticLabel: "config.default.toml")
    let user = ConfigLoader.Layer(
      text: """
        [debug]
        log_level = "debug"
        [hints]
        min_length = 1
        [popup.bonsai]
        command = ["bonsai", "hq"]
        size = "78.615%x78.615%"
        persistent = true
        [statusbar.sources.clock]
        command = ["date"]
        [mode.normal.mappings]
        "b" = ["flash", "mode", "terminal", "--name=bonsai"]
        """,
      sourceURL: URL(fileURLWithPath: "/Users/ab/.config/flash/flash.toml"),
      valueSource: ConfigValueSource(layer: "config", detail: "flash.toml"))
    let cli = ConfigLoader.Layer(
      text: """
        [hints]
        min_length = 3
        """,
      valueSource: ConfigValueSource(layer: "cli", detail: "--min-length"))
    let config = ConfigLoader.parseLayers(
      [bundled, user, cli], environment: ["FLASH_DEBUG_LOG_LEVEL": "warn"])
    XCTAssertTrue(config.diagnostics.isEmpty, "\(config.diagnostics.map(\.message))")

    let root = try XCTUnwrap(Self.parseJSONObject(config.resolvedConfigJSON))
    let debug = try XCTUnwrap(root["debug"] as? [String: Any])
    XCTAssertEqual(debug["log_level"] as? String, "warn")
    let hints = try XCTUnwrap(root["hints"] as? [String: Any])
    XCTAssertEqual(hints["min_length"] as? Int, 3)

    let sources = config.resolvedConfigSources()
    XCTAssertEqual(
      Self.sourceMark(sources, ["debug", "log_level"]),
      ["layer": "env", "where": "FLASH_DEBUG_LOG_LEVEL"])
    XCTAssertNil(Self.sourceMark(sources, ["debug", "show_hints_bounds"]))
    XCTAssertEqual(
      Self.sourceMark(sources, ["hints", "min_length"]), ["layer": "cli", "where": "--min-length"])
    XCTAssertEqual(
      Self.sourceMark(sources, ["popup", "popups", "bonsai"]),
      ["layer": "config", "where": "flash.toml"])
    XCTAssertEqual(
      Self.sourceMark(sources, ["statusbar", "sources", "clock"]),
      ["layer": "config", "where": "flash.toml"])
    XCTAssertEqual(
      Self.sourceMark(sources, ["mode", "normal", "b"]),
      ["layer": "config", "where": "flash.toml"])
    XCTAssertNil(Self.sourceMark(sources, ["mode", "normal", "j"]))
  }

  private static func sourceMark(_ sources: [String: Any], _ path: [String]) -> [String: String]? {
    var node = sources
    for key in path {
      guard let next = node[key] as? [String: Any] else { return nil }
      node = next
    }
    return node["$"] as? [String: String]
  }

  /// `[statusbar] link_schemes` names the schemes a `#[link]` may open beside
  /// `http`, `https` and `mailto`: exact lowercase scheme names, each once.
  /// Anything else is rejected whole, so a typo never widens the allowlist.
  func testStatusBarLinkSchemesAreExactLowercaseSchemeNames() {
    XCTAssertEqual(Config().statusBar.linkSchemes, [])
    let c = ConfigLoader.parse(
      """
      [statusbar]
      link_schemes = ["slack", "x-apple.systempreferences", "git+ssh"]
      """)
    XCTAssertEqual(c.statusBar.linkSchemes, ["slack", "x-apple.systempreferences", "git+ssh"])
    XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")
    for bad in [
      "\"slack\"", "[\"Slack\"]", "[\"\"]", "[\"sl ack\"]", "[\"slack:\"]",
      "[\"slack\", \"slack\"]",
      "[1]", "[\"1slack\"]",
    ] {
      let rejected = ConfigLoader.parse("[statusbar]\nlink_schemes = \(bad)\n")
      XCTAssertEqual(rejected.statusBar.linkSchemes, [], bad)
      XCTAssertTrue(
        rejected.loadingDiagnostics.contains {
          $0.message.contains(
            "statusbar.link_schemes must be an array of lowercase URL scheme names")
        }, "\(bad): \(rejected.loadingDiagnostics.map(\.message))")
    }
  }

  /// The monitors a received metric can fire: enabled value monitors with a
  /// `run` whose `value` reads `#{flash.otel…}`, nested forms included. A
  /// monitor without a run, a disabled one, one reading a plugin value and an
  /// event monitor are not among them.
  func testMonitorsRunOnReceivedMetricsAreTheEnabledValueMonitorsWithARun() {
    let c = ConfigLoader.parse(
      """
      [telemetry.receiver]
      enabled = true
      [monitors.spend]
      value = "#{e|+|f|2:#{flash.otel.total:claude_code.cost.usage},0}"
      warning = 10
      run = ["flash", "logs", "write", "--message=spend"]
      [monitors.latency]
      value = "#{flash.otel.p95:http.server.request.duration[service.name=api]}"
      warning = 0.5
      [monitors.hook]
      value = "#{flash.otel:build.duration}"
      run = ["flash", "logs", "write", "--message=build"]
      [monitors.off]
      enabled = false
      value = "#{flash.otel:build.duration}"
      run = ["flash", "logs", "write", "--message=off"]
      [monitors.disk_cleanup]
      value = "#{flash.sysinfo.disks_percent}"
      warning = 90
      run = ["flash", "logs", "write", "--message=disk"]
      [monitors.woke]
      event = "core:system.woke"
      run = ["flash", "logs", "write", "--message=woke"]
      """)
    XCTAssertTrue(c.loadingDiagnostics.isEmpty, "\(c.loadingDiagnostics.map(\.message))")
    XCTAssertEqual(c.monitorsRunOnReceivedMetrics(), ["hook", "spend"])
    XCTAssertEqual(Config.default.monitorsRunOnReceivedMetrics(), [])
  }
}

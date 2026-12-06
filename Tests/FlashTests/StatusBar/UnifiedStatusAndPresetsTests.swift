import FlashCore
import Foundation
import XCTest

@testable import flash

final class UnifiedStatusAndPresetsTests: XCTestCase {
  func testUnifiedPluginStatusNamespaceAndPluginsAggregatesResolveCleanly() {
    var config = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      template = "#{flash.sysinfo.cpu_label} · #{flash.calendar.next} · #{flash.plugins.loaded_count}/#{flash.plugins.error_count}"
      """)
    config.monitors = [:]
    XCTAssertEqual(config.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(
      config.statusSegmentsRead(),
      ["sysinfo": ["cpu_label"], "calendar": ["next"]])

    let context = FlashStatusBarContext(
      modeLabel: "NORMAL",
      now: Date(timeIntervalSince1970: 1_700_000_000),
      pluginStatuses: [
        PluginStatusBarInfo(
          id: "sysinfo", state: "running", hasError: false,
          statusSegments: ["cpu_label": .text("12%")]),
        PluginStatusBarInfo(
          id: "calendar", state: "running", hasError: false,
          statusSegments: ["next": .text("Standup in 5m")]),
        PluginStatusBarInfo(
          id: "broken", state: "failed", hasError: true, statusSegments: [:]),
      ])
    let native = FlashStatusBarTemplateEngine.formatContext(context)
    let evaluated = config.statusBar.template.program.evaluate(native)
    XCTAssertEqual(evaluated.text, "12% · Standup in 5m · 2/1")
  }

  func testRetiredFlashPluginPrefixIsRejectedWithDiagnostic() {
    let config = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      template = "#{flash.plugin.sysinfo.cpu_label} #{flash.plugin.error_count}"
      """)
    XCTAssertTrue(
      config.loadingDiagnostics.contains {
        $0.message.contains("uses retired flash.plugin.* syntax")
      },
      "\(config.loadingDiagnostics.map(\.message))")
  }

  func testStatusModuleExpanderHandlesUserPluginNestingCyclesEscapesAndDependencies() {
    var config = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      template = "#{module:user.header} · #{module:clock} · ##{module:literal}"

      [statusbar.modules]
      header = "#{module:clock} #{flash.sysinfo.cpu_label}"
      clock = "%H:%M"
      """)
    config.monitors = [:]
    XCTAssertEqual(config.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(
      config.statusBar.template.template,
      "%H:%M #{flash.sysinfo.cpu_label} · %H:%M · ##{module:literal}")
    XCTAssertEqual(config.statusSegmentsRead(), ["sysinfo": ["cpu_label"]])

    let cycleConfig = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      template = "#{module:user.a}"

      [statusbar.modules]
      a = "#{module:user.b}"
      b = "#{module:user.a}"
      """)
    XCTAssertTrue(
      cycleConfig.loadingDiagnostics.contains { $0.message.contains("status module cycle") },
      "\(cycleConfig.loadingDiagnostics.map(\.message))")

    let missingConfig = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      template = "#{module:sysinfo.missing}"
      """)
    XCTAssertTrue(
      missingConfig.loadingDiagnostics.contains {
        $0.message.contains("references undefined status module sysinfo.missing")
      },
      "\(missingConfig.loadingDiagnostics.map(\.message))")
  }

  func testPluginPresetMergerMergesDefaultsUnderUserOverrides() {
    let manifest = PluginManifest(
      id: "sysinfo",
      name: "Sysinfo",
      version: "1.0.0",
      description: "System telemetry",
      binary: "flash-plugin-sysinfo",
      status: ["cpu_label", "cpu_percent"],
      statusModules: ["cpu": "CPU #{flash.sysinfo.cpu_label}"],
      popups: [
        "overview": PluginPopupPreset(text: "#{module:sysinfo.cpu}"),
        "top": PluginPopupPreset(command: ["btop"], size: [100, 30], persistent: true),
      ],
      widgets: [
        "hud": PluginWidgetPreset(lines: ["#{module:sysinfo.cpu}"], anchor: "top_right", width: 24)
      ],
      monitors: [
        "cpu_hot": PluginMonitorPreset(
          value: "#{flash.sysinfo.cpu_percent}", message: "CPU hot", above: 90, interval: 10,
          notify: true)
      ])
    let presets = PluginPresetMerger.collect(from: [manifest])

    var userConfig = ConfigLoader.parse(
      """
      [statusbar]
      enabled = true
      template = "#{module:sysinfo.cpu}"

      [widgets."sysinfo.hud"]
      enabled = true

      [popup."sysinfo.overview"]
      text = "User override"
      """)
    userConfig.monitors = [:]
    let merged = PluginPresetMerger.merge(config: userConfig, presets: presets)
    XCTAssertEqual(merged.loadingDiagnostics.map(\.message), [])

    // User popup override wins; non-overridden plugin popup is added.
    if case .text(let overview)? = merged.popups["sysinfo.overview"] {
      XCTAssertEqual(overview.template, "User override")
    } else {
      XCTFail("expected user override popup")
    }
    if case .terminal(let top)? = merged.popups["sysinfo.top"] {
      XCTAssertEqual(top.command, ["btop"])
      XCTAssertEqual(top.lifecycle, .persistent)
    } else {
      XCTFail("expected plugin terminal popup preset")
    }

    // Plugin status module expanded in bar template and widget inherited preset template!
    XCTAssertEqual(merged.statusBar.template.template, "CPU #{flash.sysinfo.cpu_label}")
    XCTAssertEqual(merged.widgets["sysinfo.hud"]?.enabled, true)
    XCTAssertEqual(
      merged.widgets["sysinfo.hud"]?.template.template, "CPU #{flash.sysinfo.cpu_label}")
    XCTAssertEqual(merged.statusSegmentsRead(), ["sysinfo": ["cpu_label", "cpu_percent"]])

    // Plugin monitor preset registered cleanly.
    XCTAssertEqual(merged.monitors["sysinfo.cpu_hot"]?.warning, 90)
    XCTAssertEqual(merged.monitors["sysinfo.cpu_hot"]?.message, "CPU hot")
  }
}

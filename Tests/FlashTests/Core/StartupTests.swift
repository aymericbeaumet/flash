import AppKit
import FlashCore
import Foundation
import XCTest

@testable import flash

/// `[startup] run`: configuration parsing, retired `[macos]` rejection, and
/// plugin-command parsing for `flash startup run`. Execution and report
/// formatting live in the `startup` plugin (`Plugins/startup`).
final class StartupTests: XCTestCase {
  private static let root = TestPaths.repoRoot

  private static let caffeinate = URLCommand.pluginCommand(
    command: "caffeinate", subcommand: "on", args: ["--minutes=60"])

  // MARK: Configuration

  func testRunIsAListOfCommandsInOrder() {
    let config = ConfigLoader.parse(
      """
      [startup]
      run = [
        ["defaults", "write", "com.apple.dock", "autohide", "-bool", "true"],
        ["killall", "Dock"],
        ["flash", "caffeinate", "on", "--minutes=60"],
      ]
      timeout = 30
      """)
    XCTAssertEqual(config.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(
      config.startup.run,
      [
        .shellCommand(["defaults", "write", "com.apple.dock", "autohide", "-bool", "true"]),
        .shellCommand(["killall", "Dock"]),
        .flashCommand(Self.caffeinate),
      ])
    XCTAssertEqual(config.startup.timeoutSeconds, 30)
  }

  func testByDefaultNothingRunsAndEachCommandGetsAMonitorRunsTimeout() {
    XCTAssertEqual(Config().startup, Config.Startup(run: [], timeoutSeconds: 600))
    XCTAssertEqual(Config().startup.timeoutSeconds, MonitorRunDefaults.timeoutSeconds)
    let empty = ConfigLoader.parse("[startup]\nrun = []")
    XCTAssertEqual(empty.loadingDiagnostics.map(\.message), [])
    XCTAssertEqual(empty.startup.run, [])
  }

  func testOneMalformedCommandRejectsTheWholeList() {
    for value in [
      #"[["killall", "Dock"], []]"#, #"[["killall", 3]]"#, #""killall Dock""#,
      #"[["flash", "nope", "nope"]]"#, #"[["killall", "Dock"], "Finder"]"#, "false",
      #"[["flash", "tab"]]"#,
    ] {
      let config = ConfigLoader.parse("[startup]\nrun = \(value)")
      XCTAssertEqual(config.startup.run, [], value)
      let messages = config.loadingDiagnostics.map(\.message)
      XCTAssertEqual(messages.count, 1, "\(value): \(messages)")
      XCTAssertTrue(
        messages.allSatisfy { $0.hasPrefix("startup.run must be a list of commands") },
        "\(value): \(messages)")
      XCTAssertEqual(config.loadingDiagnostics.first?.location?.line, 2, value)
    }
  }

  func testALaterLayerReplacesTheWholeListAndAMalformedOneKeepsTheEarlier() {
    let base = ConfigLoader.Layer(text: #"[startup]\#nrun = [["killall", "Dock"], ["true"]]"#)
    let replaced = ConfigLoader.parseLayers([
      base, ConfigLoader.Layer(text: #"[startup]\#nrun = [["killall", "Finder"]]"#),
    ])
    XCTAssertEqual(replaced.startup.run, [.shellCommand(["killall", "Finder"])])
    let cleared = ConfigLoader.parseLayers([
      base, ConfigLoader.Layer(text: "[startup]\nrun = []"),
    ])
    XCTAssertEqual(cleared.startup.run, [])
    let malformed = ConfigLoader.parseLayers([
      base, ConfigLoader.Layer(text: #"[startup]\#nrun = [["killall", 1]]"#),
    ])
    XCTAssertEqual(
      malformed.startup.run, [.shellCommand(["killall", "Dock"]), .shellCommand(["true"])])
  }

  func testStartupRunCannotRunItself() {
    let config = ConfigLoader.parse(
      """
      [startup]
      run = [["killall", "Dock"], ["flash", "startup", "run"]]
      """)
    XCTAssertEqual(config.startup.run, [])
    XCTAssertEqual(
      config.loadingDiagnostics.map(\.message),
      ["startup.run cannot run startup run: it would start itself again"])
  }

  func testTheTimeoutIsWholeSecondsPerCommandInTheMonitorsRange() {
    for (value, expected) in [
      ("1", 1), ("86400", 86_400), ("45.0", 45), ("0", 600), ("86401", 600), ("2.5", 600),
      ("\"10\"", 600),
    ] {
      let config = ConfigLoader.parse("[startup]\ntimeout = \(value)")
      XCTAssertEqual(config.startup.timeoutSeconds, expected, value)
      XCTAssertEqual(
        config.loadingDiagnostics.map(\.message),
        expected == 600
          ? ["startup.timeout must be an integer between 1 and 86400 (seconds per command)"] : [],
        value)
    }
  }

  func testOnlyTheExecutableResolvesItsArgumentsStayOpaque() {
    let source = URL(fileURLWithPath: "/tmp/flash-startup-\(UUID().uuidString)/flash.toml")
    let config = ConfigLoader.parse(
      """
      [startup]
      run = [["bin/setup", "sub/dir", "~/x", "--path=a/b"], ["/usr/bin/true", "c/d"]]
      """, sourceURL: source)
    XCTAssertEqual(config.loadingDiagnostics.map(\.message), [])
    let resolved = source.deletingLastPathComponent().appendingPathComponent("bin/setup")
      .standardizedFileURL.path
    XCTAssertEqual(
      config.startup.run,
      [
        .shellCommand([resolved, "sub/dir", "~/x", "--path=a/b"]),
        .shellCommand(["/usr/bin/true", "c/d"]),
      ])
  }

  func testUnknownKeysAreReported() {
    let config = ConfigLoader.parse("[startup]\ncommands = []")
    XCTAssertEqual(
      config.loadingDiagnostics.map(\.message), ["unknown config key 'startup.commands'"])
  }

  func testTheInspectorSeesTheList() throws {
    let config = ConfigLoader.parse(#"[startup]\#nrun = [["killall", "Dock"]]\#ntimeout = 9"#)
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(config.resolvedConfigJSON.utf8)) as? [String: Any])
    let startup = try XCTUnwrap(json["startup"] as? [String: Any])
    XCTAssertEqual(startup["run"] as? [[String]], [["killall", "Dock"]])
    XCTAssertEqual(startup["timeout"] as? Int, 9)
  }

  // MARK: The retired [macos] section

  func testAMacOSSectionIsRejectedWhereItIsNamingStartupRun() throws {
    let file = URL(fileURLWithPath: "/tmp/flash-startup-check/flash.toml")
    let defaults = try String(
      contentsOf: Self.root.appendingPathComponent("config.default.toml"), encoding: .utf8)
    for (text, line) in [
      ("[app]\nmenu_bar_icon = true\n\n[macos.dock]\nautohide = true\n", 4),
      ("# keys\n[macos]\nrestart = \"auto\"\n", 2),
      ("[macos.defaults.NSGlobalDomain]\nQLPanelAnimationDuration = 0.0\n", 1),
    ] {
      let check = ConfigCheck.run(
        fileURL: file, text: text,
        defaultLayer: ConfigLoader.Layer(text: defaults, diagnosticLabel: "config.default.toml"),
        pluginSettings: nil)
      XCTAssertEqual(check.exitCode, 1, text)
      XCTAssertEqual(check.lines.count, 1, "\(text): \(check.lines)")
      let output = try XCTUnwrap(check.lines.first)
      XCTAssertTrue(output.hasPrefix("\(file.path):\(line):1: [macos] was removed; "), output)
      XCTAssertTrue(output.contains("[startup] run"), output)
      XCTAssertTrue(output.contains("defaults write"), output)
      XCTAssertFalse(output.contains("unknown config key"), output)
    }
    XCTAssertNil(URLEventHandler.parse(words: ["macos", "apply"]))
    XCTAssertNil(URLEventHandler.parse(words: ["macos", "diff"]))
    XCTAssertNil(URLEventHandler.parse(words: ["macos", "revert"]))
  }

  // MARK: The plugin command

  func testStartupRunParsesAsPluginCommand() {
    let expected = URLCommand.pluginCommand(command: "startup", subcommand: "run", args: [])
    XCTAssertEqual(
      parseMappingCommand(argv: ["flash", "startup", "run"]), .flashCommand(expected))
    XCTAssertEqual(expected.argv, ["flash", "startup", "run"])
    XCTAssertNil(URLEventHandler.parse(words: ["startup"]))
  }
}

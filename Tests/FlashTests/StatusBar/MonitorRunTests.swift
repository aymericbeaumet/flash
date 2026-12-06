import Foundation
import XCTest

@testable import flash

/// Configuration validation for `[monitors.<name>] run`, `timeout`, and
/// `cooldown`. Execution, cooldown persistence, and process-group teardown live
/// in the `monitors` plugin (`Plugins/monitors`) and `flash_plugin::process`.
final class MonitorRunTests: XCTestCase {
  private func load(_ toml: String) -> Config { ConfigLoader.parse(toml) }

  private func messages(_ config: Config) -> [String] {
    config.loadingDiagnostics.map(\.message)
  }

  func testARunIsOneCommandOrAListOfCommandsInOrder() throws {
    let config = load(
      """
      [monitors.cleanup]
      value = "#{flash.sysinfo.disks_percent}"
      warning = 90
      alert = false
      timeout = 1800
      cooldown = 3600
      run = [
        ["bonsai", "clean", "--all", "--force"],
        ["flash", "caffeinate", "off"],
        ["mo", "clean"],
      ]

      [monitors.single]
      value = "1"
      warning = 1
      run = ["/usr/bin/true"]
      """)
    XCTAssertEqual(messages(config), [])
    let cleanup = try XCTUnwrap(config.monitors["cleanup"])
    XCTAssertEqual(
      cleanup.run,
      [
        .shellCommand(["bonsai", "clean", "--all", "--force"]),
        try XCTUnwrap(parseMappingCommand(argv: ["flash", "caffeinate", "off"])),
        .shellCommand(["mo", "clean"]),
      ])
    XCTAssertEqual(cleanup.timeoutSeconds, 1800)
    XCTAssertEqual(cleanup.cooldownSeconds, 3600)
    XCTAssertEqual(cleanup.alert, false)
    XCTAssertEqual(config.monitors["single"]?.run, [.shellCommand(["/usr/bin/true"])])
    XCTAssertEqual(config.monitors["single"]?.timeout, MonitorRunDefaults.timeoutSeconds)
    XCTAssertEqual(config.monitors["single"]?.cooldown, 0)
  }

  func testAMalformedRunIsRejectedWithItsLocation() {
    let config = load(
      """
      [monitors.empty]
      value = "1"
      warning = 1
      run = []

      [monitors.mixed]
      value = "1"
      warning = 1
      run = [["/usr/bin/true"], "/usr/bin/false"]

      [monitors.blank]
      value = "1"
      warning = 1
      run = [["/usr/bin/true"], []]

      [monitors.slow]
      value = "1"
      warning = 1
      run = ["/usr/bin/true"]
      timeout = 0
      cooldown = -1

      [monitors.idle]
      value = "1"
      warning = 1
      cooldown = 60
      """)
    let found = messages(config)
    for expected in [
      "monitors.empty.run must be a command array",
      "monitors.mixed.run must be a command array",
      "monitors.blank.run must be a command array",
      "monitors.slow.timeout must be an integer between 1 and 86400",
      "monitors.slow.cooldown must be an integer between 0 and 604800",
      "monitors.idle has a timeout or a cooldown, which only a run has",
    ] {
      XCTAssertTrue(found.contains { $0.hasPrefix(expected) }, "\(expected) in \(found)")
    }
    XCTAssertEqual(config.monitors["empty"]?.run, [], "a rejected run sets nothing")
  }

  func testFalseRemovesTheWholeRun() {
    let config = load(
      """
      [monitors.disk]
      run = false
      """)
    XCTAssertEqual(messages(config), [])
    XCTAssertEqual(config.monitors["disk"]?.run, [])
  }
}

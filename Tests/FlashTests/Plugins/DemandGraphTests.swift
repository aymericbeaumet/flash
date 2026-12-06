import Foundation
import XCTest

@testable import flash

final class DemandGraphTests: XCTestCase {
  func testAppScopedPluginsStayDormantUntilTargetAppRuns() {
    let browser = PluginManifest(
      id: "firefox",
      name: "Firefox",
      version: "1.0.0",
      description: "Firefox tabs",
      binary: "flash-plugin-firefox",
      listen: ["core:apps.changed"],
      selector: PluginSelector(onlyBundleIDs: ["org.mozilla.firefox"]))
    let terminal = PluginManifest(
      id: "tmux",
      name: "Tmux",
      version: "1.0.0",
      description: "Tmux panes",
      binary: "flash-plugin-tmux",
      listen: ["core:focus.changed"],
      selector: PluginSelector(onlyTerminals: true))

    var graph = DemandGraph()
    let terminals: Set<String> = ["com.mitchellh.ghostty"]

    let dormant = graph.evaluate(
      manifests: [browser, terminal], terminalBundleIDs: terminals, nowNs: 1_000_000_000)
    XCTAssertEqual(dormant["firefox"]?.isDemanded, false)
    XCTAssertEqual(dormant["tmux"]?.isDemanded, false)

    graph.setRunningBundleIDs(["org.mozilla.firefox"])
    let browserLive = graph.evaluate(
      manifests: [browser, terminal], terminalBundleIDs: terminals, nowNs: 2_000_000_000)
    XCTAssertEqual(browserLive["firefox"]?.isDemanded, true)
    XCTAssertEqual(browserLive["firefox"]?.reasons, [.runningApp("org.mozilla.firefox")])
    XCTAssertEqual(browserLive["tmux"]?.isDemanded, false)

    graph.setRunningBundleIDs(["com.mitchellh.ghostty"])
    let termLive = graph.evaluate(
      manifests: [browser, terminal], terminalBundleIDs: terminals, nowNs: 3_000_000_000)
    XCTAssertEqual(termLive["firefox"]?.isDemanded, false)
    XCTAssertEqual(termLive["tmux"]?.isDemanded, true)
    XCTAssertEqual(termLive["tmux"]?.reasons, [.runningApp("com.mitchellh.ghostty")])
  }

  func testSubModulesActivateBySignalAndEvictAfterIdleTTL() {
    let plugin = PluginManifest(
      id: "claude",
      name: "Claude",
      version: "1.0.0",
      description: "Claude CLI + status",
      binary: "flash-plugin-claude",
      status: ["usage"],
      bangs: [PluginBangRegistration(token: "claude")],
      modules: [
        PluginModuleDeclaration(id: "prompt", onBang: ["claude"], idleTTLMs: 30_000),
        PluginModuleDeclaration(id: "usage", onStatus: ["usage"], idleTTLMs: 60_000),
      ])

    var graph = DemandGraph()
    let t0: UInt64 = 10_000_000_000

    // Neither status nor bang active -> dormant.
    let initial = graph.evaluateOne(plugin, nowNs: t0)
    XCTAssertFalse(initial.isDemanded)
    XCTAssertTrue(initial.activeModules.isEmpty)

    // Bang demand wakes the prompt module.
    graph.beginDemand(pluginID: "claude", tag: "bang:claude")
    let active = graph.evaluateOne(plugin, nowNs: t0)
    XCTAssertTrue(active.isDemanded)
    XCTAssertEqual(active.activeModules, ["prompt"])

    // Ending demand starts the 30s idle countdown; stays alive before expiry.
    graph.endDemand(pluginID: "claude", tag: "bang:claude", nowNs: t0)
    let t15s = t0 + 15_000_000_000
    XCTAssertTrue(graph.evaluateOne(plugin, nowNs: t15s).isDemanded)
    XCTAssertEqual(graph.expiredIdlePlugins(manifests: [plugin], nowNs: t15s), [])
    XCTAssertEqual(graph.nextEvictionDelayMs(manifests: [plugin], nowNs: t15s), 15_000)

    // At 30s, idle TTL expires and eviction fires.
    let t30s = t0 + 30_000_000_000
    XCTAssertFalse(graph.evaluateOne(plugin, nowNs: t30s).isDemanded)
    XCTAssertEqual(graph.expiredIdlePlugins(manifests: [plugin], nowNs: t30s), ["claude"])

    graph.markEvicted(pluginID: "claude")
    XCTAssertNil(graph.nextEvictionDelayMs(manifests: [plugin], nowNs: t30s))

    // Observing status segment activates the usage module.
    graph.setObservedStatusSegments(["claude": ["usage"]])
    let statusActive = graph.evaluateOne(plugin, nowNs: t30s)
    XCTAssertTrue(statusActive.isDemanded)
    XCTAssertEqual(statusActive.activeModules, ["usage"])
  }
}

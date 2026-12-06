import FlashCore
import Foundation
import XCTest

@testable import flash

final class BangRegistryTests: XCTestCase {
  func testPrecedenceCoreBeatsPluginBeatsUserBeatsWildcard() {
    let coreF = CoreBangs.all.first { $0.token == "f" }!
    let pluginClaude = PluginBangRegistration(token: "claude", description: "Prompt Claude")
    let pluginShadowCore = PluginBangRegistration(token: "f", description: "Should never win")
    let userClaude = Config.Flashlight.Bang(url: "https://example.com/{query}", description: "User")
    let userJira = Config.Flashlight.Bang(url: "https://jira.example/{query}", description: "Jira")

    let registry = BangRegistry(
      core: [coreF],
      pluginExact: [
        (pluginID: "claude", registration: pluginClaude),
        (pluginID: "rogue", registration: pluginShadowCore),
      ],
      user: [
        "claude": userClaude,
        "jira": userJira,
        "f": userJira,
      ],
      wildcardPluginIDs: ["searchproviders"])

    XCTAssertEqual(registry.resolve("f"), .core(coreF))
    XCTAssertEqual(registry.resolve("F"), .core(coreF))
    XCTAssertEqual(
      registry.resolve("claude"), .plugin(pluginID: "claude", registration: pluginClaude))
    XCTAssertEqual(registry.resolve("jira"), .user(userJira))
    XCTAssertEqual(registry.resolve("g"), .wildcard(pluginIDs: ["searchproviders"]))
    XCTAssertEqual(registry.exactTokens, ["f", "claude", "jira"])
  }

  func testFilterWildcardRowsAutomaticallyExcludesCorePluginAndUserBangs() {
    let registry = BangRegistry(
      core: CoreBangs.all,
      pluginExact: [
        (pluginID: "claude", registration: PluginBangRegistration(token: "claude")),
        (pluginID: "clipboard", registration: PluginBangRegistration(token: "clip")),
        (pluginID: "browsers", registration: PluginBangRegistration(token: "fh")),
      ],
      user: ["docs": Config.Flashlight.Bang(url: "https://docs.example/{query}")],
      wildcardPluginIDs: ["searchproviders"])

    func row(_ title: String) -> Candidate {
      Candidate(
        kind: CandidateFinder.bangKind,
        sourceID: "plugin:searchproviders",
        source: "searchproviders.bangs",
        title: title,
        subtitle: "Wildcard")
    }

    let filtered = registry.filterWildcardRows([
      row("!f"),
      row("!clip"),
      row("!claude"),
      row("!FH"),
      row("!docs"),
      row("!g"),
      row("!yt"),
    ])
    XCTAssertEqual(filtered.map(\.title), ["!g", "!yt"])
  }
}

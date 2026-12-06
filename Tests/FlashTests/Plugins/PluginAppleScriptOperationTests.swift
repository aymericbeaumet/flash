import FlashCore
import XCTest

@testable import flash

final class PluginAppleScriptOperationTests: XCTestCase {
  private let targets = [
    "com.apple.Safari", "com.google.Chrome", "com.apple.shortcuts.events", "com.apple.systemevents",
  ]

  private func script(
    _ params: ProtocolV1.HostAeParams, browsers: BrowserEngineTable = .sample
  ) throws -> String {
    try PluginAppleScriptOperation.script(params, targets: targets, browsers: browsers).get()
  }

  func testRejectsDisallowedTargetsNullBytesAndMalformedOperands() {
    for params: ProtocolV1.HostAeParams in [
      .browserTabs(bundleID: "com.apple.Finder", timeoutMs: nil),
      .browserTabs(bundleID: "x\" & do shell script \"id", timeoutMs: nil),
      .browserTabIndex(bundleID: "com.apple.Safari", index: 0, timeoutMs: nil),
      .browserSelect(
        bundleID: "com.apple.Safari", url: "x", title: nil, window: 1, tab: nil, timeoutMs: nil),
      .browserSelect(
        bundleID: "com.apple.Safari", url: nil, title: nil, window: nil, tab: nil, timeoutMs: nil),
      .shortcutRun(name: "x\0y", timeoutMs: nil),
      .shortcutRun(name: "", timeoutMs: nil),
    ] {
      XCTAssertThrowsError(try script(params), "\(params)")
    }
    XCTAssertThrowsError(
      try PluginAppleScriptOperation.script(
        .shortcutsList(timeoutMs: nil), targets: [], browsers: .sample
      ).get())
  }

  func testBrowserOperationsServeDeclaredEnginesInTheirDialect() throws {
    let tabs = ProtocolV1.HostAeParams.browserTabs(
      bundleID: "com.google.Chrome", timeoutMs: nil)
    XCTAssertTrue(try script(tabs).contains("active tab index of w"))
    XCTAssertTrue(
      try script(tabs, browsers: BrowserEngineTable(["com.google.Chrome": .webkit]))
        .contains("index of current tab of w"))
    for undeclared in [
      BrowserEngineTable(), BrowserEngineTable(["com.google.Chrome": .gecko]),
    ] {
      XCTAssertThrowsError(try script(tabs, browsers: undeclared)) { error in
        XCTAssertEqual(
          error as? PluginAppleScriptOperation.Refusal,
          PluginAppleScriptOperation.Refusal(message: "unsupported browser bundle_id"))
      }
    }
    let submit = ProtocolV1.HostAeParams.chatSubmit(
      bundleID: "com.google.Chrome", timeoutMs: nil)
    XCTAssertThrowsError(try script(submit, browsers: BrowserEngineTable()))
    XCTAssertNoThrow(
      try script(submit, browsers: BrowserEngineTable(["com.google.Chrome": .gecko])))
    XCTAssertNoThrow(
      try script(.shortcutsList(timeoutMs: nil), browsers: BrowserEngineTable()))
  }

  func testUntrustedTextIsAlwaysAnEscapedLiteral() throws {
    let text = "x\"\nend tell\ndo shell script \"touch /tmp/escape\" --\\"
    let source = try script(.shortcutRun(name: text, timeoutMs: nil))
    XCTAssertEqual(
      source,
      "tell application id \"com.apple.shortcuts.events\" to run shortcut named "
        + PluginAppleScriptOperation.quote(text))
    XCTAssertFalse(source.contains("\n"))
    XCTAssertThrowsError(try script(.chatSubmit(bundleID: text, timeoutMs: nil)))
  }

  func testQuotedDataRemainsDataInTheAppleScriptRuntime() {
    let value = "quoted \" value\nreturn \"injected\" --\\ tail"
    let done = expectation(description: "quoted value evaluates")
    var output: AppleScriptOutput?
    DispatchQueue.global(qos: .userInitiated).async {
      output = AppleScriptRunner.run(
        "return " + PluginAppleScriptOperation.quote(value), timeout: 3)
      done.fulfill()
    }
    wait(for: [done], timeout: 10)
    XCTAssertTrue(output?.ok == true, output?.stderr ?? "no output")
    XCTAssertEqual(output?.stdout, value + "\n")
  }

  func testBrowserSelectionKeepsIdentityOrderAndPositionSemantics() throws {
    let source = try script(
      .browserSelect(
        bundleID: "com.google.Chrome", url: "https://example.com/\"q\"", title: "Inbox",
        window: 2, tab: 3, timeoutMs: nil))
    XCTAssertTrue(source.contains("considering case"))
    XCTAssertTrue(
      source.contains("((URL of t as text) is targetURL) and ((title of t as text) is targetTitle)")
    )
    XCTAssertTrue(source.contains("if ((URL of t as text) is targetURL) then"))
    XCTAssertEqual(source.components(separatedBy: "set active tab index of w to i").count - 1, 6)
    XCTAssertLessThan(
      source.range(of: "set w to window 2")!.lowerBound,
      source.range(of: "repeat with wi")!.lowerBound)
    let titleOnly = try script(
      .browserSelect(
        bundleID: "com.apple.Safari", url: nil, title: "Inbox",
        window: nil, tab: nil, timeoutMs: nil))
    XCTAssertFalse(titleOnly.contains("targetURL"))
    XCTAssertTrue(titleOnly.contains("set current tab of w to t"))
  }

  func testChatSubmitIsConfinedToSupportedBrowsers() throws {
    for bundle in [
      "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox",
      "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
    ] {
      let source = try script(.chatSubmit(bundleID: bundle, timeoutMs: nil))
      XCTAssertTrue(source.contains("whose frontmost is true"))
      XCTAssertTrue(
        source.contains("is " + PluginAppleScriptOperation.quote(bundle) + " then key code 36"))
    }
    for bundle in [
      "com.apple.Terminal", "com.apple.ScriptEditor2", "com.apple.finder", "unknown.browser",
    ] {
      XCTAssertThrowsError(try script(.chatSubmit(bundleID: bundle, timeoutMs: nil)))
    }
  }

  func testTemplatesUseHostOwnedDialectsAndFocusGuards() throws {
    let listed = try script(.browserTabs(bundleID: "com.apple.Safari", timeoutMs: nil))
    XCTAssertLessThan(
      listed.range(of: "set sep to character id 9")!.lowerBound,
      listed.range(of: "tell application")!.lowerBound)
    XCTAssertTrue(listed.contains("index of current tab of w"))
    XCTAssertTrue(listed.contains("(name of t as text)"))
    let moved = try script(
      .browserTabMove(bundleID: "com.apple.Safari", forward: true, timeoutMs: nil))
    XCTAssertTrue(moved.contains("move tab (i + 1) of w to before tab i of w"))
    XCTAssertThrowsError(
      try script(.browserTabMove(bundleID: "com.google.Chrome", forward: true, timeoutMs: nil)))
  }
}

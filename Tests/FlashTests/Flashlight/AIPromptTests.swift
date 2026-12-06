import FlashCore
import Foundation
import XCTest

@testable import flash

/// Tests for Flashlight bang parsing and the generalized host prompt-delivery
/// primitives (`host.app` running/installed/launch, `host.input`
/// `borrow_paste_and_submit`, and `HostPromptInput`) that power `claude`,
/// `codex`, `antigravity`, `grok`, and any third-party desktop app plugin.
final class AIPromptTests: XCTestCase {
  func testBangParsingPreservesFreeformPromptAndSupportsBangAnywhere() {
    let leading = CandidateFinder.parseBang("!claude explain actors")
    XCTAssertEqual(leading?.token, "claude")
    XCTAssertEqual(leading?.remainder, "explain actors")

    let trailing = CandidateFinder.parseBang("summarize this !codex")
    XCTAssertEqual(trailing?.token, "codex")
    XCTAssertEqual(trailing?.remainder, "summarize this")

    let agy = CandidateFinder.parseBang("!agy list recent work")
    XCTAssertEqual(agy?.token, "agy")
    XCTAssertEqual(agy?.remainder, "list recent work")

    let grok = CandidateFinder.parseBang("!grok what is new")
    XCTAssertEqual(grok?.token, "grok")
    XCTAssertEqual(grok?.remainder, "what is new")
  }

  func testHostPromptInputNormalizesMenuTitles() {
    XCTAssertEqual(HostPromptInput.normalizeMenuTitle("New Chat…"), "new chat")
    XCTAssertEqual(HostPromptInput.normalizeMenuTitle("  New Conversation... "), "new conversation")
    XCTAssertEqual(HostPromptInput.normalizeMenuTitle("New Thread"), "new thread")
  }

  func testHostInputRequiresInputPasteCapabilityAndActiveUserActionAndRefusesSensitiveTargets() {
    let rpc = PluginHostRPC()
    nonisolated(unsafe) var called = false
    rpc.onHostInput = { _, _, completion in
      called = true
      completion(true)
    }

    let validParams = ProtocolV1.HostInputParams.borrowPasteAndSubmit(
      pid: 99999,
      bundleID: "com.anthropic.claudefordesktop",
      text: "hello",
      newChatMenuTitles: ["New Chat"],
      submit: true,
      enterInsert: true
    ).encodeBinary()

    // 1. Missing capability rejected.
    let denied = expectation(description: "missing input_paste denied")
    rpc.handleHostRequest(
      method: .hostInput, params: validParams, pluginID: "claude", capabilities: [.appControl],
      scope: PluginHostRequestScope(isCurrent: { true }, servesUser: { true })
    ) { outcome in
      if case .error(let msg) = outcome {
        XCTAssertTrue(msg.contains("input_paste"), msg)
      } else {
        XCTFail("expected capability denial, got \(outcome)")
      }
      denied.fulfill()
    }

    // 2. Background call (servesUser == false) rejected.
    let bg = expectation(description: "background host.input denied")
    rpc.handleHostRequest(
      method: .hostInput, params: validParams, pluginID: "claude", capabilities: [.inputPaste],
      scope: PluginHostRequestScope(isCurrent: { true }, servesUser: { false })
    ) { outcome in
      if case .error(let msg) = outcome {
        XCTAssertTrue(msg.contains("active user action"), msg)
      } else {
        XCTFail("expected servesUser refusal, got \(outcome)")
      }
      bg.fulfill()
    }

    // 3. Self PID (Flash's own process) refused.
    let selfParams = ProtocolV1.HostInputParams.borrowPasteAndSubmit(
      pid: ProcessInfo.processInfo.processIdentifier,
      bundleID: "com.flash.app",
      text: "secret",
      newChatMenuTitles: nil,
      submit: true,
      enterInsert: nil
    ).encodeBinary()
    let selfRefused = expectation(description: "self PID refused")
    rpc.handleHostRequest(
      method: .hostInput, params: selfParams, pluginID: "claude", capabilities: [.inputPaste],
      scope: PluginHostRequestScope(isCurrent: { true }, servesUser: { true })
    ) { outcome in
      if case .error(let msg) = outcome {
        XCTAssertTrue(msg.contains("protected application"), msg)
      } else {
        XCTFail("expected protected application refusal, got \(outcome)")
      }
      selfRefused.fulfill()
    }

    // 4. Valid user-initiated call succeeds.
    let allowed = expectation(description: "valid host.input succeeds")
    rpc.handleHostRequest(
      method: .hostInput, params: validParams, pluginID: "claude", capabilities: [.inputPaste],
      scope: PluginHostRequestScope(isCurrent: { true }, servesUser: { true })
    ) { outcome in
      if case .ok = outcome {
        XCTAssertTrue(called)
      } else {
        XCTFail("expected ok, got \(outcome)")
      }
      allowed.fulfill()
    }

    wait(for: [denied, bg, selfRefused, allowed], timeout: 5)
  }

  func testIndividualAIPluginManifestsDeclareExpectedBangsStatusAndDetectSpecs() throws {
    let pluginsDir = TestPaths.repoRoot.appendingPathComponent("Plugins")

    let claude = try PluginManifest.load(from: pluginsDir.appendingPathComponent("claude"))
    XCTAssertEqual(claude.status, ["quota"])
    XCTAssertTrue(claude.bangs.contains { $0.token == "claude" && $0.bypassesInitialBarrier })
    XCTAssertTrue(claude.capabilities.contains(.inputPaste))
    XCTAssertNotNil(claude.detect)

    let codex = try PluginManifest.load(from: pluginsDir.appendingPathComponent("codex"))
    XCTAssertEqual(codex.status, ["quota"])
    XCTAssertEqual(Set(codex.bangs.map(\.token)), ["codex", "chatgpt", "cgpt"])
    XCTAssertTrue(codex.capabilities.contains(.inputPaste))
    XCTAssertNotNil(codex.detect)

    let antigravity = try PluginManifest.load(
      from: pluginsDir.appendingPathComponent("antigravity"))
    XCTAssertEqual(Set(antigravity.status), ["quota", "quota_5h", "quota_3p"])
    XCTAssertEqual(Set(antigravity.bangs.map(\.token)), ["antigravity", "agy"])
    XCTAssertEqual(antigravity.sources.map(\.name), ["conversations"])
    XCTAssertNotNil(antigravity.detect)

    let grok = try PluginManifest.load(from: pluginsDir.appendingPathComponent("grok"))
    XCTAssertEqual(grok.status, ["quota"])
    XCTAssertEqual(grok.bangs.map(\.token), ["grok"])
    XCTAssertEqual(grok.sources.map(\.name), ["sessions"])
    XCTAssertNotNil(grok.detect)

    let webai = try PluginManifest.load(from: pluginsDir.appendingPathComponent("webai"))
    XCTAssertNotNil(webai.sandboxSpec, "webai must stay strictly sandboxed")
    XCTAssertEqual(webai.defaultBangIcon, .scheme("https"))
    XCTAssertTrue(webai.bangs.contains { $0.token == "gemini" })
    XCTAssertTrue(webai.bangs.contains { $0.token == "perplexity" })
  }
}

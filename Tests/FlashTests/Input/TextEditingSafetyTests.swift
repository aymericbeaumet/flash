import FlashCore
import Foundation
import XCTest

@testable import flash

/// Enforces AGENTS.md Hard Constraint #11: Vim text editing is strictly scoped
/// to engaged editable fields (`mode.text`) and `VISUAL` (`mode.visual`), acts
/// only through the app's own editing keys and transient pasteboard loans
/// (never direct `AXValue` / `AXSelectedText` writes), never sends raw editing
/// keys to terminals (`@terminals: false`), leaves `NORMAL` outside engaged
/// text unchanged, and never sends `key send` from default or bundled mappings.
final class TextEditingSafetyTests: XCTestCase {
  private static let root = TestPaths.repoRoot

  override func setUp() {
    super.setUp()
    TerminalEmulatorFixture.declareOfficial()
  }

  /// No default table in code or `config.default.toml` may bind raw `key send`
  /// or shell commands; every editing binding belongs to `text` or `visual`,
  /// never to `normal` outside engaged text or `hold`.
  func testDefaultTablesKeepRawKeysOutAndScopeEditsToTextAndVisual() throws {
    let toml = try String(
      contentsOf: Self.root.appendingPathComponent("config.default.toml"), encoding: .utf8)
    let fromFile = ConfigLoader.parse(toml)
    XCTAssertTrue(fromFile.diagnostics.isEmpty, fromFile.diagnostics.map(\.message).joined())

    for (label, mode) in [
      ("Config.default", Config.default.mode),
      ("ConfigLoader.parse(\"\")", ConfigLoader.parse("").mode),
      ("config.default.toml", fromFile.mode),
    ] {
      let tables: [(String, [ModeMapping])] = [
        ("all", mode.all), ("normal", mode.normal), ("text", mode.text),
        ("visual", mode.visual), ("hold", mode.hold), ("hyper", mode.hyper),
        ("insert", mode.insert), ("command", mode.command), ("terminal", mode.terminal),
      ]
      for (name, entries) in tables {
        for entry in entries {
          guard case .flashCommand(let command) = entry.action else {
            XCTFail("\(label).\(name)[\(entry.key)] uses non-flash command")
            continue
          }
          if case .sendKey = command {
            XCTFail("\(label).\(name)[\(entry.key)] uses key send in defaults")
          }
          if case .sendKeys = command {
            XCTFail("\(label).\(name)[\(entry.key)] uses key sequence in defaults")
          }
          if name != "text", name != "visual" {
            if case .textEdit = command {
              XCTFail("\(label).\(name)[\(entry.key)] puts textEdit outside text/visual")
            }
            if case .textOperator = command {
              XCTFail("\(label).\(name)[\(entry.key)] puts textOperator outside text/visual")
            }
            if case .insertPlaced = command {
              XCTFail("\(label).\(name)[\(entry.key)] puts insertPlaced outside text/visual")
            }
            if case .selectionReplace = command {
              XCTFail("\(label).\(name)[\(entry.key)] puts selectionReplace outside text/visual")
            }
            if case .selection(let action, _) = command, action != .copy, action != .paste,
              action != .swapEnds
            {
              XCTFail("\(label).\(name)[\(entry.key)] puts selection \(action) outside text/visual")
            }
          }
        }
      }
      // NORMAL outside engaged text keeps only bare `i` for INSERT entry, and
      // keeps Flash's desktop bindings (`d`/`c`/`s`/`x`/`X`/`y`/`J`/`r`/`R`).
      let normalInserts = mode.normal.filter {
        if case .flashCommand(.insertMode) = $0.action { return true }
        if case .flashCommand(.insertPlaced) = $0.action { return true }
        return false
      }
      XCTAssertEqual(normalInserts.map(\.key), [key("i")], label)
      for unbound in ["I", "a", "A", "o", "O", "S", "C", "D", "Y", "~", "cmd+x"] {
        XCTAssertNil(mode.compiledNormal.mapping(for: key(unbound)), "\(label).normal[\(unbound)]")
      }
      // HOLD drag selection never cuts or deletes (`s` is pointer text jump in HOLD).
      for raw in ["d", "x", "c", "cmd+x"] {
        XCTAssertNil(mode.compiledHold.mapping(for: key(raw)), "\(label).hold[\(raw)]")
      }
    }
  }

  /// Every destructive `input` motion and `clipboard cut` is explicitly unbound
  /// in every official terminal emulator (`@terminals: false`).
  func testEditingBindingsAreDisabledInAllTerminals() throws {
    let index = CommandBindingIndex(manifests: try SourceCommandFallbackTests.officialManifests())
    let guarded = [
      "clipboard cut", "input newline", "input delete_backward", "input delete_forward",
    ]
    for emulator in TerminalEmulatorFixture.official {
      let context = PluginSelectorContext(bundleID: emulator)
      for raw in guarded {
        let bindingKey = try XCTUnwrap(CommandBindingKey(raw))
        XCTAssertEqual(
          SourceCommandFallback.resolve(
            bindingKey.name, binding: index.binding(bindingKey, in: context)),
          .none, "\(raw) must stay unbound in \(emulator)")
      }
    }
  }

  /// `input newline` refuses single-line inputs so `o`/`O` never submit forms
  /// or search boxes; `delete_backward`/`delete_forward` still work there and
  /// all editing motions refuse `.uneditable` and `.terminal`.
  func testNewlineRefusesSingleLineInputsAndTerminals() {
    let single = FocusedText(kind: .singleLine)
    let multi = FocusedText(kind: .multiLine)
    let terminal = FocusedText(kind: .terminal)
    let uneditable = FocusedText(kind: .uneditable)
    XCTAssertFalse(InputMotion.newline.isPermitted(in: single))
    XCTAssertTrue(InputMotion.newline.isPermitted(in: multi))
    XCTAssertTrue(InputMotion.deleteBackward.isPermitted(in: single))
    XCTAssertTrue(InputMotion.deleteForward.isPermitted(in: single))
    for motion in [InputMotion.newline, .deleteBackward, .deleteForward] {
      XCTAssertFalse(motion.isPermitted(in: terminal), "\(motion)")
      XCTAssertFalse(motion.isPermitted(in: uneditable), "\(motion)")
    }
  }

  /// Text editing files never write `AXValue` or `AXSelectedText` directly
  /// through Accessibility, keeping app-native undo intact across engines.
  func testInputLayerNeverWritesAXTextAttributes() throws {
    let pattern = try NSRegularExpression(
      pattern: #"AXUIElementSetAttributeValue\s*\([^;{}]*kAX(Value|SelectedText)Attribute"#,
      options: [.dotMatchesLineSeparators])
    let editingFiles = [
      "Sources/flash/Input/TextEditCommands.swift",
      "Sources/flash/Input/VisualCommands.swift",
      "Sources/flash/Input/CursorCommands.swift",
      "Sources/flash/Input/NormalMode/FocusedTextProbe.swift",
    ]
    for rel in editingFiles {
      let url = Self.root.appendingPathComponent(rel)
      let source = try String(contentsOf: url, encoding: .utf8)
      let match = pattern.firstMatch(in: source, range: NSRange(source.startIndex..., in: source))
      XCTAssertNil(match, "\(rel) must never write AXValue or AXSelectedText directly")
    }
  }

  private func key(_ raw: String) -> String {
    NormalModeInterpreter.canonicalizeMappingKey(raw)!
  }
}

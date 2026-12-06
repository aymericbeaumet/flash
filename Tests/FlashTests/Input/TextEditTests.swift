import AppKit
import FlashCore
import XCTest

@testable import flash

final class TextEditTests: XCTestCase {
  func testOperatorSpansForMotionsLinesAndObjects() throws {
    let text = "  one two three\nfour five\nsix"
    let buffer = TextBuffer(text)

    // `dw` removes word + trailing space; `cw` stops at word end (`ce` rule).
    let dw = try XCTUnwrap(
      TextEditEngine.span(
        for: .delete, target: .motion(.nextWord(big: false)), count: 1, from: 2, in: buffer))
    XCTAssertEqual(dw.yankText, "one ")
    let cw = try XCTUnwrap(
      TextEditEngine.span(
        for: .change, target: .motion(.nextWord(big: false)), count: 1, from: 2, in: buffer))
    XCTAssertEqual(cw.yankText, "one")

    // `dd` deletes whole line + newline; `cc` keeps leading indentation & newline.
    let dd = try XCTUnwrap(
      TextEditEngine.span(for: .delete, target: .line, count: 1, from: 4, in: buffer))
    XCTAssertTrue(dd.linewise)
    XCTAssertEqual(dd.yankText, "  one two three\n")
    XCTAssertEqual(TextEditEngine.substring(dd.range, in: buffer), "  one two three\n")

    let cc = try XCTUnwrap(
      TextEditEngine.span(for: .change, target: .line, count: 1, from: 4, in: buffer))
    XCTAssertTrue(cc.linewise)
    XCTAssertEqual(TextEditEngine.substring(cc.range, in: buffer), "one two three")
    XCTAssertEqual(cc.range.lowerBound, 2)

    // Deleting last line without trailing break removes preceding `\n` cleanly.
    let lastOffset = (text as NSString).range(of: "six").location
    let ddLast = try XCTUnwrap(
      TextEditEngine.span(for: .delete, target: .line, count: 1, from: lastOffset, in: buffer))
    XCTAssertEqual(ddLast.yankText, "six")
    XCTAssertEqual(TextEditEngine.substring(ddLast.range, in: buffer), "\nsix")

    // `D` / `C` / `Y` (`lineEnd`).
    let lineEnd = try XCTUnwrap(
      TextEditEngine.span(for: .delete, target: .lineEnd, count: 1, from: 6, in: buffer))
    XCTAssertEqual(lineEnd.yankText, "two three")

    // `dw` on the last word of a line stops before `\n`.
    let dwEnd = try XCTUnwrap(
      TextEditEngine.span(
        for: .delete, target: .motion(.nextWord(big: false)), count: 1, from: 10, in: buffer))
    XCTAssertEqual(dwEnd.yankText, "three")

    // Text object `di"`.
    let quoted = TextBuffer("say(\"hello world\")")
    let diq = try XCTUnwrap(
      TextEditEngine.span(
        for: .delete, target: .object(TextObject(kind: .doubleQuote, around: false)), count: 1,
        from: 6, in: quoted))
    XCTAssertEqual(diq.yankText, "hello world")

    // `cc` on an empty line yields an empty range so it enters INSERT without deleting `\n`.
    let emptyLine = TextBuffer("a\n\nb")
    let ccEmpty = try XCTUnwrap(
      TextEditEngine.span(for: .change, target: .line, count: 1, from: 2, in: emptyLine))
    XCTAssertEqual(ccEmpty.range, 2..<2)
  }

  func testCharSpansReplaceCaseIndentAndJoin() throws {
    let buffer = TextBuffer("ab😀cd\n  ef\n)g")
    let x2 = try XCTUnwrap(TextEditEngine.charSpan(forward: true, count: 2, from: 1, in: buffer))
    XCTAssertEqual(TextEditEngine.substring(x2, in: buffer), "b😀")
    let backOne = try XCTUnwrap(
      TextEditEngine.charSpan(forward: false, count: 1, from: 4, in: buffer))
    XCTAssertEqual(TextEditEngine.substring(backOne, in: buffer), "😀")

    // `r` refuses when count exceeds remaining characters on the line.
    XCTAssertNil(TextEditEngine.replaceSpan(count: 6, from: 0, in: buffer))
    XCTAssertEqual(TextEditEngine.replaceCharacters(in: "ab\ncd", with: "z"), "zz\nzz")
    XCTAssertEqual(TextEditEngine.toggleCase("AbC1!"), "aBc1!")
    XCTAssertEqual(TextEditEngine.indent("a\n\nb", width: 2, count: 1), "  a\n\n  b")
    XCTAssertEqual(TextEditEngine.outdent("    a\n\tb\n c", width: 2, count: 1), "  a\nb\nc")

    let joined2 = try XCTUnwrap(TextEditEngine.joinLines(from: 0, count: 1, in: buffer))
    XCTAssertEqual(joined2.replacement, "ab😀cd ef")
    let joined3 = try XCTUnwrap(TextEditEngine.joinLines(from: 0, count: 3, in: buffer))
    XCTAssertEqual(joined3.replacement, "ab😀cd ef)g")
  }

  func testOperatorPendingInterpreterCountsRegistersAndObjects() {
    let mappings = Config.default.mode.compiledText
    func step(
      pending: String = "", chars: String, ignoring: String? = nil,
      flags: NSEvent.ModifierFlags = []
    ) -> NormalModeTransition {
      NormalModeInterpreter.interpret(
        pending: pending, repeatAnchor: nil, keyCode: 0xFFFF, modifierFlags: flags,
        characters: chars, charactersIgnoringModifiers: ignoring ?? chars.lowercased(),
        mappings: mappings)
    }

    // `"a2d3w` → delete nextWord, register "a", repeatCount 6.
    let q = step(chars: "\"", ignoring: "'", flags: [.shift])
    let reg = step(pending: q.pending, chars: "a")
    let c1 = step(pending: reg.pending, chars: "2")
    let op = step(pending: c1.pending, chars: "d")
    XCTAssertEqual(NormalModeInterpreter.pendingDisplay(op.pending), "\"a2d")
    let c2 = step(pending: op.pending, chars: "3")
    let done = step(pending: c2.pending, chars: "w")
    XCTAssertEqual(
      done.command,
      .textOperator(
        TextOperatorRequest(op: .delete, target: .motion(.nextWord(big: false)), register: "a")))
    XCTAssertEqual(done.repeatCount, 6)

    // `dd`, `ci"`, `df,` (with `f` available inside operator-pending!), `>>`, `gUiw`.
    let d = step(chars: "d")
    XCTAssertEqual(
      step(pending: d.pending, chars: "d").command,
      .textOperator(TextOperatorRequest(op: .delete, target: .line)))

    let c = step(chars: "c")
    let ci = step(pending: c.pending, chars: "i")
    XCTAssertEqual(
      step(pending: ci.pending, chars: "\"", ignoring: "'", flags: [.shift]).command,
      .textOperator(
        TextOperatorRequest(op: .change, target: .object(.init(kind: .doubleQuote, around: false))))
    )

    let df = step(pending: d.pending, chars: "f")
    XCTAssertEqual(
      step(pending: df.pending, chars: "{", ignoring: "(", flags: [.option]).command,
      .textOperator(
        TextOperatorRequest(
          op: .delete, target: .motion(.find(.init(character: "{", forward: true, till: false))))))

    let gt = step(chars: ">", ignoring: ".", flags: [.shift])
    XCTAssertEqual(
      step(pending: gt.pending, chars: ">", ignoring: ".", flags: [.shift]).command,
      .textOperator(TextOperatorRequest(op: .indent, target: .line)))

    let g = step(chars: "g")
    let gU = step(pending: g.pending, chars: "U", ignoring: "u", flags: [.shift])
    let gUi = step(pending: gU.pending, chars: "i")
    XCTAssertEqual(
      step(pending: gUi.pending, chars: "w").command,
      .textOperator(
        TextOperatorRequest(op: .uppercase, target: .object(.init(kind: .word, around: false)))))

    // `3rx` in text and `rz` in VISUAL.
    let three = step(chars: "3")
    let r = step(pending: three.pending, chars: "r")
    XCTAssertEqual(NormalModeInterpreter.pendingDisplay(r.pending), "3r")
    let rx = step(pending: r.pending, chars: "x")
    XCTAssertEqual(rx.command, .textEdit(.replaceChar("x")))
    XCTAssertEqual(rx.repeatCount, 3)

    let vr = NormalModeInterpreter.interpret(
      pending: "", repeatAnchor: nil, keyCode: 0xFFFF, modifierFlags: [],
      characters: "r", charactersIgnoringModifiers: "r",
      mappings: Config.default.mode.compiledVisual)
    let vrz = NormalModeInterpreter.interpret(
      pending: vr.pending, repeatAnchor: nil, keyCode: 0xFFFF, modifierFlags: [],
      characters: "z", charactersIgnoringModifiers: "z",
      mappings: Config.default.mode.compiledVisual)
    XCTAssertEqual(vrz.command, .selectionReplace("z"))

    // Dot-repeat: edits repeat, yanks do not.
    XCTAssertTrue(
      MacroState.repeats(.flashCommand(.textOperator(.init(op: .delete, target: .line)))))
    XCTAssertFalse(
      MacroState.repeats(.flashCommand(.textOperator(.init(op: .yank, target: .line)))))
    XCTAssertTrue(MacroState.repeats(.flashCommand(.textEdit(.deleteChar))))
    XCTAssertTrue(MacroState.repeats(.flashCommand(.selection(.delete))))
    XCTAssertTrue(MacroState.repeats(.flashCommand(.selection(.change))))
    XCTAssertFalse(MacroState.repeats(.flashCommand(.insertPlaced(.afterCursor))))
  }

  func testRegisterStoreDeleteRingPreservesYankZero() {
    let pb = NSPasteboard.withUniqueName()
    defer { pb.releaseGlobally() }
    let store = RegisterStore(pasteboard: pb)

    store.write("yanked", register: nil)
    XCTAssertEqual(store.read(register: "0"), "yanked")

    // Linewise deletes rotate `"1`..`"9` and update clipboard without touching `"0`.
    store.writeDelete("line1\n", register: nil, linewise: true)
    store.writeDelete("line2\n", register: nil, linewise: true)
    XCTAssertEqual(store.read(register: "0"), "yanked")
    XCTAssertEqual(store.read(register: "1"), "line2\n")
    XCTAssertEqual(store.read(register: "2"), "line1\n")
    XCTAssertEqual(store.read(register: nil), "line2\n")

    // Black hole `_` and named register `a` leave clipboard, `"0`, and `"1` intact.
    store.writeDelete("gone\n", register: "_", linewise: true)
    store.writeDelete("saved\n", register: "a", linewise: true)
    XCTAssertEqual(store.read(register: "a"), "saved\n")
    XCTAssertEqual(store.read(register: "1"), "line2\n")
    XCTAssertEqual(store.read(register: nil), "line2\n")
  }
}

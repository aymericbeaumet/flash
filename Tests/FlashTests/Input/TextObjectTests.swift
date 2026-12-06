import FlashCore
import XCTest

final class TextObjectTests: XCTestCase {
  private func selected(
    _ kind: TextObject.Kind, around: Bool = false, at offset: Int, count: Int = 1, in text: String
  ) -> String? {
    let buffer = TextBuffer(text)
    guard
      let range = TextObjectEngine.range(
        of: TextObject(kind: kind, around: around), around: offset, count: count, in: buffer)
    else { return nil }
    let utf16 = TextSelection.charwise(anchor: range.anchor, cursor: range.cursor, in: buffer)
    return String(decoding: buffer.units[utf16], as: UTF16.self)
  }

  func testWordAndBigWord() {
    let line = "foo   bar.baz  qux"
    XCTAssertEqual(selected(.word, at: 1, in: line), "foo")
    XCTAssertEqual(selected(.word, around: true, at: 1, in: line), "foo   ")
    XCTAssertEqual(selected(.word, at: 4, in: line), "   ")
    XCTAssertEqual(selected(.word, around: true, at: 4, in: line), "   bar")
    XCTAssertEqual(selected(.word, at: 7, in: line), "bar")
    XCTAssertEqual(selected(.word, at: 9, in: line), ".")
    XCTAssertEqual(selected(.bigWord, at: 7, in: line), "bar.baz")
    XCTAssertEqual(selected(.bigWord, around: true, at: 7, in: line), "bar.baz  ")
    XCTAssertEqual(selected(.word, around: true, at: 16, in: line), "  qux")
    XCTAssertEqual(selected(.word, at: 0, count: 2, in: line), "foo   ")
    XCTAssertEqual(selected(.bigWord, around: true, at: 0, count: 2, in: line), "foo   bar.baz  ")
    XCTAssertNil(selected(.word, at: 0, in: ""))
    XCTAssertNil(selected(.word, at: 0, in: "\n"))
  }

  func testQuotesWithEscapesAndForwardScan() {
    let line = #"let s = "he\"llo\\" + 'world' + `code` + """#
    XCTAssertEqual(selected(.doubleQuote, at: 10, in: line), #"he\"llo\\"#)
    XCTAssertEqual(selected(.doubleQuote, around: true, at: 10, in: line), #""he\"llo\\""#)
    // Forward scan from outside quotes on the same line.
    XCTAssertEqual(selected(.doubleQuote, at: 0, in: line), #"he\"llo\\"#)
    // `2i"` expands to include the quotes.
    XCTAssertEqual(selected(.doubleQuote, at: 10, count: 2, in: line), #""he\"llo\\""#)
    XCTAssertEqual(selected(.singleQuote, at: 24, in: line), "world")
    XCTAssertEqual(selected(.singleQuote, around: true, at: 24, in: line), "'world'")
    XCTAssertEqual(selected(.backtick, at: 34, in: line), "code")
    XCTAssertEqual(selected(.backtick, around: true, at: 34, in: line), "`code`")
    // Empty inner quotes return nil; around still grabs `""`.
    XCTAssertNil(selected(.doubleQuote, at: line.utf16.count - 1, in: line))
    XCTAssertEqual(selected(.doubleQuote, around: true, at: line.utf16.count - 1, in: line), "\"\"")
  }

  func testNestedAndMultilinePairs() {
    let text = "call(a, (b + c), [1, 2], {\n  x <y>\n}) ()"
    let bOffset = (text as NSString).range(of: "b").location
    XCTAssertEqual(selected(.paren, at: bOffset, in: text), "b + c")
    XCTAssertEqual(selected(.paren, around: true, at: bOffset, in: text), "(b + c)")
    XCTAssertEqual(
      selected(.paren, at: bOffset, count: 2, in: text), "a, (b + c), [1, 2], {\n  x <y>\n}")
    XCTAssertNil(selected(.paren, at: bOffset, count: 3, in: text))
    // Outside any paren, scans forward on current line.
    XCTAssertEqual(
      selected(.paren, around: true, at: 0, in: text), "(a, (b + c), [1, 2], {\n  x <y>\n})")
    let oneOffset = (text as NSString).range(of: "1").location
    XCTAssertEqual(selected(.bracket, at: oneOffset, in: text), "1, 2")
    XCTAssertEqual(
      selected(.brace, at: (text as NSString).range(of: "x").location, in: text), "\n  x <y>\n")
    XCTAssertEqual(selected(.angle, at: (text as NSString).range(of: "y").location, in: text), "y")
    XCTAssertEqual(
      selected(.angle, around: true, at: (text as NSString).range(of: "y").location, in: text),
      "<y>")
    // Empty pair `()`.
    let emptyOpen = text.utf16.count - 2
    XCTAssertNil(selected(.paren, at: emptyOpen, in: text))
    XCTAssertEqual(selected(.paren, around: true, at: emptyOpen, in: text), "()")
  }

  func testParagraphsAndSentencesAndUTF16() {
    let prose = "One two. Three! (Four?)\nSecond line.\n\nLast para."
    XCTAssertEqual(selected(.sentence, at: 0, in: prose), "One two.")
    XCTAssertEqual(selected(.sentence, around: true, at: 0, in: prose), "One two. ")
    XCTAssertEqual(selected(.sentence, at: 10, in: prose), "Three!")
    XCTAssertEqual(selected(.sentence, at: 18, in: prose), "(Four?)")
    XCTAssertEqual(
      selected(.sentence, around: true, at: 0, count: 2, in: prose), "One two. Three! ")
    XCTAssertEqual(
      selected(.paragraph, at: 0, in: prose), "One two. Three! (Four?)\nSecond line.\n")
    XCTAssertEqual(
      selected(.paragraph, around: true, at: 0, in: prose),
      "One two. Three! (Four?)\nSecond line.\n\n")
    let lastOffset = (prose as NSString).range(of: "Last").location
    XCTAssertEqual(selected(.paragraph, around: true, at: lastOffset, in: prose), "\nLast para.")

    // Emoji (UTF-16 surrogate pair) & CRLF boundaries never split.
    let emoji = "say(\"😀ok\")\r\nnext"
    XCTAssertEqual(selected(.doubleQuote, at: 6, in: emoji), "😀ok")
    XCTAssertEqual(selected(.paragraph, at: 0, in: "a\r\nb\r\n\r\nc"), "a\r\nb\r\n")
  }
}

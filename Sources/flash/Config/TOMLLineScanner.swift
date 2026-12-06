import Foundation

/// Shared TOML line scanner used by `ConfigLoader.ConfigSourceLocationIndex`
/// and `ConfigPurge`. Tracks multiline strings, table headers, and dotted keys
/// while respecting quotes and basic-string backslash escapes.
enum TOMLLineScanner {
  struct Line {
    let number: Int
    let text: String
    let ending: String
  }

  enum Event {
    case header(array: Bool, path: [String])
    case assignment(keyPath: [String], equalsIndex: String.Index)
    case other
  }

  static func lines(of text: String) -> [Line] {
    var result: [Line] = []
    var start = text.startIndex
    var index = start
    var number = 1
    while index < text.endIndex {
      let ch = text[index]
      let next = text.index(after: index)
      if ch == "\r" || ch == "\n" {
        let end =
          (ch == "\r" && next < text.endIndex && text[next] == "\n")
          ? text.index(after: next) : next
        result.append(
          Line(number: number, text: String(text[start..<index]), ending: String(text[index..<end]))
        )
        number += 1
        start = end
        index = end
      } else {
        index = next
      }
    }
    if start < text.endIndex || result.isEmpty {
      result.append(Line(number: number, text: String(text[start...]), ending: ""))
    }
    return result
  }

  static func scan(_ text: String, _ visit: (Line, Event) -> Void) {
    var multilineDelimiter: String?
    for line in lines(of: text) {
      if let delimiter = multilineDelimiter {
        visit(line, .other)
        if line.text.contains(delimiter) { multilineDelimiter = nil }
        continue
      }
      if let header = sectionHeader(line.text) {
        visit(line, .header(array: header.array, path: header.parts))
      } else if let equals = firstUnquotedEquals(in: line.text) {
        let keyPath = splitDottedKey(String(line.text[..<equals]))
        if let opened = multilineOpener(in: line.text[line.text.index(after: equals)...]) {
          multilineDelimiter = opened
        }
        visit(line, keyPath.isEmpty ? .other : .assignment(keyPath: keyPath, equalsIndex: equals))
      } else {
        visit(line, .other)
      }
    }
  }

  /// Walk characters outside quotes; return false from `onUnquoted` to stop early.
  private static func walkUnquoted(
    _ raw: String, onQuoted: ((Character) -> Void)? = nil,
    onUnquoted: (String.Index, Character) -> Bool
  ) {
    var quote: Character?
    var escaped = false
    for index in raw.indices {
      let ch = raw[index]
      if let active = quote {
        if escaped {
          onQuoted?(ch)
          escaped = false
        } else if active == "\"" && ch == "\\" {
          escaped = true
        } else if ch == active {
          quote = nil
        } else {
          onQuoted?(ch)
        }
      } else if ch == "\"" || ch == "'" {
        quote = ch
      } else if !onUnquoted(index, ch) {
        return
      }
    }
  }

  static func valueColumn(after equals: String.Index, in raw: String) -> Int {
    var index = raw.index(after: equals)
    while index < raw.endIndex, raw[index].isWhitespace { index = raw.index(after: index) }
    return raw.distance(from: raw.startIndex, to: index) + 1
  }

  static func sectionHeader(_ raw: String) -> (array: Bool, parts: [String])? {
    var commentAt: String.Index?
    walkUnquoted(raw) { idx, ch in
      if ch == "#" {
        commentAt = idx
        return false
      }
      return true
    }
    let slice = commentAt.map { raw[..<$0] } ?? raw[...]
    let trimmed = slice.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasPrefix("[") else { return nil }
    let array = trimmed.hasPrefix("[[")
    guard array ? trimmed.hasSuffix("]]") : trimmed.hasSuffix("]") else { return nil }
    let inner = array ? trimmed.dropFirst(2).dropLast(2) : trimmed.dropFirst().dropLast()
    let parts = splitDottedKey(String(inner))
    return parts.isEmpty ? nil : (array, parts)
  }

  static func firstUnquotedEquals(in raw: String) -> String.Index? {
    var found: String.Index?
    walkUnquoted(raw) { idx, ch in
      if ch == "#" { return false }
      if ch == "=" {
        found = idx
        return false
      }
      return true
    }
    return found
  }

  static func multilineOpener(in tail: Substring) -> String? {
    ["\"\"\"", "'''"].first { d in
      tail.range(of: d).map { !tail[$0.upperBound...].contains(d) } ?? false
    }
  }

  static func splitDottedKey(_ raw: String) -> [String] {
    var parts: [String] = []
    var current = ""
    func flush() {
      let trimmed = current.trimmingCharacters(in: .whitespaces)
      if !trimmed.isEmpty { parts.append(trimmed) }
      current = ""
    }
    walkUnquoted(
      raw,
      onQuoted: { current.append($0) },
      onUnquoted: { _, ch in
        if ch == "." { flush() } else { current.append(ch) }
        return true
      })
    flush()
    return parts
  }
}

extension ConfigLoader {
  struct ConfigSourceLocationIndex {
    private var locations: [[String]: ConfigLocation] = [:]

    init(text: String) {
      var tablePath: [String] = []
      var tableArrayIndexes: [[String]: Int] = [:]
      TOMLLineScanner.scan(text) { line, event in
        switch event {
        case .header(let isArray, let path):
          if isArray {
            let index = tableArrayIndexes[path, default: 0]
            tableArrayIndexes[path] = index + 1
            tablePath = path + [String(index)]
          } else {
            tablePath = path
          }
          for length in 1...tablePath.count {
            let prefix = Array(tablePath.prefix(length))
            if locations[prefix] == nil {
              locations[prefix] = ConfigLocation(line: line.number, column: 1)
            }
          }
        case .assignment(let keyPath, let equals):
          locations[tablePath + keyPath] = ConfigLocation(
            line: line.number, column: TOMLLineScanner.valueColumn(after: equals, in: line.text))
        case .other: break
        }
      }
    }

    func location(for path: [String]) -> ConfigLocation? { locations[path] }
  }
}

import FlashCore
import Foundation

/// Typed host AppleScript templates for `host.ae`. Plugin strings are always
/// escaped literals, never source, application terminology, property names or
/// commands. Which apps are browsers, and which dialect each speaks, comes
/// from `browsers` (`browser_engines`).
enum PluginAppleScriptOperation {
  struct Refusal: Error, Equatable { let message: String }

  static func script(
    _ params: ProtocolV1.HostAeParams, targets: [String], browsers: BrowserEngineTable
  ) -> Result<String, Refusal> {
    do {
      return .success(try build(params, targets: targets, browsers: browsers))
    } catch let error as Refusal {
      return .failure(error)
    } catch {
      return .failure(Refusal(message: "invalid AppleScript operation"))
    }
  }

  static func quote(_ text: String) -> String {
    "\""
      + text.replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "\"", with: "\\\"")
      .replacingOccurrences(of: "\r", with: "\\r")
      .replacingOccurrences(of: "\n", with: "\\n")
      .replacingOccurrences(of: "\t", with: "\\t") + "\""
  }

  private static func build(
    _ params: ProtocolV1.HostAeParams, targets: [String], browsers: BrowserEngineTable
  ) throws -> String {
    func refuse(_ message: String) -> Refusal { Refusal(message: message) }
    func validateString(_ value: String, field: String) throws -> String {
      guard !value.contains("\0"),
        value.utf8.count <= PluginProtocol.maxAppleScriptScriptBytes
      else { throw refuse("invalid operation string: \(field)") }
      return value
    }
    func validatePositiveIndex(_ value: UInt32, field: String) throws -> Int {
      let intValue = Int(value)
      guard intValue > 0, intValue <= 1_000_000 else {
        throw refuse("operation requires a positive integer \(field)")
      }
      return intValue
    }
    func requireTarget(_ target: String) throws {
      guard targets.contains(where: { $0.caseInsensitiveCompare(target) == .orderedSame }) else {
        throw refuse("operation target is outside apple_events_targets")
      }
    }
    func requireScriptableBrowser(_ raw: String) throws -> (bundle: String, isSafari: Bool) {
      let bundle = try validateString(raw, field: "bundle_id")
      let engine = browsers.engine(of: bundle)
      guard engine == .chromium || engine == .webkit else {
        throw refuse("unsupported browser bundle_id")
      }
      try requireTarget(bundle)
      return (bundle, engine == .webkit)
    }

    switch params {
    case .shortcutsList:
      let target = "com.apple.shortcuts.events"
      try requireTarget(target)
      return """
        tell application id \(quote(target))
          set output to name of every shortcut
        end tell
        set AppleScript's text item delimiters to linefeed
        return output as text
        """

    case .shortcutRun(let rawName, _):
      let target = "com.apple.shortcuts.events"
      try requireTarget(target)
      let name = try validateString(rawName, field: "name")
      guard !name.isEmpty else { throw refuse("empty shortcut name") }
      return "tell application id \(quote(target)) to run shortcut named \(quote(name))"

    case .chatSubmit(let rawBundle, _):
      let target = "com.apple.systemevents"
      try requireTarget(target)
      let bundle = try validateString(rawBundle, field: "bundle_id")
      guard browsers.engine(of: bundle) != nil else {
        throw refuse("chat_submit requires a supported browser bundle_id")
      }
      return
        "tell application id \(quote(target)) to if bundle identifier of (first application process whose frontmost is true) is \(quote(bundle)) then key code 36"

    case .mediaNowPlaying(let rawBundle, let artist, _):
      let bundle = try validateString(rawBundle, field: "bundle_id")
      try requireTarget(bundle)
      let track =
        artist
        ? "name of current track & \" — \" & artist of current track"
        : "name of current track"
      return """
        if application id \(quote(bundle)) is not running then return ""
        with timeout of 10 seconds
          tell application id \(quote(bundle))
            set playerState to player state as text
            set trackText to ""
            try
              set trackText to \(track)
            end try
            return playerState & linefeed & trackText
          end tell
        end timeout
        """

    case .browserTabs(let rawBundle, _):
      let (bundle, isSafari) = try requireScriptableBrowser(rawBundle)
      let title = isSafari ? "name" : "title"
      let active = isSafari ? "index of current tab of w" : "active tab index of w"
      return """
        set out to ""
        set sep to character id 9
        tell application id \(quote(bundle))
          set windowIndex to 0
          repeat with w in windows
            set windowIndex to windowIndex + 1
            set activeIndex to 0
            try
              set activeIndex to \(active)
            end try
            set tabIndex to 0
            repeat with t in tabs of w
              set tabIndex to tabIndex + 1
              try
                set isCurrent to "0"
                if windowIndex is 1 and tabIndex is activeIndex then set isCurrent to "1"
                set out to out & (windowIndex as text) & sep & (tabIndex as text) & sep & isCurrent & sep & (URL of t as text) & sep & (\(title) of t as text) & linefeed
              end try
            end repeat
          end repeat
        end tell
        return out
        """

    case .browserSelect(let rawBundle, let rawURL, let rawTitle, let rawWindow, let rawTab, _):
      let (bundle, isSafari) = try requireScriptableBrowser(rawBundle)
      let titleAttr = isSafari ? "name" : "title"
      let select = isSafari ? "set current tab of w to t" : "set active tab index of w to i"
      let url = try rawURL.map { try validateString($0, field: "url") }
      let titleValue = try rawTitle.map { try validateString($0, field: "title") }
      guard url?.isEmpty == false || titleValue?.isEmpty == false else {
        throw refuse("browser_select requires a URL or title")
      }
      var targetVars = ""
      var conditions: [String] = []
      if let url {
        targetVars += "\nset targetURL to \(quote(url))"
        conditions.append("((URL of t as text) is targetURL)")
      }
      if let titleValue {
        targetVars += "\nset targetTitle to \(quote(titleValue))"
        conditions.append("((\(titleAttr) of t as text) is targetTitle)")
      }
      let window: Int?
      let tab: Int?
      if rawWindow != nil || rawTab != nil {
        guard let w = rawWindow, let t = rawTab else {
          throw refuse("operation requires both window and tab")
        }
        window = try validatePositiveIndex(w, field: "window")
        tab = try validatePositiveIndex(t, field: "tab")
      } else {
        window = nil
        tab = nil
      }
      var passes = [conditions.joined(separator: " and ")]
      if url != nil, titleValue != nil { passes.append(conditions[0]) }
      let searches = passes.map { search($0, select: select, window: window, tab: tab) }.joined(
        separator: "\n")
      return """
        tell application id \(quote(bundle))
          activate\(targetVars)
          considering case
        \(searches)
          end considering
        end tell
        return "missing"
        """

    case .browserTabIndex(let rawBundle, let rawIndex, _):
      let (bundle, isSafari) = try requireScriptableBrowser(rawBundle)
      let index = try validatePositiveIndex(rawIndex, field: "index")
      let nth =
        isSafari
        ? "set current tab of w to tab tabIndex of w" : "set active tab index of w to tabIndex"
      return """
        tell application id \(quote(bundle))
          activate
          set tabIndex to \(index)
          repeat with w in windows
            if (count of tabs of w) >= tabIndex then
              \(nth)
              set index of w to 1
              return "ok"
            end if
            set tabIndex to tabIndex - (count of tabs of w)
          end repeat
        end tell
        return "missing"
        """

    case .browserTabMove(let rawBundle, let forward, _):
      let (bundle, isSafari) = try requireScriptableBrowser(rawBundle)
      guard isSafari else {
        throw refuse("browser_tab_move requires Safari and boolean forward")
      }
      let active = "index of current tab of w"
      let swap =
        forward
        ? "if i < n then move tab (i + 1) of w to before tab i of w"
        : "if i > 1 then move tab (i - 1) of w to after tab i of w"
      return """
        tell application id \(quote(bundle))
          if (count of windows) is 0 then return "missing"
          set w to front window
          set i to \(active)
          set n to count of tabs of w
          \(swap)
          return "ok"
        end tell
        """
    }
  }

  private static func search(_ condition: String, select: String, window: Int?, tab: Int?) -> String
  {
    let commit = """
      if \(condition) then
        \(select)
        set index of w to 1
        return "ok"
      end if
      """
    var source = ""
    if let window, let tab {
      source += """
        try
          set w to window \(window)
          set i to \(tab)
          set t to tab i of w
          \(commit)
        end try
        try
          set w to window \(window)
          repeat with i from 1 to (count of tabs of w)
            set t to tab i of w
            try
              \(commit)
            end try
          end repeat
        end try

        """
    }
    return source + """
      repeat with wi from 1 to (count of windows)
        if wi is not \(window ?? 0) then
          set w to window wi
          repeat with i from 1 to (count of tabs of w)
            set t to tab i of w
            try
              \(commit)
            end try
          end repeat
        end if
      end repeat
      """
  }
}

import AppKit
import Darwin
import FlashCore
import Foundation
import QuartzCore
import os

enum FlashStatusTextColor: Hashable {
  case defaultForeground
  case defaultBackground
  /// A numbered xterm-256 palette entry (`colourNNN` / `colorNNN`).
  case palette(UInt8)
  /// A literal `#RRGGBB` value.
  case rgb(UInt32)
  /// The status-bar name colour (`#[label]`). Nord aurora yellow, `#EBCB8B`.
  case label

  static let colour0 = FlashStatusTextColor.palette(0)
  static let colour178 = FlashStatusTextColor.palette(178)
  static let colour245 = FlashStatusTextColor.palette(245)
  static let colour196 = FlashStatusTextColor.palette(196)
  static let red = FlashStatusTextColor.palette(1)

  var packed: UInt32 {
    switch self {
    case .defaultForeground: return 0
    case .defaultBackground: return 1 << 24
    case .label: return 2 << 24
    case .palette(let index): return (3 << 24) | UInt32(index)
    case .rgb(let rgb): return (4 << 24) | (rgb & 0x00FF_FFFF)
    }
  }

  init(packed: UInt32) {
    switch packed >> 24 {
    case 0: self = .defaultForeground
    case 1: self = .defaultBackground
    case 2: self = .label
    case 3: self = .palette(UInt8(truncatingIfNeeded: packed))
    default: self = .rgb(packed & 0x00FF_FFFF)
    }
  }
}

/// Compact 40-byte value type carrying a styled status run. All boolean flags
/// and small enums pack into `flags: UInt64`, colours pack into `UInt32`, and
/// rare optional metadata sits behind a copy-on-write box (`nil` for plain
/// cells, so cell grids copy with minimal ARC traffic).
/// `@unchecked Sendable`: copy-on-write value struct whose private `Metadata`
/// storage is cloned via `isKnownUniquelyReferenced` before any mutation.
struct FlashStatusTextSegment: Equatable, @unchecked Sendable {
  enum FlagBit {
    static let bold: UInt64 = 1 << 0
    static let italics: UInt64 = 1 << 1
    static let underline: UInt64 = 1 << 2
    static let dim: UInt64 = 1 << 3
    static let reverse: UInt64 = 1 << 4
    static let blink: UInt64 = 1 << 5
    static let breathing: UInt64 = 1 << 6
    static let isStyleBoundary: UInt64 = 1 << 7
    static let noAttributes: UInt64 = 1 << 8
    static let strikethrough: UInt64 = 1 << 9
    static let hidden: UInt64 = 1 << 10
    static let overline: UInt64 = 1 << 11
    static let alternateCharacterSet: UInt64 = 1 << 12
    static let ignore: UInt64 = 1 << 13
    static let pill: UInt64 = 1 << 14
    static let isModeLabel: UInt64 = 1 << 15
    static let shrink: UInt64 = 1 << 16
    static let cycle: UInt64 = 1 << 17
    static let cycleBackward: UInt64 = 1 << 18

    static let alignmentShift: UInt64 = 19
    static let alignmentMask: UInt64 = 0x7 << alignmentShift
    static let underlineStyleShift: UInt64 = 22
    static let underlineStyleMask: UInt64 = 0x7 << underlineStyleShift
    static let listShift: UInt64 = 25
    static let listMask: UInt64 = 0x7 << listShift
    static let underlineMaskShift: UInt64 = 28
    static let underlineMaskField: UInt64 = 0xFF << underlineMaskShift

    /// Attributes checked when deciding whether a style marker cleared any
    /// tmux text attribute (determines active underline precedence).
    static let tmuxAttributeMask: UInt64 =
      bold | dim | italics | reverse | blink | hidden | overline | strikethrough
      | alternateCharacterSet
    /// Bits cleared by `#[none]`.
    static let clearableAttributesMask: UInt64 =
      bold | dim | italics | underline | blink | reverse | hidden | overline | strikethrough
      | alternateCharacterSet | breathing | noAttributes | underlineMaskField
    /// Bits copied by `#[default]` (`copyAppearance`).
    static let appearanceMask: UInt64 = clearableAttributesMask | underlineStyleMask
  }

  private final class Metadata: Equatable {
    var link: String?
    var range: String?
    var popup: String?
    var popupContent: String?
    var origin: StatusFormatSpan?
    var underlineColor: FlashStatusTextColor = .defaultForeground
    var fill: FlashStatusTextColor?
    var nativeRange: StatusFormatRange?
    var width: StatusFormatWidth?
    var padding = 0
    var cycleKey: String?
    var gauge: StatusFormatGauge?

    var isDefault: Bool {
      link == nil && range == nil && popup == nil && popupContent == nil && origin == nil
        && underlineColor == .defaultForeground && fill == nil && nativeRange == nil
        && width == nil && padding == 0 && cycleKey == nil && gauge == nil
    }

    func copy() -> Metadata {
      let cloned = Metadata()
      cloned.link = link
      cloned.range = range
      cloned.popup = popup
      cloned.popupContent = popupContent
      cloned.origin = origin
      cloned.underlineColor = underlineColor
      cloned.fill = fill
      cloned.nativeRange = nativeRange
      cloned.width = width
      cloned.padding = padding
      cloned.cycleKey = cycleKey
      cloned.gauge = gauge
      return cloned
    }

    static func == (lhs: Metadata, rhs: Metadata) -> Bool {
      if lhs === rhs { return true }
      return lhs.link == rhs.link && lhs.range == rhs.range && lhs.popup == rhs.popup
        && lhs.popupContent == rhs.popupContent && lhs.origin == rhs.origin
        && lhs.underlineColor == rhs.underlineColor && lhs.fill == rhs.fill
        && lhs.nativeRange == rhs.nativeRange && lhs.width == rhs.width
        && lhs.padding == rhs.padding && lhs.cycleKey == rhs.cycleKey && lhs.gauge == rhs.gauge
    }
  }

  var text: String
  private var fgPacked: UInt32
  private var bgPacked: UInt32
  var flags: UInt64 = 0
  private var metadata: Metadata?

  private func flag(_ bit: UInt64) -> Bool { (flags & bit) != 0 }
  private mutating func setFlag(_ bit: UInt64, _ value: Bool) {
    if value { flags |= bit } else { flags &= ~bit }
  }

  private mutating func mutateMetadata(_ body: (Metadata) -> Void) {
    if metadata == nil {
      let box = Metadata()
      body(box)
      if !box.isDefault { metadata = box }
      return
    }
    if !isKnownUniquelyReferenced(&metadata) {
      metadata = metadata?.copy()
    }
    guard let box = metadata else { return }
    body(box)
    if box.isDefault { metadata = nil }
  }

  var foreground: FlashStatusTextColor {
    get { FlashStatusTextColor(packed: fgPacked) }
    set { fgPacked = newValue.packed }
  }
  var background: FlashStatusTextColor {
    get { FlashStatusTextColor(packed: bgPacked) }
    set { bgPacked = newValue.packed }
  }
  var bold: Bool {
    get { flag(FlagBit.bold) }
    set { setFlag(FlagBit.bold, newValue) }
  }
  var italics: Bool {
    get { flag(FlagBit.italics) }
    set { setFlag(FlagBit.italics, newValue) }
  }
  var underline: Bool {
    get { flag(FlagBit.underline) }
    set { setFlag(FlagBit.underline, newValue) }
  }
  var dim: Bool {
    get { flag(FlagBit.dim) }
    set { setFlag(FlagBit.dim, newValue) }
  }
  var reverse: Bool {
    get { flag(FlagBit.reverse) }
    set { setFlag(FlagBit.reverse, newValue) }
  }
  var blink: Bool {
    get { flag(FlagBit.blink) }
    set { setFlag(FlagBit.blink, newValue) }
  }
  var breathing: Bool {
    get { flag(FlagBit.breathing) }
    set { setFlag(FlagBit.breathing, newValue) }
  }
  var isStyleBoundary: Bool {
    get { flag(FlagBit.isStyleBoundary) }
    set { setFlag(FlagBit.isStyleBoundary, newValue) }
  }
  var noAttributes: Bool {
    get { flag(FlagBit.noAttributes) }
    set { setFlag(FlagBit.noAttributes, newValue) }
  }
  var strikethrough: Bool {
    get { flag(FlagBit.strikethrough) }
    set { setFlag(FlagBit.strikethrough, newValue) }
  }
  var hidden: Bool {
    get { flag(FlagBit.hidden) }
    set { setFlag(FlagBit.hidden, newValue) }
  }
  var overline: Bool {
    get { flag(FlagBit.overline) }
    set { setFlag(FlagBit.overline, newValue) }
  }
  var alternateCharacterSet: Bool {
    get { flag(FlagBit.alternateCharacterSet) }
    set { setFlag(FlagBit.alternateCharacterSet, newValue) }
  }
  var ignore: Bool {
    get { flag(FlagBit.ignore) }
    set { setFlag(FlagBit.ignore, newValue) }
  }
  var pill: Bool {
    get { flag(FlagBit.pill) }
    set { setFlag(FlagBit.pill, newValue) }
  }
  var isModeLabel: Bool {
    get { flag(FlagBit.isModeLabel) }
    set { setFlag(FlagBit.isModeLabel, newValue) }
  }
  var shrink: Bool {
    get { flag(FlagBit.shrink) }
    set { setFlag(FlagBit.shrink, newValue) }
  }
  var cycle: Bool {
    get { flag(FlagBit.cycle) }
    set { setFlag(FlagBit.cycle, newValue) }
  }
  /// The line was reached by stepping back, so its push comes down from
  /// above (`#[cycback]`, host-set like `cycleKey`).
  var cycleBackward: Bool {
    get { flag(FlagBit.cycleBackward) }
    set { setFlag(FlagBit.cycleBackward, newValue) }
  }
  var alignment: StatusFormatAlignment {
    get { StatusFormatAlignment(code: (flags & FlagBit.alignmentMask) >> FlagBit.alignmentShift) }
    set {
      flags = (flags & ~FlagBit.alignmentMask) | ((newValue.code & 0x7) << FlagBit.alignmentShift)
    }
  }
  var underlineStyle: StatusFormatUnderline {
    get {
      StatusFormatUnderline(
        code: (flags & FlagBit.underlineStyleMask) >> FlagBit.underlineStyleShift)
    }
    set {
      flags =
        (flags & ~FlagBit.underlineStyleMask)
        | ((newValue.code & 0x7) << FlagBit.underlineStyleShift)
    }
  }
  var underlineMask: UInt8 {
    get { UInt8((flags & FlagBit.underlineMaskField) >> FlagBit.underlineMaskShift) }
    set {
      flags =
        (flags & ~FlagBit.underlineMaskField)
        | (UInt64(newValue) << FlagBit.underlineMaskShift)
    }
  }
  var list: StatusFormatList {
    get { StatusFormatList(code: (flags & FlagBit.listMask) >> FlagBit.listShift) }
    set { flags = (flags & ~FlagBit.listMask) | ((newValue.code & 0x7) << FlagBit.listShift) }
  }

  /// Target opened when this run is clicked. Populated from
  /// `#[link=URL]…#[nolink]` markers; nil for non-interactive text.
  var link: String? {
    get { metadata?.link }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.link = newValue }
    }
  }
  /// Named click range from `#[range=user|<name>]…#[norange]` — tmux's
  /// status-line mouse model. The name resolves through the
  /// `[statusbar.click]` action map at click time.
  var range: String? {
    get { metadata?.range }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.range = newValue }
    }
  }
  /// Named hover popup from `#[popup=<name>]…#[nopopup]`.
  var popup: String? {
    get { metadata?.popup }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.popup = newValue }
    }
  }
  /// Popup body carried directly by a dynamic value through
  /// `#[popup=inline:<percent-encoded-markup>]`. Keeping this beside the
  /// visible segment makes carousel text and its details rotate atomically.
  var popupContent: String? {
    get { metadata?.popupContent }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.popupContent = newValue }
    }
  }
  var origin: StatusFormatSpan? {
    get { metadata?.origin }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.origin = newValue }
    }
  }
  var underlineColor: FlashStatusTextColor {
    get { metadata?.underlineColor ?? .defaultForeground }
    set {
      if newValue == .defaultForeground, metadata == nil { return }
      mutateMetadata { $0.underlineColor = newValue }
    }
  }
  var fill: FlashStatusTextColor? {
    get { metadata?.fill }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.fill = newValue }
    }
  }
  var nativeRange: StatusFormatRange? {
    get { metadata?.nativeRange }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.nativeRange = newValue }
    }
  }
  var width: StatusFormatWidth? {
    get { metadata?.width }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.width = newValue }
    }
  }
  var padding: Int {
    get { metadata?.padding ?? 0 }
    set {
      if newValue == 0, metadata == nil { return }
      mutateMetadata { $0.padding = newValue }
    }
  }
  /// Which carousel this run shows (`StatusCycleKey`), so a scroll over it
  /// steps that one. Host-set: the controller names the carousel when it
  /// resolves its visible line.
  var cycleKey: String? {
    get { metadata?.cycleKey }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.cycleKey = newValue }
    }
  }
  /// An open `#[meter=…]` / `#[spark…]` region. Only parsing sees it: the
  /// document replaces the enclosed text with its drawing and clears it.
  var gauge: StatusFormatGauge? {
    get { metadata?.gauge }
    set {
      if newValue == nil, metadata == nil { return }
      mutateMetadata { $0.gauge = newValue }
    }
  }

  init(
    text: String,
    foreground: FlashStatusTextColor,
    background: FlashStatusTextColor = .defaultBackground,
    bold: Bool = false,
    italics: Bool = false,
    underline: Bool = false,
    dim: Bool = false,
    reverse: Bool = false,
    blink: Bool = false,
    breathing: Bool = false,
    link: String? = nil,
    range: String? = nil,
    popup: String? = nil,
    popupContent: String? = nil
  ) {
    self.text = text
    self.fgPacked = foreground.packed
    self.bgPacked = background.packed
    var bits: UInt64 = 0
    if bold { bits |= FlagBit.bold }
    if italics { bits |= FlagBit.italics }
    if underline { bits |= FlagBit.underline | (1 << FlagBit.underlineMaskShift) }
    if dim { bits |= FlagBit.dim }
    if reverse { bits |= FlagBit.reverse }
    if blink { bits |= FlagBit.blink }
    if breathing { bits |= FlagBit.breathing }
    self.flags = bits
    if link != nil || range != nil || popup != nil || popupContent != nil {
      let box = Metadata()
      box.link = link
      box.range = range
      box.nativeRange = range.map { .init(kind: .user, argument: $0) }
      box.popup = popup
      box.popupContent = popupContent
      self.metadata = box
    } else {
      self.metadata = nil
    }
  }

  /// True when every field except `text` matches `other`.
  func hasSameStyle(as other: Self) -> Bool {
    guard flags == other.flags, fgPacked == other.fgPacked, bgPacked == other.bgPacked else {
      return false
    }
    if metadata === other.metadata { return true }
    if let lhs = metadata, let rhs = other.metadata { return lhs == rhs }
    return (metadata?.isDefault ?? true) && (other.metadata?.isDefault ?? true)
  }

  mutating func copyAppearance(from source: Self) {
    fgPacked = source.fgPacked
    bgPacked = source.bgPacked
    underlineColor = source.underlineColor
    flags = (flags & ~FlagBit.appearanceMask) | (source.flags & FlagBit.appearanceMask)
  }

  mutating func clearAttributes() {
    flags &= ~FlagBit.clearableAttributesMask
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.hasSameStyle(as: rhs) && lhs.text == rhs.text
  }
}

struct FlashStatusPopupRun: Equatable {
  var xOffset: CGFloat
  var width: CGFloat
  var name: String
  var content: String
  var document: [FlashStatusTextSegment]? = nil
  /// The first `#[link]` on the span. A headline hover passes it to a fresh
  /// popup as `FLASH_STATUS_LINK`. Adjacent runs stay one span; a later
  /// different link does not split it.
  var link: String? = nil
}

enum FlashStatusBarSDKValue: Equatable {
  case focusedAppName
  case focusedAppBundleID
  case modeLabel
  case secureInput
  /// `flash.dictation` and `flash.dictation_state`: live dictation readout and
  /// state name, empty when idle.
  case dictation
  case dictationState
  case date
  case calendar
  case host
  case hostShort
  case user
  case uid
  case pid
}

enum FlashStatusBarPluginValue: Equatable {
  case loadedCount
  case readyCount
  case errorCount
  /// `flash.plugins.errors`: the ids of the plugins `error_count` counts,
  /// sorted and comma-separated.
  case errors
  /// `flash.plugins.spawn_ms`: how long the latest plugin launch took to
  /// spawn its process.
  case spawnMs
  /// `flash.plugins.spawn_id`: the plugin that launch started.
  case spawnID
  case statusSegment(pluginID: String, name: String)
}

enum FlashStatusBarSource: Equatable {
  case sdk(FlashStatusBarSDKValue)
  case plugin(FlashStatusBarPluginValue)

}

/// Deadline-stable state for one rotating status value. Time is expressed as
/// monotonic uptime so wall-clock corrections cannot speed up or stall a cycle.
/// Names one carousel across the bar: the plugin segment or the named
/// source it rotates, as `#[cyc=<key>]` carries it to the drawn run and a
/// scroll carries it back to `FlashStatusBarController.stepCycle`.
///
/// A source is any TOML key, so names are percent-encoded down to
/// `[A-Za-z0-9._-]`: no comma, space or bracket can split the marker. The
/// marker keeps the key's case (`StatusFormatStyleState.apply`).
enum StatusCycleKey {
  private static let unreserved = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")

  static func plugin(_ id: String, segment: String) -> String {
    "plugin:" + encoded("\(id).\(segment)")
  }
  static func source(_ name: String) -> String { "source:" + encoded(name) }

  /// The `<plugin>.<segment>` the controller keys its plugin cycles by.
  static func pluginSegment(_ key: String) -> String? { decoded(key, prefix: "plugin:") }

  static func sourceName(_ key: String) -> String? { decoded(key, prefix: "source:") }

  /// `line` as the visible line of carousel `key`: carousel content for the
  /// push, named for a scroll, and arriving from above when it was stepped
  /// back to.
  static func wrap(_ line: String, key: String, backward: Bool = false) -> String {
    "#[cyc=" + key + (backward ? ",cycback" : "") + "]" + line + "#[nocyc]"
  }

  private static func encoded(_ name: String) -> String {
    name.addingPercentEncoding(withAllowedCharacters: unreserved) ?? name
  }

  private static func decoded(_ key: String, prefix: String) -> String? {
    guard key.hasPrefix(prefix) else { return nil }
    return String(key.dropFirst(prefix.count)).removingPercentEncoding
  }
}

struct FlashStatusBarCycleState: Equatable {
  private(set) var lines: [String]
  private(set) var visibleLine: String
  private(set) var periodSeconds: TimeInterval
  private(set) var nextRotationAt: TimeInterval
  /// The visible line was reached by stepping back, so it came down from
  /// above; the clock's rotations and forward steps clear it.
  private(set) var arrivedBackward = false
  private var currentIndex: Int?

  init(lines: [String], periodSeconds: TimeInterval, now: TimeInterval) {
    self.lines = lines
    self.visibleLine = lines.first ?? ""
    self.periodSeconds = max(1, periodSeconds)
    self.nextRotationAt = now + TimeInterval(max(1, periodSeconds))
    self.currentIndex = lines.isEmpty ? nil : 0
  }

  /// A refresh replaces the future playlist, never the currently visible
  /// line. This prevents a reordered feed from changing once at refresh time
  /// and again at the nearby rotation deadline.
  mutating func refresh(
    lines newLines: [String],
    periodSeconds newPeriodSeconds: TimeInterval,
    now: TimeInterval
  ) {
    let wasWaitingForRotation = needsRotationTimer
    let normalizedPeriod = max(1, newPeriodSeconds)
    let periodChanged = normalizedPeriod != periodSeconds

    lines = newLines
    currentIndex = newLines.firstIndex(of: visibleLine)
    periodSeconds = normalizedPeriod

    // A period edit starts a fresh cadence. Likewise, a cycle which had
    // nothing to rotate starts at the refresh that gives it a new future
    // value instead of immediately catching up through dormant deadlines.
    if periodChanged || (!wasWaitingForRotation && needsRotationTimer) {
      nextRotationAt = now + TimeInterval(normalizedPeriod)
    }
  }

  /// True while there is either another line to rotate to or a refreshed
  /// single-line value waiting for its scheduled reveal.
  var needsRotationTimer: Bool {
    guard !lines.isEmpty else { return false }
    return lines.count > 1 || currentIndex == nil
  }

  /// Step `delta` lines from the visible one, as a scroll over the run asks,
  /// and restart the dwell so the line chosen by hand keeps a full period
  /// before the clock moves on. A visible line a refresh dropped sits just
  /// outside the new list, so down reaches its first line as the clock
  /// would, and up its last. Nothing to rotate is no step.
  @discardableResult
  mutating func step(by delta: Int, now: TimeInterval) -> Bool {
    guard delta != 0, needsRotationTimer else { return false }
    let count = lines.count
    let base = currentIndex ?? (delta > 0 ? -1 : count)
    let next = ((base + delta) % count + count) % count
    currentIndex = next
    visibleLine = lines[next]
    arrivedBackward = delta < 0
    nextRotationAt = now + TimeInterval(periodSeconds)
    return true
  }

  /// Advance by every elapsed scheduled interval. The next deadline is moved
  /// from the previous deadline, not from `now`, so delayed timer delivery
  /// does not accumulate drift.
  @discardableResult
  mutating func advanceIfDue(now: TimeInterval) -> Bool {
    guard needsRotationTimer, now >= nextRotationAt else { return false }

    let period = TimeInterval(periodSeconds)
    let elapsedPeriods = Int(floor((now - nextRotationAt) / period)) + 1
    nextRotationAt += TimeInterval(elapsedPeriods) * period

    let baseIndex = currentIndex ?? -1
    let step = elapsedPeriods % lines.count
    let nextIndex = (baseIndex + step + lines.count) % lines.count
    let nextLine = lines[nextIndex]
    let changed = nextLine != visibleLine
    currentIndex = nextIndex
    visibleLine = nextLine
    if changed { arrivedBackward = false }
    return changed
  }
}

struct FlashStatusBarTemplateVariable: Equatable {
  var id: String
  var token: String
  var source: FlashStatusBarSource
}

struct FlashStatusBarTemplate: Equatable, Sendable {
  /// Unified template string. `#[align=left|centre|right]` markers split
  /// the rendered output into three buckets (left / centre / right); style
  /// markers (`#[fg=…]`) and template variables (`#{token}`) are passed
  /// through to the per-region renderer unchanged.
  var template: String {
    didSet { program = StatusFormatProgram.compile(source: template, origin: program.origin) }
  }
  var variables: [FlashStatusBarTemplateVariable]
  var sourceNames: Set<String>
  var program: StatusFormatProgram

  init(
    template: String,
    variables: [FlashStatusBarTemplateVariable] = [],
    sourceNames: Set<String> = [],
    origin: StatusFormatOrigin = .init()
  ) {
    self.template = template
    self.variables = variables
    self.sourceNames = sourceNames
    self.program = StatusFormatProgram.compile(source: template, origin: origin)
  }

}

struct FlashStatusBarContext {
  var focusedAppName: String
  var focusedAppBundleID: String
  var modeLabel: String
  /// Secure input was on when Flash last looked (`noteSecureInput`).
  var secureInput: Bool
  /// Live dictation readout (`● 0:04 ▁▃▆▄`, `✦ …`), empty when idle.
  var dictation: String = ""
  /// Dictation state name (`recording`, `transcribing`, `enhancing`), empty when idle.
  var dictationState: String = ""
  var now: Date
  var calendar: Calendar
  var locale: Locale
  var pluginStatuses: [PluginStatusBarInfo]
  var hostName: String
  var userName: String
  var userID: UInt32
  var processID: Int32

  init(
    focusedAppName: String = "",
    focusedAppBundleID: String = "",
    modeLabel: String = "INSERT",
    secureInput: Bool = false,
    now: Date = Date(),
    calendar: Calendar = .current,
    locale: Locale = Locale(identifier: "en_US_POSIX"),
    pluginStatuses: [PluginStatusBarInfo] = [],
    hostName: String = ProcessInfo.processInfo.hostName,
    userName: String = NSUserName(),
    userID: UInt32 = getuid(),
    processID: Int32 = ProcessInfo.processInfo.processIdentifier
  ) {
    self.focusedAppName = focusedAppName
    self.focusedAppBundleID = focusedAppBundleID
    self.modeLabel = modeLabel
    self.secureInput = secureInput
    self.now = now
    self.calendar = calendar
    self.locale = locale
    self.pluginStatuses = pluginStatuses
    self.hostName = hostName
    self.userName = userName
    self.userID = userID
    self.processID = processID
  }
}

struct FlashStatusBarModel: Equatable {
  /// The lanes in marker form, serialized from their documents on demand:
  /// the resident reads the documents, so a tick never serializes them.
  var appText: String { StatusFormatDocument.serialize(appDocument) }
  var modeText: String { StatusFormatDocument.serialize(modeDocument) }
  var rightText: String { StatusFormatDocument.serialize(rightDocument) }
  var popupTexts: [String: String]
  var popupDocuments: [String: [FlashStatusTextSegment]]
  /// Popups currently shown on screen (nil means all popups participate in
  /// equality, e.g. standalone `render()` tests). When non-nil, closed popups
  /// never break bar equality or trigger a redraw of an unchanged bar.
  var visiblePopupNames: Set<String>? = nil
  private var storedAppDocument: [FlashStatusTextSegment]?
  private var storedModeDocument: [FlashStatusTextSegment]?
  private var storedRightDocument: [FlashStatusTextSegment]?
  var document: StatusFormatDocument

  var appDocument: [FlashStatusTextSegment] {
    get {
      storedAppDocument
        ?? (document.aligned(.centre) + document.aligned(.notch)).filter {
          !$0.text.isEmpty || $0.isStyleBoundary || $0.isModeLabel
        }
    }
    set { storedAppDocument = newValue }
  }

  var modeDocument: [FlashStatusTextSegment] {
    get {
      storedModeDocument
        ?? document.aligned(.left).filter {
          !$0.text.isEmpty || $0.isStyleBoundary || $0.isModeLabel
        }
    }
    set { storedModeDocument = newValue }
  }

  var rightDocument: [FlashStatusTextSegment] {
    get {
      storedRightDocument
        ?? document.aligned(.right).filter {
          !$0.text.isEmpty || $0.isStyleBoundary || $0.isModeLabel
        }
    }
    set { storedRightDocument = newValue }
  }

  init(
    appText: String,
    modeText: String,
    rightText: String,
    popupTexts: [String: String] = [:],
    popupDocuments: [String: [FlashStatusTextSegment]] = [:],
    appDocument: [FlashStatusTextSegment]? = nil,
    modeDocument: [FlashStatusTextSegment]? = nil,
    rightDocument: [FlashStatusTextSegment]? = nil,
    document: StatusFormatDocument? = nil,
    visiblePopupNames: Set<String>? = nil
  ) {
    self.popupTexts = popupTexts
    self.popupDocuments =
      popupDocuments.isEmpty
      ? popupTexts.mapValues { StatusFormatDocument.parse($0).runs } : popupDocuments
    self.visiblePopupNames = visiblePopupNames
    if let document {
      self.storedAppDocument = appDocument
      self.storedModeDocument = modeDocument
      self.storedRightDocument = rightDocument
      self.document = document
    } else {
      let app =
        appDocument ?? StatusFormatDocument.parse(appText, origin: .init("statusbar.centre")).runs
      let mode =
        modeDocument ?? StatusFormatDocument.parse(modeText, origin: .init("statusbar.left")).runs
      let right =
        rightDocument
        ?? StatusFormatDocument.parse(rightText, origin: .init("statusbar.right")).runs
      self.storedAppDocument = app
      self.storedModeDocument = mode
      self.storedRightDocument = right
      func lane(_ runs: [FlashStatusTextSegment], alignment: StatusFormatAlignment)
        -> [FlashStatusTextSegment]
      {
        guard !runs.isEmpty else { return [] }
        var boundary = FlashStatusTextSegment(text: "", foreground: .defaultForeground)
        boundary.alignment = alignment
        boundary.isStyleBoundary = true
        return [boundary]
          + runs.map {
            var run = $0
            run.alignment = alignment
            return run
          }
      }
      self.document = StatusFormatDocument(
        runs:
          lane(mode, alignment: .left) + lane(app, alignment: .centre)
          + lane(right, alignment: .right))
    }
    for run in self.document.runs {
      guard let name = run.popup, let content = run.popupContent,
        self.popupDocuments[name] == nil
      else { continue }
      self.popupTexts[name] = content
      self.popupDocuments[name] =
        StatusFormatDocument.parse(content, origin: .init("popup.\(name)")).runs
    }
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    guard lhs.document == rhs.document else { return false }
    if lhs.visiblePopupNames == nil && rhs.visiblePopupNames == nil {
      return lhs.popupTexts == rhs.popupTexts && lhs.popupDocuments == rhs.popupDocuments
    }
    let open = (lhs.visiblePopupNames ?? []).union(rhs.visiblePopupNames ?? [])
    for name in open {
      if lhs.popupTexts[name] != rhs.popupTexts[name]
        || lhs.popupDocuments[name] != rhs.popupDocuments[name]
      {
        return false
      }
    }
    return true
  }
}

/// How a named source's command prints its value: Flash's own lines, or the
/// output of a script written for another bar, so SwiftBar/xbar, i3blocks
/// and waybar scripts run unchanged. Only the text survives; colours and
/// menus are the template's.
enum FlashStatusBarSourceOutput: String, Equatable, CaseIterable {
  /// The whole output (its nonempty lines when the source cycles).
  case text
  /// SwiftBar, xbar, BitBar: the header lines before `---`, each without its
  /// `| key=value` parameters. Several header lines cycle with `cycle_interval`.
  case xbar
  /// i3blocks: `full_text` is the first line; `short_text` and `color` follow.
  case i3blocks
  /// waybar's `return-type = json`: the `text` of the last JSON line, without
  /// Pango markup.
  case waybar

  /// The text Flash keeps from `output`; empty when nothing usable came.
  func extract(_ output: String) -> String {
    switch self {
    case .text:
      return output
    case .xbar:
      var header: [String] = []
      for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.trimmingCharacters(in: .whitespaces) == "---" { break }
        let text =
          line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
          .first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if !text.isEmpty { header.append(text) }
      }
      return header.joined(separator: "\n")
    case .i3blocks:
      return output.split(separator: "\n").first.map(String.init) ?? ""
    case .waybar:
      for line in output.split(separator: "\n").reversed() {
        guard let data = line.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let text = object["text"] as? String
        else { continue }
        return Self.plainText(markup: text)
      }
      return ""
    }
  }

  /// Pango markup as plain text: tags dropped, the five XML entities decoded.
  static func plainText(markup: String) -> String {
    let untagged = markup.replacingOccurrences(
      of: "<[^>]*>", with: "", options: .regularExpression)
    return [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&amp;", "&")]
      .reduce(untagged) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
  }
}

struct FlashStatusBarSourceDefinition: Equatable {
  var command: [String]
  var workingDirectory: String?
  var environment: [String: String]
  var intervalSeconds: Double
  var cycleIntervalSeconds: Double?
  var timeoutSeconds: Double
  /// `history = N`: the last N numeric outputs, read as
  /// `#{flash.history.<name>}` (space-separated, oldest first).
  var historyLength: Int?
  /// `output`: how the command prints its value.
  var output: FlashStatusBarSourceOutput

  /// No command: the source's only output is what `status set` pushes.
  var isPushed: Bool { command.isEmpty }

  init(
    command: [String], workingDirectory: String? = nil,
    environment: [String: String] = [:], intervalSeconds: Double = 5,
    cycleIntervalSeconds: Double? = nil, timeoutSeconds: Double = 6,
    historyLength: Int? = nil, output: FlashStatusBarSourceOutput = .text
  ) {
    self.command = command
    self.workingDirectory = workingDirectory
    self.environment = environment
    self.intervalSeconds = intervalSeconds
    self.cycleIntervalSeconds = cycleIntervalSeconds
    self.timeoutSeconds = timeoutSeconds
    self.historyLength = historyLength
    self.output = output
  }
}

/// What the status controller evaluates for one desktop widget. Style and
/// placement stay with the window side; this is only the text's inputs.
struct StatusWidgetSpec: Equatable {
  var template: FlashStatusBarTemplate
  /// `#()` refresh cadence; 0 follows `[statusbar] interval`. Time shown
  /// refreshes on its own boundaries, not on this cadence.
  var intervalSeconds: TimeInterval = 0
  /// `#{flash.widget.columns}`: the configured width, else `max_columns`.
  var columns: Int
}

enum FlashStatusBarTemplateEngine {
  static func render(
    template: FlashStatusBarTemplate,
    popupTemplates: [String: FlashStatusBarTemplate] = [:],
    context: FlashStatusBarContext,
    dynamicValues: [String: String] = [:],
    jobValues: [String: String] = [:],
    terminalPopupNames: Set<String> = []
  ) -> FlashStatusBarModel {
    evaluate(
      template: template, popupTemplates: popupTemplates, context: context,
      dynamicValues: dynamicValues, jobValues: jobValues,
      terminalPopupNames: terminalPopupNames
    ).model
  }

  /// Every input one evaluation read, captured so the next publish can skip
  /// re-evaluating when none of them changed. Plugin samplers publish at 1 Hz;
  /// most of those publishes change nothing the template references.
  struct EvaluationInputs: Equatable {
    var values: [String: String?]
    var options: [String: String?]
    var jobs: [String: String]
    var second: Int?
    /// The zone time was shown in: a zone change re-evaluates within the
    /// same second too.
    var timeZone: String?

    static func capture(
      dependencies: StatusFormatDependencies, native: StatusFormatContext
    ) -> EvaluationInputs {
      var values: [String: String?] = [:]
      values.reserveCapacity(dependencies.values.count)
      for name in dependencies.values {
        let resolved: String? = native.resolveValue(name) ?? native.resolveEnvironment(name)
        values[name] = resolved
      }
      var options: [String: String?] = [:]
      options.reserveCapacity(dependencies.options.count)
      for name in dependencies.options { options[name] = native.options[name] }
      return EvaluationInputs(
        values: values, options: options,
        jobs: dependencies.containsJobs ? native.jobs : [:],
        second: dependencies.containsTime ? Int(native.now.timeIntervalSince1970) : nil,
        timeZone: dependencies.containsTime ? native.timeZone.identifier : nil)
    }
  }

  /// Per-popup memo: a popup program is re-evaluated only when a value or
  /// option it read last time changed. Time- and job-dependent popups are
  /// never memoized.
  final class PopupEvaluationCache {
    struct Memo {
      var dependencies: StatusFormatDependencies
      var inputs: EvaluationInputs
      var runs: [FlashStatusTextSegment]
      /// `runs` in marker form, serialized once with them.
      var serialized: String
    }
    var memos: [String: Memo] = [:]
  }

  /// Evaluates one named popup template on demand, using `popupCache` when its
  /// inputs are unchanged (for non-time/non-job popups).
  static func evaluatePopup(
    _ popup: FlashStatusBarTemplate,
    name: String,
    native: StatusFormatContext,
    popupCache: PopupEvaluationCache? = nil
  ) -> (
    runs: [FlashStatusTextSegment], serialized: String,
    jobs: [StatusFormatJobRequest], dependencies: StatusFormatDependencies
  ) {
    if let memo = popupCache?.memos[name],
      EvaluationInputs.capture(dependencies: memo.dependencies, native: native) == memo.inputs
    {
      return (memo.runs, memo.serialized, [], memo.dependencies)
    }
    let expanded = evaluateDocument(popup, native: native)
    let runs = trimmedPopupRuns(expanded.runs)
    let serialized = StatusFormatDocument.serialize(runs)
    if let popupCache, !expanded.dependencies.containsTime, !expanded.dependencies.containsJobs {
      popupCache.memos[name] = PopupEvaluationCache.Memo(
        dependencies: expanded.dependencies,
        inputs: EvaluationInputs.capture(dependencies: expanded.dependencies, native: native),
        runs: runs, serialized: serialized)
    }
    return (runs, serialized, expanded.jobs, expanded.dependencies)
  }

  /// Evaluates only the visible bar template (single line, no popups).
  static func evaluateBarDocument(
    _ template: FlashStatusBarTemplate, native: StatusFormatContext
  ) -> (
    document: StatusFormatDocument, jobs: [StatusFormatJobRequest],
    dependencies: StatusFormatDependencies
  ) {
    let result = template.program.evaluate(native, expandTime: true)
    let document = StatusFormatDocument.parse(result)
    let normalizedRuns = document.runs.map { run -> FlashStatusTextSegment in
      guard run.text.utf8.contains(10) || run.text.utf8.contains(13) else { return run }
      var copy = run
      copy.text = normalizedTemplate(run.text)
      return copy
    }
    return (StatusFormatDocument(runs: normalizedRuns), result.jobs, result.dependencies)
  }

  static func evaluate(
    template: FlashStatusBarTemplate,
    popupTemplates: [String: FlashStatusBarTemplate] = [:],
    context: FlashStatusBarContext,
    dynamicValues: [String: String] = [:],
    jobValues: [String: String] = [:],
    terminalPopupNames: Set<String> = [],
    nativeContext: StatusFormatContext? = nil,
    popupCache: PopupEvaluationCache? = nil,
    visiblePopupNames: Set<String>? = nil,
    shownPopupNames: Set<String>? = nil,
    cachedClosedPopups: [String: (runs: [FlashStatusTextSegment], serialized: String)]? = nil
  ) -> (
    model: FlashStatusBarModel, jobs: [StatusFormatJobRequest], sources: Set<String>,
    clock: StatusFormatTimeResolution?, dependencies: StatusFormatDependencies,
    shown: StatusFormatDependencies
  ) {
    let native =
      nativeContext ?? formatContext(context, dynamicValues: dynamicValues, jobValues: jobValues)
    let bar = evaluateBarDocument(template, native: native)
    var popups: [String: [FlashStatusTextSegment]] = [:]
    var popupTexts: [String: String] = [:]
    var jobs = bar.jobs
    // Memoization dependencies: the visible bar + any currently shown popups
    // (never closed popups, so a closed `[popup.date]` never invalidates the
    // bar memo or forces evaluation every second).
    var dependencies = bar.dependencies
    var clockDependencies = bar.dependencies
    var shownDependencies = bar.dependencies
    var closedSources: Set<String> = []
    for name in popupTemplates.keys.sorted() {
      guard let popup = popupTemplates[name] else { continue }
      let isShown = shownPopupNames?.contains(name) ?? true
      let isLive = visiblePopupNames?.contains(name) ?? true
      if !isShown {
        // Closed popup: derive static source/job requirements from its compiled
        // program without evaluating the template or touching `bar.memo`.
        closedSources.formUnion(Self.requirements(of: popup.program.dependencies).sources)
        jobs.append(contentsOf: popup.program.staticJobRequests())
        if let cached = cachedClosedPopups?[name] {
          popups[name] = cached.runs
          popupTexts[name] = cached.serialized
        } else {
          popups[name] = []
          popupTexts[name] = ""
        }
        continue
      }
      let evaluated = evaluatePopup(popup, name: name, native: native, popupCache: popupCache)
      jobs.append(contentsOf: evaluated.jobs)
      shownDependencies.formUnion(evaluated.dependencies)
      if isLive {
        clockDependencies.formUnion(evaluated.dependencies)
        dependencies.formUnion(evaluated.dependencies)
      } else {
        // A shown-but-frozen (pinned/standalone) popup observes values/options/jobs
        // (for `awaitValues`), but does not wake or invalidate on clock ticks.
        dependencies.values.formUnion(evaluated.dependencies.values)
        dependencies.options.formUnion(evaluated.dependencies.options)
        dependencies.containsJobs = dependencies.containsJobs || evaluated.dependencies.containsJobs
      }
      popups[name] = evaluated.runs
      popupTexts[name] = evaluated.serialized
    }
    for name in terminalPopupNames {
      popups[name] = []
      popupTexts[name] = ""
    }
    let sources = Self.requirements(of: dependencies).sources.union(closedSources)
    let clock = Self.requirements(of: clockDependencies).clock
    return (
      FlashStatusBarModel(
        appText: "", modeText: "", rightText: "",
        popupTexts: popupTexts,
        popupDocuments: popups,
        document: bar.document,
        visiblePopupNames: shownPopupNames),
      jobs, sources, clock, dependencies, shownDependencies
    )
  }

  /// One template evaluated as a free-standing document — a named popup or a
  /// desktop widget — rather than the bar's three lanes. `native` is the
  /// surface's context, so the caller's memo captures exactly what this
  /// evaluation read.
  static func evaluateDocument(
    _ template: FlashStatusBarTemplate, native: StatusFormatContext,
    lineBreaksResetAlignment: Bool = false
  ) -> (
    runs: [FlashStatusTextSegment], jobs: [StatusFormatJobRequest],
    dependencies: StatusFormatDependencies
  ) {
    let expanded = template.program.evaluate(native, expandTime: true)
    return (
      StatusFormatDocument.parse(expanded, lineBreaksResetAlignment: lineBreaksResetAlignment)
        .runs, expanded.jobs, expanded.dependencies
    )
  }

  /// What a surface's evaluation asks of the controller: the named sources
  /// it reads (a value or its history) and the finest time unit it shows,
  /// whose boundaries its clock ticks on (nil: no clock).
  static func requirements(of dependencies: StatusFormatDependencies) -> (
    sources: Set<String>, clock: StatusFormatTimeResolution?
  ) {
    var sources = Set<String>()
    for value in dependencies.values {
      for prefix in ["flash.source.", "flash.history."] where value.hasPrefix(prefix) {
        sources.insert(String(value.dropFirst(prefix.count)))
      }
    }
    var clock = dependencies
    // The calendar's analog second hand moves even though its numeric time is HH:MM.
    if dependencies.values.contains("flash.date") { clock.noteTime(.minute) }
    if dependencies.values.contains("flash.calendar") { clock.noteTime(.second) }
    return (sources, clock.timeResolution)
  }

  /// A popup body without the blank lines at its edges.
  static func trimmedPopupRuns(_ runs: [FlashStatusTextSegment]) -> [FlashStatusTextSegment] {
    var runs = runs
    while let first = runs.first, first.text.trimmingCharacters(in: .newlines).isEmpty {
      runs.removeFirst()
    }
    while let last = runs.last, last.text.trimmingCharacters(in: .newlines).isEmpty {
      runs.removeLast()
    }
    if !runs.isEmpty {
      while runs[0].text.first?.isNewline == true { runs[0].text.removeFirst() }
      while runs[runs.count - 1].text.last?.isNewline == true {
        runs[runs.count - 1].text.removeLast()
      }
    }
    return runs
  }

  /// The bar is one line: its drawn text drops every newline and carriage
  /// return, whether the template or an expanded value wrote it.
  static func normalizedTemplate(_ raw: String) -> String {
    guard raw.utf8.contains(10) || raw.utf8.contains(13) else { return raw }
    return raw.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
  }

  /// Text another app controls, as a literal: `#` doubled, since the status
  /// language reads `##` as one `#`, so it can never open a style marker.
  static func escapedLiteral(_ text: String) -> String {
    guard text.utf8.contains(35) else { return text }
    return text.replacingOccurrences(of: "#", with: "##")
  }

  static func sdkValue(for token: String) -> FlashStatusBarSDKValue? {
    switch token {
    case "flash.mode": return .modeLabel
    case "flash.secure_input": return .secureInput
    case "flash.dictation": return .dictation
    case "flash.dictation_state": return .dictationState
    case "flash.focused_app_name": return .focusedAppName
    case "flash.focused_app_bundle_id": return .focusedAppBundleID
    case "flash.date": return .date
    case "flash.calendar": return .calendar
    case "host": return .host
    case "host_short": return .hostShort
    case "user": return .user
    case "uid": return .uid
    case "pid": return .pid
    default: return nil
    }
  }

  /// Parses an aggregate plugin-health token (`flash.plugins.*`).
  static func pluginAggregateValue(for token: String) -> FlashStatusBarPluginValue? {
    guard token.hasPrefix("flash.plugins.") else { return nil }
    switch token.dropFirst("flash.plugins.".count) {
    case "loaded_count": return .loadedCount
    case "ready_count": return .readyCount
    case "error_count": return .errorCount
    case "errors": return .errors
    case "spawn_ms": return .spawnMs
    case "spawn_id": return .spawnID
    default: return nil
    }
  }

  /// Parses a unified plugin status segment token (`flash.<plugin_id>.<segment>`),
  /// excluding every host-reserved namespace (`source`, `history`, `otel`,
  /// `widget`, `plugins`, `plugin`) and 1-segment Core SDK values.
  static func pluginSegment(for token: String) -> (pluginID: String, segment: String)? {
    guard token.hasPrefix("flash."), sdkValue(for: token) == nil else { return nil }
    let rest = token.dropFirst("flash.".count)
    guard let firstDot = rest.firstIndex(of: "."),
      let lastDot = rest.lastIndex(of: "."),
      firstDot != rest.startIndex,
      rest.index(after: lastDot) < rest.endIndex
    else { return nil }
    let firstNamespace = String(rest[..<firstDot])
    guard !NamespaceLedger.reservedStatusNamespaces.contains(firstNamespace) else { return nil }
    let pluginID = String(rest[..<lastDot])
    let segment = String(rest[rest.index(after: lastDot)...])
    guard !pluginID.isEmpty, !segment.isEmpty else { return nil }
    return (pluginID: pluginID, segment: segment)
  }

  static func formatContext(
    _ context: FlashStatusBarContext, dynamicValues: [String: String] = [:],
    jobValues: [String: String] = [:],
    environment: FlashProcessEnvironment = .shared
  ) -> StatusFormatContext {
    var native = StatusFormatContext()
    native.now = context.now
    native.timeZone = context.calendar.timeZone
    // Resolve environment variables lazily instead of copying the full login
    // environment dictionary on every tick.
    native.environmentResolver = { [environment] key in environment.environment[key] }
    // Compute `flash.calendar` and `flash.date` lazily only when an evaluated
    // template actually references them.
    let now = context.now
    let calendar = context.calendar
    let locale = context.locale
    native.valueResolver = { key in
      switch key {
      case "flash.calendar":
        return FlashStatusBarRenderer.calendarText(now: now, timeZone: calendar.timeZone)
      case "flash.date":
        return FlashStatusBarRenderer.dateText(now: now, calendar: calendar, locale: locale)
      default:
        return nil
      }
    }
    native.jobs = jobValues
    let host = context.hostName.trimmed
    let focusedName = context.focusedAppName.trimmed
    let focusedBundle = context.focusedAppBundleID.trimmed
    var loadedCount = 0
    var readyCount = 0
    var errorIDs: [String] = []
    var latestSpawnID: String?
    var latestSpawnMs: Double = 0
    var latestSpawnAt: UInt64?
    var segmentCount = 0
    for plugin in context.pluginStatuses {
      if plugin.state != "failed" { loadedCount += 1 }
      if plugin.state == "running" || plugin.state == "manifest_only" { readyCount += 1 }
      if plugin.hasError { errorIDs.append(plugin.id) }
      if let spawn = plugin.lastSpawn, latestSpawnAt == nil || spawn.at > latestSpawnAt! {
        latestSpawnID = plugin.id
        latestSpawnMs = spawn.milliseconds
        latestSpawnAt = spawn.at
      }
      segmentCount += plugin.statusSegments.count
    }
    var values: [String: String] = Dictionary(
      minimumCapacity: 16 + segmentCount + dynamicValues.count)
    values["flash.mode"] = context.modeLabel.trimmed
    values["flash.secure_input"] = context.secureInput ? "1" : ""
    values["flash.dictation"] = context.dictation
    values["flash.dictation_state"] = context.dictationState
    // An app names itself: text, never a style, a link or a click range.
    values["flash.focused_app_name"] = escapedLiteral(
      focusedName.isEmpty ? focusedBundle : focusedName)
    values["flash.focused_app_bundle_id"] = escapedLiteral(focusedBundle)
    values["host"] = host
    values["host_short"] = host.split(separator: ".").first.map(String.init) ?? host
    values["user"] = context.userName.trimmed
    values["uid"] = String(context.userID)
    values["pid"] = String(context.processID)
    values["flash.plugins.loaded_count"] = String(loadedCount)
    values["flash.plugins.ready_count"] = String(readyCount)
    values["flash.plugins.error_count"] = String(errorIDs.count)
    values["flash.plugins.errors"] =
      errorIDs.isEmpty ? "" : errorIDs.sorted().joined(separator: ", ")
    // The most recent launch across plugins; unknown until one spawned.
    if let id = latestSpawnID {
      values["flash.plugins.spawn_ms"] = String(Int(latestSpawnMs.rounded()))
      values["flash.plugins.spawn_id"] = id
    }
    for plugin in context.pluginStatuses {
      for (name, segment) in plugin.statusSegments {
        // The controller resolves carousels to their visible line before
        // building the context; an unresolved one shows its first line.
        let value: String
        switch segment {
        case .text(let text): value = text
        case .carousel(let prefix, let lines, _):
          value = PluginStatusSegment.carouselLine(
            key: StatusCycleKey.plugin(plugin.id, segment: name), prefix: prefix,
            line: lines.first ?? "")
        }
        values["flash.\(plugin.id).\(name)"] = value
      }
    }
    for (key, value) in dynamicValues {
      values[key.hasPrefix("flash.") ? key : "flash.source.\(key)"] = value
    }
    native.values = values
    return native
  }
}

enum FlashStatusBarRenderer {
  /// Shared formatter — allocating a DateFormatter per publish is the kind
  /// of avoidable churn a once-a-minute clock doesn't deserve. Reconfigured
  /// per call (cheap) because tests pass custom calendars/locales; safe
  /// because every production caller sits on the controller's single serial
  /// queue.
  private static let dateFormatter = DateFormatter()
  private struct FormatCaches: Sendable {
    var calendar: (second: Int, zone: String, text: String)?
    var dateText: (minute: Int, calendar: Calendar, locale: Locale, text: String)?
  }
  private static let formatCaches = OSAllocatedUnfairLock(initialState: FormatCaches())

  /// One document per second and timezone; the absolute second distinguishes
  /// the repeated hour when daylight saving ends, and the offset catches transitions.
  static func calendarText(now: Date, timeZone: TimeZone) -> String {
    let second = Int(floor(now.timeIntervalSince1970))
    let zone = "\(timeZone.identifier)\(timeZone.secondsFromGMT(for: now))"
    if let text = formatCaches.withLock({ state -> String? in
      guard let cached = state.calendar, cached.zone == zone, cached.second == second else {
        return nil
      }
      return cached.text
    }) {
      return text
    }
    let text = CalendarStatusDocument.render(now: now, timeZone: timeZone)
    formatCaches.withLock { $0.calendar = (second, zone, text) }
    return text
  }

  static func dateText(
    now: Date,
    calendar: Calendar = .current,
    locale: Locale = Locale(identifier: "en_US_POSIX")
  ) -> String {
    let minute = Int((now.timeIntervalSince1970 / 60).rounded(.down))
    if let text = formatCaches.withLock({ state -> String? in
      guard let cached = state.dateText, cached.minute == minute, cached.calendar == calendar,
        cached.locale == locale
      else { return nil }
      return cached.text
    }) {
      return text
    }
    let formatter = Self.dateFormatter
    formatter.calendar = calendar
    formatter.locale = locale
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = "EEE MMM d HH:mm"
    let text = formatter.string(from: now)
    formatCaches.withLock { $0.dateText = (minute, calendar, locale, text) }
    return text
  }

  static func segments(
    from raw: String,
    defaultForeground: FlashStatusTextColor = .defaultForeground
  ) -> [FlashStatusTextSegment] {
    StatusFormatDocument.parse(raw, defaultForeground: defaultForeground).runs
      .filter { !$0.isStyleBoundary }.map { run in
        var run = run
        run.origin = nil
        return run
      }
  }

  /// Pseudo-scheme carrying a `#[range=user|<name>]` click span through the
  /// URL-typed rect plumbing (click windows + `f` hints). Consumers branch
  /// on the scheme and dispatch the named `[statusbar.click]` action instead
  /// of opening it.
  static let rangeActionScheme = "flash-statusbar-action"

  static func rangeActionURL(name: String) -> URL? {
    var components = URLComponents()
    components.scheme = rangeActionScheme
    components.host = name.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
    return components.url
  }

  static func rangeActionName(from url: URL) -> String? {
    guard url.scheme == rangeActionScheme else { return nil }
    return url.host?.removingPercentEncoding ?? url.host
  }

  static func popupRuns(from raw: String, font: NSFont, popupTexts: [String: String])
    -> (runs: [FlashStatusPopupRun], totalWidth: CGFloat)
  {
    popupRuns(from: segments(from: raw), font: font, popupTexts: popupTexts)
  }

  /// Measure named hover-popup spans using the same attributed runs and
  /// alignment geometry as links. Undefined/empty popup names are passive.
  static func popupRuns(
    from segments: [FlashStatusTextSegment],
    font: NSFont,
    popupTexts: [String: String]
  ) -> (runs: [FlashStatusPopupRun], totalWidth: CGFloat) {
    var runs: [FlashStatusPopupRun] = []
    var x: CGFloat = 0
    for segment in segments {
      let width = attributedSegment(segment, font: font).size().width
      if let name = segment.popup,
        let content = segment.popupContent ?? popupTexts[name]
      {
        if var last = runs.last, last.name == name, last.content == content,
          abs(last.xOffset + last.width - x) < 0.5
        {
          last.width += width
          if last.link == nil { last.link = segment.link }
          runs[runs.count - 1] = last
        } else {
          runs.append(
            FlashStatusPopupRun(
              xOffset: x, width: width, name: name, content: content,
              document: segment.popupContent.map {
                StatusFormatDocument.parse($0, origin: .init("popup.\(name)")).runs
              },
              link: segment.link))
        }
      }
      x += width
    }
    return (runs, x)
  }

  /// A repeating render-server opacity animation reproducing
  /// `effectAlphaMultiplier`'s curve for the given flags — the pure
  /// function stays the single oracle (the keyframes are sampled from it).
  /// `beginTime` is anchored to the period grid of the shared layer clock,
  /// so every span on every bar animates in phase no matter when it was
  /// (re-)armed.
  static func effectOpacityAnimation(
    blink: Bool,
    breathing: Bool,
    anchoredTo layer: CALayer
  ) -> CAKeyframeAnimation {
    let animation = CAKeyframeAnimation(keyPath: "opacity")
    let period: TimeInterval = breathing ? 10 : 1
    if breathing {
      // Sample the sinusoid (and the blink square wave when combined —
      // 10 s is a whole multiple of blink's 1 s period) finely enough
      // that linear interpolation is invisible.
      let probe = FlashStatusTextSegment(
        text: "", foreground: .defaultForeground, blink: blink, breathing: true)
      let steps = blink ? 400 : 80
      animation.values = (0...steps).map { step in
        effectAlphaMultiplier(
          segment: probe, currentTime: period * TimeInterval(step) / TimeInterval(steps))
      }
      animation.calculationMode = blink ? .discrete : .linear
    } else {
      // Pure blink: tmux's half-second square wave.
      animation.values = [1.0, 0.15]
      animation.keyTimes = [0, 0.5]
      animation.calculationMode = .discrete
    }
    animation.duration = period
    animation.repeatCount = .infinity
    animation.isRemovedOnCompletion = false
    let now = layer.convertTime(CACurrentMediaTime(), from: nil)
    animation.beginTime = now - now.truncatingRemainder(dividingBy: period)
    return animation
  }

  static func attributedSegment(
    _ segment: FlashStatusTextSegment,
    font: NSFont,
    currentTime: TimeInterval = 0,
    foregroundColor: NSColor? = nil
  ) -> NSAttributedString {
    // tmux's `reverse` swaps fg + bg; mirror that so `#[reverse]…#[noreverse]`
    // matches what the user expects.
    let foreground =
      segment.reverse ? segment.background : segment.foreground
    let background =
      segment.reverse ? segment.foreground : segment.background
    let fg = foregroundColor ?? nsColor(for: foreground)
    let bg =
      segment.background == .defaultBackground && !segment.reverse
      ? nil : nsColor(for: background)
    // Dim ~ tmux's reduced-intensity attribute; render at 60% alpha on the
    // foreground colour. We can't dim a bg fill the same way, so leave bg
    // alone for dim.
    let baseDim: CGFloat = segment.dim ? 0.6 : 1.0
    let effectAlpha = effectAlphaMultiplier(segment: segment, currentTime: currentTime)
    let finalAlpha = segment.hidden ? 0 : baseDim * effectAlpha
    let dimmedFg = finalAlpha < 0.999 ? fg.withAlphaComponent(finalAlpha) : fg
    let segmentFont: NSFont
    if segment.bold && segment.italics {
      segmentFont = nsFontFor(font, traits: [.boldFontMask, .italicFontMask])
    } else if segment.bold {
      segmentFont = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .bold)
    } else if segment.italics {
      segmentFont = nsFontFor(font, traits: [.italicFontMask])
    } else {
      segmentFont = font
    }
    var attrs: [NSAttributedString.Key: Any] = [
      .font: segmentFont,
      .foregroundColor: dimmedFg,
    ]
    if let bg { attrs[.backgroundColor] = bg }
    if segment.underline, segment.underlineStyle != .curly {
      let underline: NSUnderlineStyle
      switch segment.underlineStyle {
      case .single, .curly: underline = .single
      case .double: underline = .double
      case .dotted: underline = [.single, .patternDot]
      case .dashed: underline = [.single, .patternDash]
      }
      attrs[.underlineStyle] = underline.rawValue
      attrs[.underlineColor] =
        segment.underlineColor == .defaultForeground
        ? dimmedFg : nsColor(for: segment.underlineColor)
    }
    if segment.strikethrough { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
    return NSAttributedString(string: segment.text, attributes: attrs)
  }

  static func nsColor(for color: FlashStatusTextColor) -> NSColor {
    FlashStatusTextColor.nsColor(color)
  }

  /// Pure function so tests can pin a specific time and verify the
  /// curve. Pass `currentTime = 0` (the default for `attributedSegment`)
  /// to disable animation entirely — handy for static snapshot tests
  /// that don't want flapping alpha values.
  static func effectAlphaMultiplier(
    segment: FlashStatusTextSegment,
    currentTime: TimeInterval
  ) -> CGFloat {
    // The slowest motion happens at the peak and trough (sine has zero
    // derivative there), matching the pause between inhale and exhale.
    var alpha: CGFloat = 1.0
    if segment.breathing {
      // 10 s cycle — well under a baseline meditation breath (~6 s) so
      // the chip never feels like it's *signalling*, just sitting
      // there alive. Alpha rides [0.76, 1.0] — a slightly stronger 24 %
      // swing that remains peripheral. Knobs tunable here in one place.
      let period: TimeInterval = 10.0
      let phase = (currentTime.truncatingRemainder(dividingBy: period)) / period
      let sine = sin(phase * 2 * .pi)
      let low: CGFloat = 0.76
      let high: CGFloat = 1.0
      let mid = (low + high) / 2
      let halfRange = (high - low) / 2
      alpha *= mid + halfRange * CGFloat(sine)
    }
    if segment.blink {
      // Square wave, 1 s period (0.5 s on / 0.5 s off). Tmux's blink
      // attribute is approximately this cadence on terminals that honor
      // it, so the muscle memory carries over.
      let period: TimeInterval = 1.0
      let phase = currentTime.truncatingRemainder(dividingBy: period) / period
      alpha *= phase < 0.5 ? 1.0 : 0.15
    }
    return alpha
  }

  private static func nsFontFor(_ font: NSFont, traits: NSFontTraitMask) -> NSFont {
    let manager = NSFontManager.shared
    return manager.convert(font, toHaveTrait: traits)
  }

}

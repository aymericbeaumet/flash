import AppKit
import os

extension FlashStatusTextColor {
  static func validated(_ raw: String) -> FlashStatusTextColor? {
    let word = raw.lowercased()
    if word == "default" || word == "terminal" { return .defaultForeground }
    if word == "label" { return .label }
    if let index = StatusFormatPalette.index(word) { return .palette(UInt8(index)) }
    if let rgb = StatusFormatPalette.rgb(word) { return .rgb(rgb) }
    return nil
  }

  static func parse(_ raw: String) -> FlashStatusTextColor {
    validated(raw) ?? .defaultForeground
  }

  /// Flash supplies terminal defaults; explicit colours use the native palette.
  /// Colours are immutable, so each distinct value is made once: the run
  /// renderer asks for every visible run's colours on every tick.
  static func nsColor(_ color: FlashStatusTextColor) -> NSColor {
    switch color {
    case .defaultForeground:
      return OverlayPanel.tmuxGrey245
    case .defaultBackground:
      return OverlayPanel.nordPolarNight0
    case .rgb, .label, .palette:
      return colourCache.withLock { cache in
        if let cached = cache.ns[color] { return cached }
        let made = makeNSColor(color)
        cache.ns[color] = made
        return made
      }
    }
  }

  /// `nsColor(color).cgColor`, cached with it. Defaults bypass the lock.
  static func cgColor(_ color: FlashStatusTextColor) -> CGColor {
    switch color {
    case .defaultForeground:
      return defaultForegroundCG
    case .defaultBackground:
      return defaultBackgroundCG
    case .rgb, .label, .palette:
      return colourCache.withLock { cache in
        if let cached = cache.cg[color] { return cached }
        let nsColor =
          cache.ns[color]
          ?? {
            let made = makeNSColor(color)
            cache.ns[color] = made
            return made
          }()
        let made = nsColor.cgColor
        cache.cg[color] = made
        return made
      }
    }
  }

  /// Foreground `CGColor`, applying tmux's 60% dim alpha when `dim` is set,
  /// without allocating a transient `NSColor` per painted run.
  static func cgColor(_ color: FlashStatusTextColor, dim: Bool) -> CGColor {
    guard dim else { return cgColor(color) }
    switch color {
    case .defaultForeground:
      return defaultForegroundDimCG
    case .defaultBackground:
      return defaultBackgroundDimCG
    case .rgb, .label, .palette:
      return colourCache.withLock { cache in
        if let cached = cache.dimCG[color] { return cached }
        let nsColor =
          cache.ns[color]
          ?? {
            let made = makeNSColor(color)
            cache.ns[color] = made
            return made
          }()
        let made = nsColor.withAlphaComponent(0.6).cgColor
        cache.dimCG[color] = made
        return made
      }
    }
  }

  private struct ColourCache: @unchecked Sendable {
    var ns: [FlashStatusTextColor: NSColor] = [:]
    var cg: [FlashStatusTextColor: CGColor] = [:]
    var dimCG: [FlashStatusTextColor: CGColor] = [:]
  }

  private static let defaultForegroundCG = OverlayPanel.tmuxGrey245.cgColor
  private static let defaultBackgroundCG = OverlayPanel.nordPolarNight0.cgColor
  private static let defaultForegroundDimCG =
    OverlayPanel.tmuxGrey245.withAlphaComponent(0.6).cgColor
  private static let defaultBackgroundDimCG =
    OverlayPanel.nordPolarNight0.withAlphaComponent(0.6).cgColor
  private static let colourCache = OSAllocatedUnfairLock(initialState: ColourCache())

  private static func makeNSColor(_ color: FlashStatusTextColor) -> NSColor {
    switch color {
    case .defaultForeground:
      return OverlayPanel.tmuxGrey245
    case .defaultBackground:
      return OverlayPanel.nordPolarNight0
    case .rgb(let value):
      return NSColor(
        calibratedRed: CGFloat((value >> 16) & 0xFF) / 255,
        green: CGFloat((value >> 8) & 0xFF) / 255,
        blue: CGFloat(value & 0xFF) / 255,
        alpha: 1)
    case .label:
      return makeNSColor(.rgb(0xEBCB8B))
    case .palette(let n):
      return Self.xterm(n)
    }
  }

  /// Plain xterm-256: 16 ANSI entries, a 6×6×6 colour cube, 24 greys.
  static func xterm(_ n: UInt8) -> NSColor {
    let rgb = StatusFormatPalette.rgb(index: Int(n)) ?? 0
    return NSColor(
      calibratedRed: CGFloat((rgb >> 16) & 255) / 255,
      green: CGFloat((rgb >> 8) & 255) / 255,
      blue: CGFloat(rgb & 255) / 255, alpha: 1)
  }
}

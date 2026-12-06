import AppKit
import QuartzCore

/// Nord palette + the mode-badge palettes derived from it. Owns the
/// `ModeBadgePalette` value type, the static NSColor + CGColor
/// constants, and the per-style palette factory.
///
/// Pre-bakes CGColors at type-init so the per-render path doesn't pay
/// the NSColor → CGColor conversion. The render path (`configureModeBadge`,
/// `configureCommandPrompt`, `configureCandidateFinderResults`) reads
/// only the `*CG` variants.
extension OverlayPanel {
  struct ModeBadgePalette {
    var topCG: CGColor
    var bottomCG: CGColor
    var foregroundCG: CGColor
    var borderCG: CGColor
  }

  nonisolated static let nordPolarNight0 = NSColor(
    calibratedRed: 0.18, green: 0.20, blue: 0.25, alpha: 1)
  static let nordSnowStorm0 = NSColor(calibratedRed: 0.85, green: 0.87, blue: 0.91, alpha: 1)
  static let nordSnowStorm1 = NSColor(calibratedRed: 0.90, green: 0.91, blue: 0.94, alpha: 1)
  static let nordSnowStorm2 = NSColor(calibratedRed: 0.93, green: 0.94, blue: 0.96, alpha: 1)
  static let nordFrost2 = NSColor(calibratedRed: 0.53, green: 0.75, blue: 0.82, alpha: 1)
  static let nordAuroraGreen = NSColor(calibratedRed: 0.64, green: 0.75, blue: 0.55, alpha: 1)
  static let nordAuroraYellow = NSColor(calibratedRed: 0.92, green: 0.80, blue: 0.55, alpha: 1)
  static let nordAuroraPurple = NSColor(calibratedRed: 0.71, green: 0.56, blue: 0.68, alpha: 1)
  /// A clearer violet than command's dusty mauve, so the momentary HYPER
  /// pill reads as purple on its own.
  static let hyperPurple = NSColor(calibratedRed: 0.62, green: 0.42, blue: 0.89, alpha: 1)
  static let nordAuroraRed = NSColor(calibratedRed: 0.75, green: 0.38, blue: 0.42, alpha: 1)
  /// Nord's aurora orange accents the HOLD badge against NORMAL's green.
  static let nordAuroraOrange = NSColor(calibratedRed: 0.82, green: 0.53, blue: 0.44, alpha: 1)
  nonisolated static let tmuxGrey245 = NSColor(calibratedWhite: 0.54, alpha: 1)

  static let nordPolarNight0CG = nordPolarNight0.cgColor
  static let nordSnowStorm1CG = nordSnowStorm1.cgColor
  static let nordSnowStorm2CG = nordSnowStorm2.cgColor
  static let nordFrost2CG = nordFrost2.cgColor
  static let nordAuroraGreenCG = nordAuroraGreen.cgColor
  static let nordAuroraYellowCG = nordAuroraYellow.cgColor
  static let nordAuroraPurpleCG = nordAuroraPurple.cgColor
  static let hyperPurpleCG = hyperPurple.cgColor
  static let nordAuroraOrangeCG = nordAuroraOrange.cgColor
  static let nordAuroraRedCG = nordAuroraRed.cgColor
  /// Hairline drawn along the bottom edge of the status bar so it separates
  /// from the window beneath without a shadow.
  static let statusBarHairlineCG = NSColor(calibratedWhite: 1, alpha: 0.07).cgColor
  /// Wash drawn behind the hovered link or popup segment. Faint enough to
  /// read as a hint rather than a selection: the bar is a glance surface, and
  /// a hovered span is often most of a lane.
  static let statusBarHoverHighlightCG = NSColor(calibratedWhite: 1, alpha: 0.045).cgColor

  /// A lighter tint of a palette colour for the top of a vertical gradient.
  static func lifted(_ color: NSColor, by fraction: CGFloat) -> NSColor {
    color.blended(withFraction: fraction, of: .white) ?? color
  }
  /// A darker shade of a palette colour; the centre notch is the bar fill
  /// sunk by `statusBarNotchSink` so it reads as a recess, not a panel.
  static func sunken(_ color: NSColor, by fraction: CGFloat) -> NSColor {
    color.blended(withFraction: fraction, of: .black) ?? color
  }
  static let statusBarNotchSink: CGFloat = 0.06
  /// Faint outline for the NORMAL-mode pill. The normal pill is dark-on-dark
  /// (same fill as the bar) so without a border it has no visible edge — a
  /// 1px, low-alpha white hairline reads as a subtle frame around it.
  static let statusModeNormalBorderCG = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor

  // Pills read as slightly lit from above: the top of each gradient is a
  // lifted tint of the base colour, the bottom the base colour itself.
  static let insertPalette = ModeBadgePalette(
    topCG: lifted(nordFrost2, by: 0.12).cgColor,
    bottomCG: nordFrost2CG,
    foregroundCG: nordPolarNight0CG,
    borderCG: nordAuroraYellowCG)
  static let normalPalette = ModeBadgePalette(
    topCG: lifted(nordPolarNight0, by: 0.08).cgColor,
    bottomCG: nordPolarNight0CG,
    foregroundCG: nordAuroraGreenCG,
    borderCG: nordAuroraYellowCG)
  static let commandPaletteValue = ModeBadgePalette(
    topCG: lifted(nordAuroraPurple, by: 0.12).cgColor,
    bottomCG: nordAuroraPurpleCG,
    foregroundCG: nordPolarNight0CG,
    borderCG: nordAuroraYellowCG)
  static let hyperPalette = ModeBadgePalette(
    topCG: lifted(hyperPurple, by: 0.14).cgColor,
    bottomCG: hyperPurpleCG,
    foregroundCG: nordPolarNight0CG,
    borderCG: nordAuroraYellowCG)
  static let holdPalette = ModeBadgePalette(
    topCG: lifted(nordAuroraYellow, by: 0.12).cgColor,
    bottomCG: nordAuroraYellowCG,
    foregroundCG: nordPolarNight0CG,
    borderCG: nordAuroraOrangeCG)
  static let visualPalette = ModeBadgePalette(
    topCG: lifted(nordAuroraRed, by: 0.12).cgColor,
    bottomCG: nordAuroraRedCG,
    foregroundCG: nordPolarNight0CG,
    borderCG: nordAuroraYellowCG)
  static let layerPalette = ModeBadgePalette(
    topCG: lifted(nordAuroraOrange, by: 0.12).cgColor,
    bottomCG: nordAuroraOrangeCG,
    foregroundCG: nordPolarNight0CG,
    borderCG: nordAuroraYellowCG)
  static let commandInputPaletteValue = ModeBadgePalette(
    topCG: nordPolarNight0CG,
    bottomCG: nordPolarNight0CG,
    foregroundCG: nordSnowStorm2CG,
    borderCG: nordAuroraPurpleCG)

  func modeBadgePalette() -> ModeBadgePalette {
    switch modeSurface.style {
    case .insert: return Self.insertPalette
    case .normal: return Self.normalPalette
    case .command: return Self.commandPaletteValue
    case .hyper: return Self.hyperPalette
    case .hold: return Self.holdPalette
    case .visual: return Self.visualPalette
    case .layer: return Self.layerPalette
    }
  }

  func commandInputPalette() -> ModeBadgePalette { Self.commandInputPaletteValue }
}

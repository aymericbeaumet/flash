import Foundation

/// Which side of a threshold is bad: `above` for usage, `below` for charge.
enum MonitorDirection: String, Equatable, CaseIterable {
  case above
  case below
}

/// The bounds a monitor's `run` (and `[startup] timeout`) get when unset.
enum MonitorRunDefaults {
  /// The whole run, every step included.
  static let timeoutSeconds = 600
  static let timeoutRange = 1...86_400
  /// Up to a week between two runs.
  static let cooldownRange = 0...604_800
}

/// The device a `[monitors.<name>] usb` table names. Validation and config
/// serialization stay in core; matching against live `core:usb.*` payloads runs
/// inside the `monitors` plugin.
struct USBDeviceFilter: Equatable {
  var vendorID: Int?
  var productID: Int?
  var name: String?

  init(vendorID: Int? = nil, productID: Int? = nil, name: String? = nil) {
    self.vendorID = vendorID
    self.productID = productID
    self.name = name
  }

  /// A filter naming nothing narrows nothing; the loader rejects it.
  var isEmpty: Bool { vendorID == nil && productID == nil && name == nil }
}

/// Demand-gating view of an enabled event monitor so core OS event sources
/// (`UserIdleMonitor`, `ClockMinuteMonitor`, `USBDeviceMonitor`,
/// `SystemEventObservers`) only start when a monitor actually subscribes.
struct EventMonitorWatch: Equatable {
  var patterns: [PluginPattern]
  var idleSeconds: Int = IdleWatch.defaultSeconds
  var clockTimes: Set<ClockTime> = []

  func listens(to name: String) -> Bool {
    patterns.contains { $0.matches(name) }
  }

  var listensToIdle: Bool {
    listens(to: HostEvent.userIdle.rawValue) || listens(to: HostEvent.userActive.rawValue)
  }

  var listensToClock: Bool {
    !clockTimes.isEmpty && listens(to: HostEvent.clockMinute.rawValue)
  }
}

/// Status-template observation registration handed to `StatusBarController` for
/// one enabled value monitor so referenced plugin segments, OTLP keys, and `#()`
/// jobs stay live while the monitor is enabled.
struct MonitorWatchSpec: Equatable {
  var templates: [FlashStatusBarTemplate]
  var intervalSeconds: TimeInterval = 60

  /// Plugin id -> the status segments these templates read.
  var pluginSegments: [String: Set<String>] {
    var segments: [String: Set<String>] = [:]
    for template in templates {
      for token in template.program.dependencies.values {
        guard let parsed = FlashStatusBarTemplateEngine.pluginSegment(for: token) else { continue }
        segments[parsed.pluginID, default: []].insert(parsed.segment)
      }
    }
    return segments
  }
}

enum MonitorDisplayText {
  /// `disk_full` reads `Disk full`.
  static func displayName(_ id: String) -> String {
    let words = id.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
    return words.prefix(1).uppercased() + words.dropFirst()
  }

  /// The drawn text of expanded runs, without styles or leading/trailing whitespace.
  static func plainText(_ runs: [FlashStatusTextSegment]) -> String {
    runs.filter { !$0.isStyleBoundary }.map(\.text).joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

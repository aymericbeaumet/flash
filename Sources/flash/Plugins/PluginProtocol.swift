import Foundation

/// Host-side view of the Protocol v1 wire contract, delegating every shared
/// constant to the generated `ProtocolV1` enum (`protocol/v1.json`).
enum PluginProtocol {
  static let version = ProtocolV1.version

  // MARK: - Deadlines (milliseconds)

  static let startupDeadlineMs = ProtocolV1.DeadlinesMs.startup
  static let queryDeadlineMs = ProtocolV1.DeadlinesMs.query
  static let hintsDeadlineMs = ProtocolV1.DeadlinesMs.hints
  static let textGridDeadlineMs = ProtocolV1.DeadlinesMs.textGrid
  static let searchDeadlineMs = ProtocolV1.DeadlinesMs.search
  /// How often a plugin's live-catalog changes pull a flashlight query again.
  static let changedMinIntervalMs = 500
  static let performDeadlineMs = ProtocolV1.DeadlinesMs.perform
  static let pingDeadlineMs = ProtocolV1.DeadlinesMs.ping
  static let idleBeforePingMs = ProtocolV1.DeadlinesMs.idleBeforePing
  static let shutdownGraceMs = ProtocolV1.DeadlinesMs.shutdownGrace
  static let snapshotDeadlineMs = ProtocolV1.DeadlinesMs.snapshot
  static let doctorDeadlineMs = ProtocolV1.DeadlinesMs.doctor

  // MARK: - Quotas (atomic rejection: any violation rejects the whole payload)

  static let maxFrameBytes = ProtocolV1.Quotas.frameBytes
  static let maxSnapshotBytes = ProtocolV1.Quotas.snapshotBytes
  static let maxCatalogRows = ProtocolV1.Quotas.catalogRows
  static let maxCatalogBytes = ProtocolV1.Quotas.catalogBytes
  static let maxIDBytes = ProtocolV1.Quotas.idBytes
  static let maxTitleBytes = ProtocolV1.Quotas.titleBytes
  static let maxURLBytes = ProtocolV1.Quotas.urlBytes
  static let maxMetadataEntries = ProtocolV1.Quotas.metadataEntries
  static let maxMetadataKeyBytes = ProtocolV1.Quotas.metadataKeyBytes
  static let maxMetadataValueBytes = ProtocolV1.Quotas.metadataValueBytes
  static let maxEffectTextBytes = ProtocolV1.Quotas.effectTextBytes
  static let maxAnswers = ProtocolV1.Quotas.answers
  static let maxAnswersBytes = ProtocolV1.Quotas.answersBytes
  static let maxAnswerFieldBytes = ProtocolV1.Quotas.answerFieldBytes
  static let maxFetchResponseBytes = ProtocolV1.Quotas.fetchResponseBytes
  static let fetchTimeoutMs = ProtocolV1.Quotas.fetchTimeoutMs
  static let fetchResponseBytesCeiling = ProtocolV1.Quotas.fetchResponseBytesMax
  static let fetchTimeoutMsCeiling = ProtocolV1.Quotas.fetchTimeoutMsMax
  static let maxTextGridDimension = ProtocolV1.Quotas.textGridDimension
  static let maxInlinePreviewBytes = ProtocolV1.Quotas.inlinePreviewBytes
  static let maxAlertTitleBytes = ProtocolV1.Quotas.alertTitleBytes
  static let maxAlertValueBytes = ProtocolV1.Quotas.alertValueBytes
  static let maxConfirmBytes = ProtocolV1.Quotas.confirmBytes
  static let maxPatchOps = ProtocolV1.Quotas.patchMaxOps
  static let maxSubRules = ProtocolV1.Quotas.subMaxRules
  static let maxPostKeysChords = ProtocolV1.Quotas.postKeysMaxChords

  // MARK: - host.ae bounds (`apple_events` in protocol/v1.json)

  static let maxAppleScriptScriptBytes = ProtocolV1.AppleEvents.scriptBytes
  static let maxAppleScriptResultBytes = ProtocolV1.AppleEvents.resultBytes
  static let appleScriptDefaultTimeoutMs = ProtocolV1.AppleEvents.defaultTimeoutMs
  static let appleScriptMaxTimeoutMs = ProtocolV1.AppleEvents.maxTimeoutMs
  static let appleScriptConcurrency = ProtocolV1.AppleEvents.concurrency

  // MARK: - Timers (`timers` in protocol/v1.json)

  struct PollPriority: Equatable {
    let name: String
    let scheduler: PollScheduler.Priority
  }

  static let pollPriorities = [
    PollPriority(name: "high", scheduler: .high),
    PollPriority(name: "normal", scheduler: .normal),
    PollPriority(name: "low", scheduler: .low),
  ]
  static let pollMinEveryMs = ProtocolV1.Timers.minEveryMs
  static let pollMaxSeconds = ProtocolV1.Timers.maxSeconds
  static let pollMaxRegistrations = ProtocolV1.Timers.maxRegistrations
  static let pollMaxNameBytes = ProtocolV1.Timers.maxNameBytes

  static func schedulerPriority(for priority: ProtocolV1.TimerPriority) -> PollScheduler.Priority {
    switch priority {
    case .high: return .high
    case .normal: return .normal
    case .low: return .low
    }
  }

  // MARK: - Transport admission (per standalone plugin child)

  static let maxPendingRequests = ProtocolV1.TransportLimits.hostPendingRequests
  static let maxHostRPCs = ProtocolV1.TransportLimits.hostHostRpcs
  static let maxOutboundFrames = ProtocolV1.TransportLimits.hostOutboundFrames
  static let maxOutboundBytes = ProtocolV1.TransportLimits.hostOutboundBytes
  static let maxInboundFrames = ProtocolV1.TransportLimits.hostInboundFrames
  static let maxInboundBytes = ProtocolV1.TransportLimits.hostInboundBytes

  // MARK: - Host events

  /// Every wire `core:*` event the host delivers, in contract order.
  static let hostEvents = HostEvent.allCases.map(\.rawValue)

  /// Wire replacement events whose latest value supersedes earlier unsent ones.
  static let replacementEvents = HostEvent.allCases
    .filter(\.supersedesEarlier)
    .map(\.rawValue)
  private static let replacementEventNames = Set(replacementEvents)

  /// Coalescing key for a host event queued for a standalone plugin.
  /// `core:ax.changed` keys on `(event, pid, notification)` so distinct
  /// apps/notifications never clobber each other.
  static func coalescingKey(
    eventName name: String, pid: pid_t?, notification: String?
  ) -> String? {
    guard replacementEventNames.contains(name) else { return nil }
    guard name == HostEvent.axChanged.rawValue else {
      return name
    }
    let pidText = pid.map(String.init) ?? ""
    let notifText = notification ?? ""
    return "\(name)\u{0}\(pidText)\u{0}\(notifText)"
  }

  /// Convenience overload reading `pid` and `notification` from an event map.
  static func coalescingKey(
    eventName name: String, payload: [String: Any]
  ) -> String? {
    let pid: pid_t?
    if let direct = payload["pid"] as? pid_t {
      pid = direct
    } else if let n = payload["pid"] as? NSNumber,
      CFGetTypeID(n) != CFBooleanGetTypeID(), !CFNumberIsFloatType(n)
    {
      pid = pid_t(exactly: n.int64Value)
    } else {
      pid = nil
    }
    return coalescingKey(
      eventName: name,
      pid: pid,
      notification: payload["notification"] as? String)
  }

  // MARK: - Perform

  static let performKinds = ["resolve", "command", "navigate"]
  static let maxCommandCount = RepeatCount.max
  static let confirmablePerformKinds = ["resolve", "command"]

  // MARK: - Declared command arguments

  static let commandArgTypes = ["integer", "string", "enum", "flag"]
  static let commandArgRequiredKeys = ["name", "type"]
  static let commandArgOptionalKeys = [
    "description", "required", "positional", "min", "max", "values",
  ]
  static let maxCommandArgs = 16
  static let maxCommandArgValues = 64
  static let maxCommandArgDescriptionBytes = 256

  /// A `confirm` as the host asks it: trimmed, or nil when blank or too long.
  static func confirmPrompt(_ raw: String) -> String? {
    let prompt = raw.trimmed
    guard !prompt.isEmpty, raw.utf8.count <= maxConfirmBytes else { return nil }
    return prompt
  }

  // MARK: - Log level bridge

  static func wireLogLevel(_ level: FlashLog.Level) -> ProtocolV1.LogLevel {
    switch level {
    case .trace: return .trace
    case .debug: return .debug
    case .info: return .info
    case .warn: return .warn
    case .error, .fatal: return .error
    }
  }

  static func flashLogLevel(_ level: ProtocolV1.LogLevel) -> FlashLog.Level {
    switch level {
    case .off: return .fatal
    case .trace: return .trace
    case .debug: return .debug
    case .info: return .info
    case .warn: return .warn
    case .error: return .error
    }
  }

  // MARK: - Canonical error strings (spec-pinned EXACT text)

  static func unknownMethodError(_ method: String) -> String {
    ProtocolV1.Errors.unknownMethod.replacingOccurrences(of: "<method>", with: method)
  }

  static func unknownPluginError(_ plugin: String) -> String {
    ProtocolV1.Errors.unknownPlugin.replacingOccurrences(of: "<plugin>", with: plugin)
  }

  static let protocolMismatchErrorTemplate = ProtocolV1.Errors.protocolMismatch
  static let mountRepeatedError = ProtocolV1.Errors.mountRepeated
  static let hostClosedError = ProtocolV1.Errors.hostClosed
  static let hostCallTimeoutError = ProtocolV1.Errors.hostCallTimeout
  static let frameOverflowError = ProtocolV1.Errors.frameOverflow
  static let requestCapacityError = ProtocolV1.Errors.requestCapacity
  static let hostCallCapacityError = ProtocolV1.Errors.hostCallCapacity
  static let deadlineExceededError = ProtocolV1.Errors.deadlineExceeded
  static let cancelledError = ProtocolV1.Errors.cancelled
  static let confirmationRequiredError = ProtocolV1.Errors.confirmationRequired
  static let userRequestRequiredError = ProtocolV1.Errors.userRequestRequired

  static func capabilityDeniedError(_ capability: String) -> String {
    ProtocolV1.Errors.capabilityDenied.replacingOccurrences(of: "<capability>", with: capability)
  }
}

/// A `core:*` event the host emits, named once: an emitting site builds a
/// `PluginEvent` from a case, never from a string. Raw values match
/// `ProtocolV1.HostEvents.names` in contract order (plus native-only
/// `calendarChanged`). Poll ticks (`core:poll:<name>`) stay dynamic strings.
enum HostEvent: String, CaseIterable, Sendable {
  case appsChanged = "core:apps.changed"
  case appsLaunched = "core:apps.launched"
  case appsTerminated = "core:apps.terminated"
  case focusChanged = "core:focus.changed"
  case windowFocusChanged = "core:window.focus.changed"
  case windowsCatalog = "core:windows.catalog"
  case windowsFocused = "core:windows.focused"
  case windowsRemoved = "core:windows.removed"
  case windowsDragSettled = "core:windows.drag_settled"
  case windowsRulesChanged = "core:windows.rules_changed"
  case screensChanged = "core:screens.changed"
  /// An AX notification of an observed app; payload `{pid, notification, bundle_id?}`.
  case axChanged = "core:ax.changed"
  case configChanged = "core:config.changed"
  case powerChanged = "core:power.changed"
  case networkChanged = "core:network.changed"
  case volumesChanged = "core:volumes.changed"
  /// Host log-level threshold changed; payload `{level}`.
  case logLevelChanged = "core:log_level.changed"
  /// Native-only: calendar database changed or authorization answered.
  case calendarChanged = "core:calendar.changed"
  case clipboardChanged = "core:clipboard.changed"
  case statusObserved = "core:status.observed"
  case sessionOpened = "core:session.opened"
  case systemSlept = "core:system.slept"
  case systemWoke = "core:system.woke"
  case displaysSlept = "core:displays.slept"
  case displaysWoke = "core:displays.woke"
  case screenLocked = "core:screen.locked"
  case screenUnlocked = "core:screen.unlocked"
  case displaysChanged = "core:displays.changed"
  case spaceChanged = "core:space.changed"
  case userIdle = "core:user.idle"
  case userActive = "core:user.active"
  case usbAttached = "core:usb.attached"
  case usbDetached = "core:usb.detached"
  case clockMinute = "core:clock.minute"
  case modeChanged = "core:mode.changed"
  case hintsShown = "core:hints.shown"
  case hintsCommitted = "core:hints.committed"
  case hintsCancelled = "core:hints.cancelled"
  case monitorTriggered = "core:monitor.triggered"

  var supersedesEarlier: Bool {
    switch self {
    case .appsChanged, .focusChanged, .windowFocusChanged, .windowsCatalog, .windowsFocused,
      .windowsRulesChanged, .screensChanged, .axChanged, .configChanged, .powerChanged,
      .networkChanged, .volumesChanged, .logLevelChanged, .calendarChanged, .statusObserved,
      .spaceChanged, .modeChanged:
      return true
    case .appsLaunched, .appsTerminated, .windowsRemoved, .windowsDragSettled, .sessionOpened,
      .systemSlept, .systemWoke, .displaysSlept, .displaysWoke, .screenLocked, .screenUnlocked,
      .displaysChanged, .userIdle, .userActive, .usbAttached, .usbDetached, .clockMinute,
      .hintsShown, .hintsCommitted, .hintsCancelled, .monitorTriggered, .clipboardChanged:
      return false
    }
  }

  var isStreamed: Bool {
    switch self {
    case .appsChanged, .axChanged, .calendarChanged, .clipboardChanged, .logLevelChanged,
      .sessionOpened, .statusObserved, .windowsCatalog, .windowsFocused, .windowsRemoved,
      .windowsDragSettled, .windowsRulesChanged, .screensChanged:
      return false
    case .appsLaunched, .appsTerminated, .focusChanged, .windowFocusChanged,
      .configChanged, .powerChanged, .networkChanged, .volumesChanged, .systemSlept,
      .systemWoke, .displaysSlept, .displaysWoke, .screenLocked, .screenUnlocked,
      .displaysChanged, .spaceChanged, .userIdle, .userActive, .usbAttached, .usbDetached,
      .clockMinute, .modeChanged, .hintsShown, .hintsCommitted,
      .hintsCancelled, .monitorTriggered:
      return true
    }
  }

  /// Capability a plugin must declare to receive this host event. Events with
  /// a required capability never fan out to generic monitors or IPC clients.
  var requiredCapability: PluginCapability? {
    switch self {
    case .calendarChanged: return .calendar
    case .clipboardChanged: return .clipboardRead
    case .windowsCatalog, .windowsFocused, .windowsRemoved, .windowsDragSettled,
      .windowsRulesChanged, .screensChanged:
      return .windows
    default: return nil
    }
  }
}

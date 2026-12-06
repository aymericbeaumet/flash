import CoreGraphics
import FlashCore
import Foundation

/// One Protocol v1 plugin->host RPC, decoded directly from binary wire bytes
/// and semantically validated before any host handler runs.
enum PluginHostRequest {
  case open(OpenTarget)
  case fetch(
    url: URL, text: String, method: String, body: Data?, contentType: String?,
    timeoutMs: UInt32?, maxBytes: UInt32?)
  case app(App)
  case ax(AX)
  case ae(ProtocolV1.HostAeParams)
  case wifi(requestAuthorization: Bool)
  case power(ProtocolV1.HostPowerParams)
  case processTable(ProtocolV1.HostProcessTableParams)
  case hardware(ProtocolV1.HostHardwareParams)
  case serviceCall(ProtocolV1.HostServiceCallParams)
  case emit(ProtocolV1.HostEmitParams)
  case statusRead(ProtocolV1.HostStatusReadParams)
  case input(ProtocolV1.HostInputParams)
  case system(HostSystemAction)
  case audio(ProtocolV1.HostAudioParams)
  case appItems(ProtocolV1.HostAppItemsParams)
  case calendar(ProtocolV1.HostCalendarParams)
  case processSignal(signal: HostProcessSignal, targets: [ProtocolV1.HostProcessSignalTarget])
  case clipboard(ProtocolV1.HostClipboardParams)
  case windows(ProtocolV1.HostWindowsParams)
  case navigate(url: URL)
  case notify(NotifyCommand)
  case alert(StatusAlert)
  case command(URLCommand)
  case statusEval(templates: [String])

  typealias Chord = (key: CGKeyCode, flags: CGEventFlags)

  enum OpenTarget: Equatable {
    case url(URL, ifHandled: Bool = false)
    case app(bundleID: String)
  }

  enum App {
    case activate(pid: pid_t, allWindows: Bool, restoreMinimized: Bool)
    case focused
    case postKeys(pid: pid_t, chords: [Chord], intervalMs: Int?)
    case running(bundleIDs: [String])
    case installed(bundleIDs: [String])
    case launch(bundleID: String)
    case runningAll
    case hide(pid: pid_t)
    case unhide(pid: pid_t, allWindows: Bool)
    case launchQuery(query: String)
  }

  enum AX: Equatable {
    case snapshot(
      root: ProtocolV1.AxSnapshotRoot,
      pid: pid_t?,
      follow: [String],
      collect: [String],
      pruneRoles: Set<String>,
      maxNodes: Int?)
    case perform(handle: UInt64, action: String?)
    case set(handle: UInt64, attribute: String, value: Bool)
    case selectChild(parent: UInt64, child: UInt64)
  }

  /// The plugin->host methods supported by `PluginHostRPC`.
  enum Method: String, CaseIterable {
    case open = "host.open"
    case fetch = "host.fetch"
    case app = "host.app"
    case ax = "host.ax"
    case ae = "host.ae"
    case wifi = "host.wifi"
    case power = "host.power"
    case processTable = "host.process_table"
    case hardware = "host.hardware"
    case serviceCall = "host.service_call"
    case emit = "host.emit"
    case statusRead = "host.status_read"
    case input = "host.input"
    case system = "host.system"
    case audio = "host.audio"
    case appItems = "host.app_items"
    case calendar = "host.calendar"
    case processSignal = "host.process_signal"
    case clipboard = "host.clipboard"
    case windows = "host.windows"
    case navigate = "host.navigate"
    case notify = "host.notify"
    case alert = "host.alert"
    case command = "host.command"
    case statusEval = "host.status_eval"

    init?(tag: ProtocolV1.MethodTag) {
      switch tag {
      case .hostOpen: self = .open
      case .hostFetch: self = .fetch
      case .hostApp: self = .app
      case .hostAX: self = .ax
      case .hostAE: self = .ae
      case .hostWifi: self = .wifi
      case .hostPower: self = .power
      case .hostProcessTable: self = .processTable
      case .hostHardware: self = .hardware
      case .hostServiceCall: self = .serviceCall
      case .hostEmit: self = .emit
      case .hostStatusRead: self = .statusRead
      case .hostInput: self = .input
      case .hostSystem: self = .system
      case .hostAudio: self = .audio
      case .hostAppItems: self = .appItems
      case .hostCalendar: self = .calendar
      case .hostProcessSignal: self = .processSignal
      case .hostClipboard: self = .clipboard
      case .hostWindows: self = .windows
      case .hostNavigate: self = .navigate
      case .hostNotify: self = .notify
      case .hostAlert: self = .alert
      case .hostCommand: self = .command
      case .hostStatusEval: self = .statusEval
      default: return nil
      }
    }

    var methodTag: ProtocolV1.MethodTag {
      switch self {
      case .open: return .hostOpen
      case .fetch: return .hostFetch
      case .app: return .hostApp
      case .ax: return .hostAX
      case .ae: return .hostAE
      case .wifi: return .hostWifi
      case .power: return .hostPower
      case .processTable: return .hostProcessTable
      case .hardware: return .hostHardware
      case .serviceCall: return .hostServiceCall
      case .emit: return .hostEmit
      case .statusRead: return .hostStatusRead
      case .input: return .hostInput
      case .system: return .hostSystem
      case .audio: return .hostAudio
      case .appItems: return .hostAppItems
      case .calendar: return .hostCalendar
      case .processSignal: return .hostProcessSignal
      case .clipboard: return .hostClipboard
      case .windows: return .hostWindows
      case .navigate: return .hostNavigate
      case .notify: return .hostNotify
      case .alert: return .hostAlert
      case .command: return .hostCommand
      case .statusEval: return .hostStatusEval
      }
    }

    var capability: PluginCapability? {
      switch self {
      case .open, .navigate: return .open
      case .fetch: return .networkFetch
      case .app: return .appControl
      case .ax: return .accessibility
      case .ae: return .appleEvents
      case .wifi: return .wifiInfo
      case .power: return .powerAssertions
      case .processTable: return .processTable
      case .hardware: return .hardwareMetrics
      case .input: return .inputPaste
      case .system: return .systemActions
      case .audio: return .audioDevices
      case .appItems: return .appItems
      case .calendar: return .calendar
      case .processSignal: return .processSignal
      case .clipboard: return .clipboardWrite
      case .windows: return .windows
      case .notify: return .notify
      case .alert: return .statusAlert
      case .command: return .hostCommand
      case .statusEval: return .statusEval
      case .serviceCall, .emit, .statusRead: return nil
      }
    }
  }

  struct Refusal: Error, Equatable {
    let message: String
  }

  static let maxChords = PluginProtocol.maxPostKeysChords
  static let maxAxNodes = 4_096
  static let maxFetchRequestBodyBytes = 262_144

  /// Accessibility attributes that expose arbitrary user text/secrets across
  /// apps and are refused on `host.ax snapshot` `collect`.
  static let deniedAxCollectAttributes: Set<String> = [
    "AXValue",
    "AXSelectedText",
    "AXSelectedTextRange",
    "AXNumberOfCharacters",
    "AXSharedCharacterRange",
    "AXDocument",
    "AXPlaceholderValue",
  ]

  /// Schemes allowed unconditionally on `host.open` and `CandidateEffect.openURL`.
  static let defaultAllowedOpenSchemes: Set<String> = [
    "https", "http", "mailto",
  ]

  /// Meeting/app deep-link schemes allowed on `host.open` when `if_handled` is true.
  static let handledAppOpenSchemes: Set<String> = [
    "zoommtg", "msteams", "webex", "facetime", "facetime-audio",
  ]

  static func isAllowedOpenScheme(_ rawScheme: String, ifHandled: Bool) -> Bool {
    let scheme = rawScheme.lowercased()
    if defaultAllowedOpenSchemes.contains(scheme) { return true }
    if ifHandled && handledAppOpenSchemes.contains(scheme) { return true }
    return false
  }

  init(_ method: Method, params: Data) throws(Refusal) {
    func decode<T: ProtocolV1BinaryCodable>(_ type: T.Type) throws(Refusal) -> T {
      do {
        return try type.decodeBinary(params)
      } catch {
        throw Refusal(message: "invalid \(method.rawValue) params")
      }
    }

    switch method {
    case .open:
      let raw = try decode(ProtocolV1.HostOpenParams.self)
      self = .open(try Self.validateOpen(raw))

    case .fetch:
      let raw = try decode(ProtocolV1.HostFetchParams.self)
      guard let url = URLParsing.url(raw.url),
        let scheme = url.scheme?.lowercased(),
        let host = url.host, !host.isEmpty,
        scheme == "https" || (scheme == "http" && PluginHostFetch.isLoopbackHost(host))
      else {
        throw Refusal(message: "host.fetch requires a valid https url param")
      }
      let method = (raw.method?.trimmed.uppercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "GET"
      guard method == "GET" || method == "POST" else {
        throw Refusal(message: "host.fetch method must be GET or POST")
      }
      if let body = raw.body {
        guard method == "POST" else {
          throw Refusal(message: "host.fetch body is only allowed on POST requests")
        }
        guard body.count <= Self.maxFetchRequestBodyBytes else {
          throw Refusal(
            message: "host.fetch body exceeds \(Self.maxFetchRequestBodyBytes) bytes")
        }
      }
      var sanitizedContentType: String?
      if let rawCT = raw.contentType {
        guard method == "POST" else {
          throw Refusal(message: "host.fetch content_type is only allowed on POST requests")
        }
        let trimmedCT = rawCT.trimmed
        guard !trimmedCT.isEmpty,
          !trimmedCT.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" })
        else {
          throw Refusal(message: "host.fetch content_type must be a single-line header value")
        }
        sanitizedContentType = trimmedCT
      }
      if let timeout = raw.timeoutMs, timeout < 1 {
        throw Refusal(message: "host.fetch timeout_ms must be positive")
      }
      if let maxBytes = raw.maxBytes, maxBytes < 1 {
        throw Refusal(message: "host.fetch max_bytes must be positive")
      }
      self = .fetch(
        url: url, text: raw.url, method: method, body: raw.body,
        contentType: sanitizedContentType, timeoutMs: raw.timeoutMs, maxBytes: raw.maxBytes)

    case .app:
      let raw = try decode(ProtocolV1.HostAppParams.self)
      switch raw {
      case .activate(let pid, let allWindows, let restoreMinimized):
        guard pid > 0 else { throw Refusal(message: "host.app activate requires positive pid") }
        self = .app(
          .activate(
            pid: pid, allWindows: allWindows ?? true, restoreMinimized: restoreMinimized ?? true))
      case .focused:
        self = .app(.focused)
      case .postKeys(let pid, let keys, let intervalMs):
        guard pid > 0, !keys.isEmpty, keys.count <= Self.maxChords else {
          throw Refusal(message: "host.app post_keys requires pid and 1-\(Self.maxChords) keys")
        }
        var chords: [Chord] = []
        chords.reserveCapacity(keys.count)
        for chord in keys {
          guard chord.keyCode < 0x80, !chord.modifiers.isEmpty else {
            throw Refusal(message: "each key needs key_code < 128 and non-empty modifiers")
          }
          var flags: CGEventFlags = []
          for modifier in chord.modifiers {
            switch modifier {
            case .command: flags.insert(.maskCommand)
            case .control: flags.insert(.maskControl)
            case .option: flags.insert(.maskAlternate)
            case .shift: flags.insert(.maskShift)
            }
          }
          guard !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty else {
            throw Refusal(
              message: "host.app post_keys requires command, control, or option modifier")
          }
          chords.append((key: CGKeyCode(chord.keyCode), flags: flags))
        }
        self = .app(
          .postKeys(pid: pid, chords: chords, intervalMs: intervalMs.map(Int.init)))
      case .running(let bundleIDs):
        let cleaned = bundleIDs.map(\.trimmed).filter { !$0.isEmpty }
        guard !cleaned.isEmpty, cleaned.count <= 16 else {
          throw Refusal(message: "host.app running requires 1-16 bundle_ids")
        }
        self = .app(.running(bundleIDs: cleaned))
      case .installed(let bundleIDs):
        let cleaned = bundleIDs.map(\.trimmed).filter { !$0.isEmpty }
        guard !cleaned.isEmpty, cleaned.count <= 16 else {
          throw Refusal(message: "host.app installed requires 1-16 bundle_ids")
        }
        self = .app(.installed(bundleIDs: cleaned))
      case .launch(let bundleID):
        let cleaned = bundleID.trimmed
        guard !cleaned.isEmpty else {
          throw Refusal(message: "host.app launch requires non-empty bundle_id")
        }
        self = .app(.launch(bundleID: cleaned))
      case .runningAll:
        self = .app(.runningAll)
      case .hide(let pid):
        guard pid > 0 else { throw Refusal(message: "host.app hide requires positive pid") }
        self = .app(.hide(pid: pid))
      case .unhide(let pid, let allWindows):
        guard pid > 0 else { throw Refusal(message: "host.app unhide requires positive pid") }
        self = .app(.unhide(pid: pid, allWindows: allWindows ?? true))
      case .launchQuery(let query):
        let cleaned = query.trimmed
        guard !cleaned.isEmpty, cleaned.utf8.count <= 256 else {
          throw Refusal(message: "host.app launch_query requires non-empty query")
        }
        self = .app(.launchQuery(query: cleaned))
      }

    case .ax:
      let raw = try decode(ProtocolV1.HostAxParams.self)
      switch raw {
      case .snapshot(let root, let pid, let follow, let collect, let pruneRoles, let maxNodes):
        if root == .windows {
          guard let pid, pid > 0 else {
            throw Refusal(message: "host.ax snapshot root=windows requires positive pid")
          }
        } else if let pid, pid <= 0 {
          throw Refusal(message: "host.ax snapshot pid must be positive")
        }
        if let maxNodes, maxNodes == 0 || Int(maxNodes) > Self.maxAxNodes {
          throw Refusal(
            message: "host.ax snapshot max_nodes must be 1-\(Self.maxAxNodes)")
        }
        let collectList = collect ?? []
        if let denied = collectList.first(where: { Self.deniedAxCollectAttributes.contains($0) }) {
          throw Refusal(message: "host.ax snapshot collect attribute not allowed: \(denied)")
        }
        self = .ax(
          .snapshot(
            root: root,
            pid: pid,
            follow: follow ?? [],
            collect: collectList,
            pruneRoles: Set(pruneRoles ?? []),
            maxNodes: maxNodes.map(Int.init)))
      case .perform(let handle, let action):
        guard handle >= 1 else { throw Refusal(message: "host.ax perform requires handle") }
        self = .ax(.perform(handle: handle, action: action))
      case .set(let handle, let attribute, let value):
        guard handle >= 1, !attribute.isEmpty else {
          throw Refusal(message: "host.ax set requires handle and attribute")
        }
        self = .ax(.set(handle: handle, attribute: attribute, value: value))
      case .selectChild(let parent, let child):
        guard parent >= 1, child >= 1 else {
          throw Refusal(message: "host.ax select_child requires parent and child")
        }
        self = .ax(.selectChild(parent: parent, child: child))
      }

    case .ae:
      let raw = try decode(ProtocolV1.HostAeParams.self)
      self = .ae(raw)

    case .wifi:
      let raw = try decode(ProtocolV1.HostWifiParams.self)
      self = .wifi(requestAuthorization: raw.requestAuthorization ?? false)

    case .power:
      let raw = try decode(ProtocolV1.HostPowerParams.self)
      self = .power(raw)

    case .processTable:
      let raw = try decode(ProtocolV1.HostProcessTableParams.self)
      switch raw {
      case .parents:
        break
      case .list(let pids, _):
        if let pids, pids.count > HostProcessTable.maxPids {
          throw Refusal(message: "host.process_table list exceeds \(HostProcessTable.maxPids) pids")
        }
      case .tree(let root):
        guard root > 0 else {
          throw Refusal(message: "host.process_table tree requires positive root pid")
        }
      }
      self = .processTable(raw)

    case .hardware:
      let raw = try decode(ProtocolV1.HostHardwareParams.self)
      self = .hardware(raw)

    case .serviceCall:
      let raw = try decode(ProtocolV1.HostServiceCallParams.self)
      guard !raw.service.trimmed.isEmpty, !raw.method.trimmed.isEmpty else {
        throw Refusal(message: "host.service_call requires non-empty service and method")
      }
      guard raw.payload.count <= PluginProtocol.maxFrameBytes else {
        throw Refusal(message: "host.service_call payload exceeds frame limit")
      }
      self = .serviceCall(raw)

    case .emit:
      let raw = try decode(ProtocolV1.HostEmitParams.self)
      guard !raw.event.trimmed.isEmpty else {
        throw Refusal(message: "host.emit requires non-empty event name")
      }
      self = .emit(raw)

    case .statusRead:
      let raw = try decode(ProtocolV1.HostStatusReadParams.self)
      guard !raw.key.trimmed.isEmpty else {
        throw Refusal(message: "host.status_read requires non-empty key")
      }
      self = .statusRead(raw)

    case .input:
      let raw = try decode(ProtocolV1.HostInputParams.self)
      switch raw {
      case .borrowPasteAndSubmit(let pid, let bundleID, let text, _, _, _):
        guard pid > 0, !bundleID.trimmed.isEmpty else {
          throw Refusal(message: "host.input requires positive pid and bundle_id")
        }
        guard text.utf8.count <= PluginProtocol.maxEffectTextBytes else {
          throw Refusal(
            message: "host.input text exceeds \(PluginProtocol.maxEffectTextBytes) bytes")
        }
      }
      self = .input(raw)

    case .system:
      let raw = try decode(ProtocolV1.HostSystemParams.self)
      guard let action = HostSystemAction(rawValue: raw.action.trimmed) else {
        throw Refusal(message: "unknown host.system action: \(raw.action)")
      }
      self = .system(action)

    case .audio:
      let raw = try decode(ProtocolV1.HostAudioParams.self)
      switch raw {
      case .stepVolume(let ticks):
        guard ticks != 0, abs(ticks) <= CoreAudioDevices.volumeTicks else {
          throw Refusal(message: "host.audio step_volume ticks out of range")
        }
      case .toggleMute, .outputVolume:
        break
      case .list(let direction):
        guard AudioDeviceDirection(rawValue: direction) != nil else {
          throw Refusal(message: "host.audio direction must be input or output")
        }
      case .select(let direction, let uid):
        guard AudioDeviceDirection(rawValue: direction) != nil, !uid.trimmed.isEmpty else {
          throw Refusal(message: "host.audio select requires direction and non-empty uid")
        }
      }
      self = .audio(raw)

    case .appItems:
      let raw = try decode(ProtocolV1.HostAppItemsParams.self)
      switch raw {
      case .access(let kind), .requestAccess(let kind), .list(let kind):
        guard HostAppItemKind(rawValue: kind) != nil else {
          throw Refusal(message: "unknown host.app_items kind: \(kind)")
        }
      case .show(let kind, let id):
        guard HostAppItemKind(rawValue: kind) != nil else {
          throw Refusal(message: "unknown host.app_items kind: \(kind)")
        }
        guard HostAppItems.isShowableID(id) else {
          throw Refusal(message: "invalid \(kind) item id")
        }
      }
      self = .appItems(raw)

    case .calendar:
      let raw = try decode(ProtocolV1.HostCalendarParams.self)
      if case .list(let fromUnix, let toUnix, let calendars) = raw {
        guard fromUnix.isFinite, toUnix.isFinite, toUnix >= fromUnix,
          toUnix - fromUnix <= Double(HostCalendarEvents.maxWindowSeconds)
        else {
          throw Refusal(message: "host.calendar list window invalid or exceeds 14 days")
        }
        guard calendars.count <= HostCalendarEvents.maxCalendars else {
          throw Refusal(
            message: "host.calendar list exceeds \(HostCalendarEvents.maxCalendars) calendars")
        }
      }
      self = .calendar(raw)

    case .processSignal:
      let raw = try decode(ProtocolV1.HostProcessSignalParams.self)
      guard let signal = HostProcessSignal(rawValue: raw.signal.trimmed) else {
        throw Refusal(message: "host.process_signal requires term or kill")
      }
      guard !raw.targets.isEmpty, raw.targets.count <= 256 else {
        throw Refusal(message: "host.process_signal requires 1-256 targets")
      }
      self = .processSignal(signal: signal, targets: raw.targets)

    case .clipboard:
      let raw = try decode(ProtocolV1.HostClipboardParams.self)
      switch raw {
      case .write(let id, let kind, let text, let html, let files, let mime, _, _, let targetPID):
        guard ClipboardCapture.isEntryID(id) else {
          throw Refusal(message: "host.clipboard requires a valid 32-hex entry id")
        }
        guard ["text", "html", "image", "files"].contains(kind) else {
          throw Refusal(message: "host.clipboard unknown entry kind: \(kind)")
        }
        guard text.utf8.count <= ClipboardCapture.maxTextBytes else {
          throw Refusal(message: "host.clipboard text exceeds byte cap")
        }
        if let html, html.utf8.count > ClipboardCapture.maxHTMLBytes {
          throw Refusal(message: "host.clipboard html exceeds byte cap")
        }
        if let files, files.count > ClipboardCapture.maxFiles {
          throw Refusal(message: "host.clipboard files exceeds cap")
        }
        if let mime, ClipboardImageStore.ext(for: mime) == nil {
          throw Refusal(message: "host.clipboard unsupported image mime: \(mime)")
        }
        if let targetPID, targetPID <= 0 {
          throw Refusal(message: "host.clipboard target_pid must be positive")
        }
      }
      self = .clipboard(raw)

    case .windows:
      let raw = try decode(ProtocolV1.HostWindowsParams.self)
      switch raw {
      case .screens, .list, .focused, .windowRules:
        break
      case .applyBatch(let ops):
        guard ops.count <= 512 else {
          throw Refusal(message: "host.windows apply_batch exceeds 512 ops")
        }
        for op in ops {
          guard op.windowID >= 1 else {
            throw Refusal(message: "host.windows apply_batch requires positive window_id")
          }
          if op.park {
            guard let px = op.parkX, let py = op.parkY, px.isFinite, py.isFinite else {
              throw Refusal(message: "host.windows apply_batch park requires finite park_x/park_y")
            }
          } else {
            guard let frame = op.frame,
              frame.x.isFinite, frame.y.isFinite, frame.width.isFinite, frame.height.isFinite,
              frame.width > 0, frame.height > 0
            else {
              throw Refusal(message: "host.windows apply_batch move requires valid positive frame")
            }
          }
        }
      case .raise(let windowID, _):
        guard windowID >= 1 else {
          throw Refusal(message: "host.windows raise requires positive window_id")
        }
      case .placeAppWindow(let pid, let frame, let screenIdentity):
        guard pid > 0, !screenIdentity.trimmed.isEmpty,
          frame.x.isFinite, frame.y.isFinite, frame.width.isFinite, frame.height.isFinite,
          frame.width > 0, frame.height > 0
        else {
          throw Refusal(
            message:
              "host.windows place_app_window requires positive pid, frame, and screen_identity"
          )
        }
      case .setManaged(_, let windowIDs):
        guard windowIDs.count <= 2048 else {
          throw Refusal(message: "host.windows set_managed exceeds 2048 window_ids")
        }
      }
      self = .windows(raw)

    case .navigate:
      let raw = try decode(ProtocolV1.HostNavigateParams.self)
      let trimmed = raw.url.trimmed
      guard !trimmed.isEmpty, trimmed.utf8.count <= PluginProtocol.maxURLBytes,
        let url = URLParsing.url(trimmed), let scheme = url.scheme?.lowercased(),
        !scheme.isEmpty, scheme != "file"
      else {
        throw Refusal(message: "host.navigate requires a valid non-file url")
      }
      self = .navigate(url: url)

    case .notify:
      let raw = try decode(ProtocolV1.HostNotifyParams.self)
      switch raw {
      case .send(let title, let subtitle, let body, let sound, let id):
        switch NotifyRequest.make(
          title: title, subtitle: subtitle, body: body, sound: sound ?? false,
          url: nil, command: nil, id: id)
        {
        case .success(let request):
          self = .notify(.send(request))
        case .failure(let error):
          throw Refusal(message: error.description)
        }
      case .clear(let id):
        if let id, !NotifyRequest.isValidID(id) {
          throw Refusal(message: "host.notify clear id is malformed")
        }
        self = .notify(.clear(id: id))
      }

    case .alert:
      let raw = try decode(ProtocolV1.HostAlertParams.self)
      let title = raw.title.trimmed
      guard !title.isEmpty, title.count <= 256 else {
        throw Refusal(message: "host.alert requires non-empty title (<= 256 chars)")
      }
      let value = raw.value?.trimmed
      if let value, value.count > 512 {
        throw Refusal(message: "host.alert value exceeds 512 chars")
      }
      let style: StatusAlert.Style
      switch raw.style?.trimmed.lowercased() {
      case nil, "", "info", "standard": style = .standard
      case "warning": style = .warning
      case "error": style = .error
      default:
        throw Refusal(message: "host.alert style must be info, warning, or error")
      }
      let nonEmptyValue = value.flatMap { $0.isEmpty ? nil : $0 }
      self = .alert(StatusAlert(title: title, value: nonEmptyValue, style: style))

    case .command:
      let raw = try decode(ProtocolV1.HostCommandParams.self)
      guard raw.argv.count >= 3, raw.argv.count <= 64, raw.argv.first == "flash" else {
        throw Refusal(message: "host.command requires a typed flash argv")
      }
      guard case .flashCommand(let parsed)? = parseMappingCommand(argv: raw.argv) else {
        throw Refusal(message: "host.command only accepts allowlisted flash commands")
      }
      if let refusal = Self.hostCommandRefusal(for: parsed) {
        throw Refusal(message: refusal)
      }
      self = .command(parsed)

    case .statusEval:
      let raw = try decode(ProtocolV1.HostStatusEvalParams.self)
      guard raw.templates.count <= 256 else {
        throw Refusal(message: "host.status_eval exceeds 256 templates")
      }
      for template in raw.templates where template.utf8.count > 4_096 {
        throw Refusal(message: "host.status_eval template exceeds 4096 bytes")
      }
      self = .statusEval(templates: raw.templates)
    }
  }

  /// Commands refused on `host.command` regardless of caller capability.
  static func hostCommandRefusal(for command: URLCommand) -> String? {
    switch command {
    case .quit:
      return "host.command refuses resident quit"
    case .configReload:
      return "host.command refuses config reload"
    case .confirm:
      return "host.command refuses confirmation-wrapped commands"
    case .pluginCommand(let cmd, let sub, _) where cmd == "startup" && sub == "run":
      return "host.command refuses recursive startup run"
    default:
      return nil
    }
  }

  private static func validateOpen(
    _ raw: ProtocolV1.HostOpenParams
  ) throws(Refusal) -> OpenTarget {
    let missing = Refusal(message: "host.open requires exactly one of url or bundle_id")
    if let bundleID = raw.bundleID {
      guard raw.url == nil, raw.ifHandled == nil, !bundleID.isEmpty else { throw missing }
      return .app(bundleID: bundleID)
    }
    guard let text = raw.url, let url = URLParsing.url(text), let scheme = url.scheme else {
      throw missing
    }
    let lowerScheme = scheme.lowercased()
    guard lowerScheme != "file" else {
      throw Refusal(message: "host.open does not open local files")
    }
    let ifHandled = raw.ifHandled ?? false
    guard Self.isAllowedOpenScheme(lowerScheme, ifHandled: ifHandled) else {
      throw Refusal(message: "host.open scheme not allowed: \(lowerScheme)")
    }
    return .url(url, ifHandled: ifHandled)
  }
}

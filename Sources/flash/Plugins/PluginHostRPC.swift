import AppKit
import Carbon.HIToolbox
import Darwin
import FlashCore
import FlashProviders
import Foundation

/// Identifies processes that plugins may never inspect via `host.ax` or drive
/// via `host.app post_keys`: Flash's own resident process plus OS auth prompts
/// and credential/password managers (`OCRFallbackPolicy.sensitiveBundleIdentifiers`).
enum PluginSensitiveTarget {
  static func isBlocked(pid: pid_t) -> Bool {
    if pid == ProcessInfo.processInfo.processIdentifier {
      return true
    }
    if let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
      OCRFallbackPolicy.sensitiveBundleIdentifiers.contains(bundleID)
    {
      return true
    }
    return false
  }
}

/// Default Protocol v1 bridge for `WiFiInfoProviding`: returns `HostWifiReply`
/// from `fetchSSID` unless a provider overrides `fetchInfo` with live CoreWLAN
/// interface metrics.
extension WiFiInfoProviding {
  func fetchInfo(
    requestAuthorization: Bool,
    completion: @escaping (ProtocolV1.HostWifiReply) -> Void
  ) {
    fetchSSID(requestAuthorization: requestAuthorization) { ssid in
      completion(ProtocolV1.HostWifiReply(authorized: ssid != nil, ssid: ssid))
    }
  }
}

/// The Protocol v1 plugin->host RPC surface: strict per-`pluginID` capability
/// enforcement, pooled ephemeral `host.fetch` sessions, and direct zero-AST
/// binary dispatch for every host RPC.
final class PluginHostRPC {
  typealias NormalModeTarget = (
    pid: pid_t, bundleID: String, windowID: CGWindowID?, frontWindowFrame: CGRect?
  )

  var axBroker = AXBroker()
  var appleScriptRunner: (String, TimeInterval) -> AppleScriptOutput = AppleScriptRunner.run
  var browserEngines: () -> BrowserEngineTable = { BrowserEngines.declared.table }
  var powerAssertions = HostPowerAssertions()
  var hardwareMetrics = HostHardwareMetrics()
  var hostWindows = HostWindows()
  private let fetchPool = PluginFetchSessionPool()
  private let audioQueue = DispatchQueue(label: "flash.host.audio", qos: .userInitiated)

  func appTerminated(pid: pid_t) {
    axBroker.appTerminated(pid: pid)
    hostWindows.removePID(pid)
  }

  /// Close the pooled `host.fetch` session and purge host-held AX/AppleScript/
  /// power-assertion/window-park resources for a stopped/unloaded plugin.
  func pluginStopped(pluginID: String) {
    fetchPool.invalidate(pluginID: pluginID)
    axBroker.pluginStopped(owner: pluginID)
    PluginHostAppleScript.pluginStopped(pluginID: pluginID)
    powerAssertions.pluginStopped(pluginID: pluginID)
    hostWindows.pluginStopped(pluginID: pluginID)
  }

  /// Close all pooled `host.fetch` sessions, release all held power assertions,
  /// and unpark all parked windows on manager shutdown.
  func shutdown() {
    fetchPool.invalidateAll()
    powerAssertions.shutdown()
    hostWindows.shutdown()
  }

  /// Resolver for `host.app op='focused'`: returns the focused non-Flash
  /// target pid, bundle id, window id, and front window frame in global
  /// NSScreen coordinates.
  var onNormalModeTargetRequested: (() -> NormalModeTarget?)?
  /// Executor for `host.app op='post_keys'`. Fourth parameter checks whether
  /// the requesting plugin generation is still current before delayed chords.
  var onSyntheticKeysRequested:
    ((pid_t, [(key: CGKeyCode, flags: CGEventFlags)], Int, @escaping () -> Bool) -> Void)?
  /// Host-owned Location/CoreWLAN provider for `host.wifi`.
  var wifiInfoProvider: WiFiInfoProviding?
  /// CoreAudio provider for `host.audio`.
  var audioDevices: any AudioDeviceProviding = CoreAudioDevices()
  /// System actions provider for `host.system`.
  var systemActions: (any SystemActionPerforming)?
  /// Process signalling provider for `host.process_signal`.
  var processSignals: (any ProcessSignalling)?
  /// libproc table provider for `host.process_table`.
  var processTable: HostProcessTable?
  /// EventKit provider for `host.calendar`.
  var calendarEvents: HostCalendarEvents?
  /// Notes, Reminders, Contacts providers for `host.app_items`.
  var appItems: [HostAppItemKind: HostAppItems] = [:]
  /// Host-mediated peer service router (`host.service_call`).
  var onServiceCall:
    (
      (
        _ callerID: String,
        _ callerCapabilities: Set<PluginCapability>,
        _ params: ProtocolV1.HostServiceCallParams,
        _ scope: PluginHostRequestScope,
        _ reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
      ) -> Void
    )?
  /// Scoped `<plugin>:<event>` emitter (`host.emit`).
  var onPluginEmit:
    (
      (
        _ callerID: String,
        _ allowedEmits: [String],
        _ params: ProtocolV1.HostEmitParams,
        _ reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
      ) -> Void
    )?
  /// Zero-hop live status cache reader (`host.status_read`).
  var onStatusRead: ((_ key: String) -> ProtocolV1.StatusValue?)?
  /// Host-owned composer paste+submit executor (`host.input`).
  var onHostInput:
    (
      (
        _ params: ProtocolV1.HostInputParams,
        _ scope: PluginHostRequestScope,
        _ completion: @escaping (Bool) -> Void
      ) -> Void
    )?
  /// Host-owned clipboard restore+paste executor (`host.clipboard`).
  var onHostClipboardWrite:
    (
      (
        _ pluginID: String,
        _ params: ProtocolV1.HostClipboardParams,
        _ scope: PluginHostRequestScope,
        _ completion: @escaping (Bool) -> Void
      ) -> Void
    )?
  /// Host-owned window geometry/tiling/scratchpad executor (`host.windows`).
  var onHostWindowsRequest:
    (
      (
        _ pluginID: String,
        _ params: ProtocolV1.HostWindowsParams,
        _ scope: PluginHostRequestScope,
        _ reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
      ) -> Void
    )?
  /// Host-owned source navigation restorer (`host.navigate`).
  var onHostNavigate:
    (
      (
        _ url: URL,
        _ scope: PluginHostRequestScope,
        _ completion: @escaping (Bool) -> Void
      ) -> Void
    )?
  /// Host-owned native macOS notification dispatcher (`host.notify`).
  var onHostNotify:
    (
      (
        _ command: NotifyCommand,
        _ scope: PluginHostRequestScope,
        _ completion: @escaping (String?) -> Void
      ) -> Void
    )?
  /// Host-owned centred alert presenter (`host.alert`).
  var onHostAlert: ((_ alert: StatusAlert, _ scope: PluginHostRequestScope) -> Void)?
  /// Host-owned allowlisted Flash command executor (`host.command`).
  var onHostCommand:
    (
      (
        _ command: URLCommand,
        _ scope: PluginHostRequestScope,
        _ completion: @escaping (_ ok: Bool, _ outcome: String) -> Void
      ) -> Void
    )?
  /// Host-owned batch status-format template evaluator (`host.status_eval`).
  var onHostStatusEval:
    (
      (
        _ templates: [String],
        _ scope: PluginHostRequestScope,
        _ completion: @escaping ([String]) -> Void
      ) -> Void
    )?
  /// Optional hook notifying the host of pending programmatic app activation.
  var onPendingAppActivation: ((_ app: NSRunningApplication, _ reason: String) -> Void)?

  func hasGrantedAppItemsAccess(
    for kinds: [HostAppItemKind],
    completion: @escaping (Bool) -> Void
  ) {
    guard !kinds.isEmpty else {
      completion(true)
      return
    }
    HostAppItems.checkGranted(kinds.map { appItems[$0] }, completion: completion)
  }

  // Testability seams for LaunchServices side effects.
  static var urlOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }
  static var urlHandler: (URL) -> String? = { url in
    NSWorkspace.shared.urlForApplication(toOpen: url).flatMap { Bundle(url: $0)?.bundleIdentifier }
  }
  static var appOpener: (String, @escaping (String?) -> Void) -> Void = { bundleID, done in
    ApplicationLauncher.open(bundleID: bundleID, completion: done)
  }

  var hostFetchConfiguration = URLSessionConfiguration.ephemeral
  /// Internal Flash loopback ports (`debug.http_inspector_port`,
  /// `telemetry.receiver.port`) that `host.fetch` refuses even for plugins
  /// declaring `fetch_loopback`.
  var blockedLoopbackPortsProvider: (() -> Set<Int>)?

  static func urlIsAllowed(
    _ url: String, byPrefix prefix: String, allowLoopback: Bool = false,
    blockedLoopbackPorts: Set<Int> = []
  ) -> Bool {
    PluginHostFetch.urlIsAllowed(
      url, byPrefix: prefix, allowLoopback: allowLoopback,
      blockedLoopbackPorts: blockedLoopbackPorts)
  }

  static let unhandledURLError = "no application opens the URL"

  /// Route one Protocol v1 plugin->host `call` frame to the matching host
  /// capability, enforcing per-`pluginID` capabilities before decoding params.
  func handleHostRequest(
    method: ProtocolV1.MethodTag,
    params: Data,
    pluginID: String,
    capabilities: Set<PluginCapability>,
    fetchURLs: [String] = [],
    fetchLimits: PluginFetchLimits = .standard,
    appleEventsTargets: [String] = [],
    allowedAppItemKinds: [HostAppItemKind] = [],
    allowedEmits: [String] = [],
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    guard scope.isCurrent() else { return }
    guard let kind = PluginHostRequest.Method(tag: method) else {
      FlashLog.warn(
        "[plugin] unknown host method \(method.wireName) from \(pluginID)",
        fields: ["method": method.wireName, "plugin": pluginID])
      reply(.error(PluginProtocol.unknownMethodError(method.wireName)))
      return
    }
    // Strict per-plugin capability guard runs before decoding any parameter.
    if let requiredCapability = kind.capability, !capabilities.contains(requiredCapability) {
      reply(.error(PluginProtocol.capabilityDeniedError(requiredCapability.rawValue)))
      return
    }
    let request: PluginHostRequest
    do {
      request = try PluginHostRequest(kind, params: params)
    } catch {
      reply(.error(error.message))
      return
    }
    switch request {
    case .open(let target):
      hostOpen(target, scope: scope, reply: reply)
    case .fetch(
      let url, let text, let method, let body, let contentType, let timeoutMs, let maxBytes):
      let allowLoopback = capabilities.contains(.fetchLoopback)
      if url.scheme?.lowercased() == "http", !allowLoopback {
        reply(.error(PluginProtocol.capabilityDeniedError(PluginCapability.fetchLoopback.rawValue)))
        return
      }
      let effectiveLimits = fetchLimits.clamped(
        requestedMaxBytes: maxBytes, requestedTimeoutMs: timeoutMs)
      hostFetch(
        url: url, text: text, method: method, body: body, contentType: contentType,
        allowlist: fetchURLs, allowLoopback: allowLoopback, limits: effectiveLimits,
        pluginID: pluginID, scope: scope, reply: reply)
    case .app(let op):
      hostApp(op, scope: scope, reply: reply)
    case .ax(let op):
      axBroker.handle(op, pluginID: pluginID, scope: scope, reply: reply)
    case .ae(let aeParams):
      if case .shortcutRun = aeParams, !scope.servesUser() {
        reply(.error("host.ae shortcut_run requires an active user action"))
        return
      }
      PluginHostAppleScript.handle(
        aeParams, targets: appleEventsTargets, browsers: browserEngines(), pluginID: pluginID,
        scope: scope, runner: appleScriptRunner, reply: reply)
    case .wifi(let requestAuthorization):
      hostWifi(requestAuthorization: requestAuthorization, scope: scope, reply: reply)
    case .power(let op):
      hostPower(op, pluginID: pluginID, scope: scope, reply: reply)
    case .processTable(let op):
      hostProcessTable(op, scope: scope, reply: reply)
    case .hardware(let op):
      hostHardware(op, scope: scope, reply: reply)
    case .serviceCall(let serviceParams):
      guard let onServiceCall else {
        reply(.error("service registry unavailable"))
        return
      }
      onServiceCall(pluginID, capabilities, serviceParams, scope, reply)
    case .emit(let emitParams):
      guard let onPluginEmit else {
        reply(.error("event bus unavailable"))
        return
      }
      onPluginEmit(pluginID, allowedEmits, emitParams, reply)
    case .statusRead(let readParams):
      let value = onStatusRead?(readParams.key)
      reply(Self.okOutcome(ProtocolV1.HostStatusReadReply(value: value)))
    case .input(let inputParams):
      guard scope.servesUser() else {
        reply(.error("host.input requires an active user action"))
        return
      }
      if case .borrowPasteAndSubmit(let pid, _, _, _, _, _) = inputParams,
        PluginSensitiveTarget.isBlocked(pid: pid)
      {
        reply(.error("host.input refused for protected application"))
        return
      }
      guard let onHostInput else {
        reply(.error("host.input unavailable"))
        return
      }
      onHostInput(inputParams, scope) { ok in
        guard scope.isCurrent() else { return }
        if ok {
          reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
        } else {
          reply(.error("host.input delivery failed"))
        }
      }
    case .system(let action):
      hostSystem(action, pluginID: pluginID, scope: scope, reply: reply)
    case .audio(let audioParams):
      hostAudio(audioParams, scope: scope, reply: reply)
    case .appItems(let appItemsParams):
      hostAppItems(appItemsParams, allowedKinds: allowedAppItemKinds, scope: scope, reply: reply)
    case .calendar(let calendarParams):
      hostCalendar(calendarParams, scope: scope, reply: reply)
    case .processSignal(let signal, let targets):
      hostProcessSignal(
        signal: signal, targets: targets, pluginID: pluginID, scope: scope, reply: reply)
    case .clipboard(let clipboardParams):
      guard scope.servesUser() else {
        reply(.error("host.clipboard requires an active user action"))
        return
      }
      if case .write(_, _, _, _, _, _, _, let paste, let targetPID) = clipboardParams,
        paste, let pid = targetPID, PluginSensitiveTarget.isBlocked(pid: pid)
      {
        reply(.error("host.clipboard paste refused for protected application"))
        return
      }
      guard let onHostClipboardWrite else {
        reply(.error("host.clipboard unavailable"))
        return
      }
      onHostClipboardWrite(pluginID, clipboardParams, scope) { ok in
        guard scope.isCurrent() else { return }
        if ok {
          reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
        } else {
          reply(.error("host.clipboard write failed"))
        }
      }
    case .windows(let windowsParams):
      guard let onHostWindowsRequest else {
        reply(.error("host.windows unavailable"))
        return
      }
      onHostWindowsRequest(pluginID, windowsParams, scope, reply)
    case .navigate(let url):
      guard let onHostNavigate else {
        reply(Self.okOutcome(ProtocolV1.HostNavigateReply(handled: false)))
        return
      }
      onHostNavigate(url, scope) { handled in
        guard scope.isCurrent() else { return }
        reply(Self.okOutcome(ProtocolV1.HostNavigateReply(handled: handled)))
      }
    case .notify(let notifyCommand):
      guard let onHostNotify else {
        reply(.error("host.notify unavailable"))
        return
      }
      onHostNotify(notifyCommand, scope) { failure in
        guard scope.isCurrent() else { return }
        if let failure {
          reply(.error(failure))
        } else {
          reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
        }
      }
    case .alert(let alert):
      guard let onHostAlert else {
        reply(.error("host.alert unavailable"))
        return
      }
      onHostAlert(alert, scope)
      reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
    case .command(let command):
      guard let onHostCommand else {
        reply(.error("host.command unavailable"))
        return
      }
      onHostCommand(command, scope) { ok, outcome in
        guard scope.isCurrent() else { return }
        reply(Self.okOutcome(ProtocolV1.HostCommandReply(ok: ok, outcome: outcome)))
      }
    case .statusEval(let templates):
      guard let onHostStatusEval else {
        reply(.error("host.status_eval unavailable"))
        return
      }
      onHostStatusEval(templates, scope) { values in
        guard scope.isCurrent() else { return }
        reply(Self.okOutcome(ProtocolV1.HostStatusEvalReply(values: values)))
      }
    }
  }

  private static func okOutcome<T: ProtocolV1BinaryCodable>(_ value: T) -> ProtocolV1.ReplyOutcome {
    .ok(value.encodeBinary())
  }

  private func hostFetch(
    url: URL,
    text: String,
    method: String,
    body: Data?,
    contentType: String?,
    allowlist: [String],
    allowLoopback: Bool,
    limits: PluginFetchLimits,
    pluginID: String,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    let blockedPorts = allowLoopback ? (blockedLoopbackPortsProvider?() ?? []) : []
    guard
      allowlist.contains(where: {
        Self.urlIsAllowed(
          text, byPrefix: $0, allowLoopback: allowLoopback, blockedLoopbackPorts: blockedPorts)
      })
    else {
      reply(.error(PluginHostFetch.Failure.disallowedURL.message))
      return
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    if let body { request.httpBody = body }
    if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
    request.timeoutInterval = Double(limits.timeoutMs) / 1_000
    let startedAt = DispatchTime.now()
    let task = fetchPool.start(
      pluginID: pluginID,
      request: request,
      allowlist: allowlist,
      allowLoopback: allowLoopback,
      blockedLoopbackPorts: blockedPorts,
      limits: limits,
      configuration: hostFetchConfiguration
    ) { result in
      guard scope.isCurrent() else { return }
      let elapsedMs = Int(
        Double(DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000)
      switch result {
      case .failure(let error):
        FlashLog.warn(
          "[plugin] host.fetch failed elapsed_ms=\(elapsedMs)",
          fields: ["plugin": pluginID, "elapsed_ms": "\(elapsedMs)"])
        reply(.error(error.message))
      case .success(let payload):
        FlashLog.debug(
          "[plugin] host.fetch ok status=\(payload.status) elapsed_ms=\(elapsedMs)",
          fields: [
            "plugin": pluginID, "status": "\(payload.status)", "elapsed_ms": "\(elapsedMs)",
            "bytes": "\(payload.data.count)",
          ])
        let wireReply = ProtocolV1.HostFetchReply(
          status: UInt16(clamping: payload.status),
          body: payload.data,
          contentType: payload.contentType)
        reply(Self.okOutcome(wireReply))
      }
    }
    scope.registerCancel {
      task.cancel()
    }
  }

  private func hostOpen(
    _ target: PluginHostRequest.OpenTarget,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    scope.enqueue(on: .main) {
      switch target {
      case .url(let url, let ifHandled):
        if ifHandled, Self.urlHandler(url) == nil {
          reply(.error(Self.unhandledURLError))
          return
        }
        if Self.urlOpener(url) {
          reply(
            Self.okOutcome(
              ProtocolV1.HostOpenReply(opened: true, bundleID: Self.urlHandler(url))))
        } else {
          reply(.error("open failed"))
        }
      case .app(let bundleID):
        Self.appOpener(bundleID) { error in
          if let error {
            reply(.error(error))
          } else {
            reply(
              Self.okOutcome(ProtocolV1.HostOpenReply(opened: true, bundleID: bundleID)))
          }
        }
      }
    }
  }

  private func hostApp(
    _ op: PluginHostRequest.App,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    switch op {
    case .activate(let pid, let allWindows, let restoreMinimized):
      scope.enqueue(on: .main) { [weak self] in
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
          reply(.error("no running app for pid"))
          return
        }
        let options: NSApplication.ActivationOptions = allWindows ? [.activateAllWindows] : []
        RunningApplicationActivation.activate(
          app, options: options, restoringMinimizedWindows: restoreMinimized)
        self?.onPendingAppActivation?(app, "plugin_activate")
        reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
      }
    case .focused:
      scope.enqueue(on: .main) { [weak self] in
        guard let target = self?.onNormalModeTargetRequested?() else {
          reply(Self.okOutcome(ProtocolV1.HostAppFocusedReply()))
          return
        }
        let frame = target.frontWindowFrame.map(PluginWireCodec.wireRect)
        reply(
          Self.okOutcome(
            ProtocolV1.HostAppFocusedReply(
              pid: target.pid, bundleID: target.bundleID, windowID: target.windowID,
              frontWindowFrame: frame)))
      }
    case .postKeys(let pid, let chords, let intervalMs):
      guard !PluginSensitiveTarget.isBlocked(pid: pid) else {
        reply(.error("host.app post_keys refused for protected application"))
        return
      }
      let clampedInterval = min(max(intervalMs ?? 35, 8), 100)
      guard let post = onSyntheticKeysRequested else {
        reply(.error("key posting unavailable"))
        return
      }
      scope.enqueue(on: .main) {
        post(pid, chords, clampedInterval, scope.isCurrent)
        reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
      }
    case .running(let bundleIDs):
      scope.enqueue(on: .main) {
        for bid in bundleIDs {
          let matches = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
          if let app = matches.first(where: { !$0.isTerminated && $0.processIdentifier > 0 }) {
            reply(
              Self.okOutcome(
                ProtocolV1.HostAppLookupReply(
                  pid: app.processIdentifier, bundleID: bid, active: app.isActive)))
            return
          }
        }
        reply(Self.okOutcome(ProtocolV1.HostAppLookupReply()))
      }
    case .installed(let bundleIDs):
      scope.enqueue(on: .main) {
        for bid in bundleIDs {
          if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            reply(Self.okOutcome(ProtocolV1.HostAppInstalledReply(bundleID: bid, path: url.path)))
            return
          }
        }
        reply(Self.okOutcome(ProtocolV1.HostAppInstalledReply()))
      }
    case .launch(let bundleID):
      scope.enqueue(on: .main) { [weak self] in
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
          .first(where: { !$0.isTerminated && $0.processIdentifier > 0 })
        {
          RunningApplicationActivation.activate(app, options: [.activateAllWindows])
          self?.onPendingAppActivation?(app, "plugin_launch")
          reply(
            Self.okOutcome(
              ProtocolV1.HostAppLookupReply(
                pid: app.processIdentifier, bundleID: bundleID, active: true)))
          return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
          reply(.error("application not installed: \(bundleID)"))
          return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { app, error in
          scope.enqueue(on: .main) {
            if let app, app.processIdentifier > 0 {
              self?.onPendingAppActivation?(app, "plugin_launch")
              reply(
                Self.okOutcome(
                  ProtocolV1.HostAppLookupReply(
                    pid: app.processIdentifier, bundleID: bundleID, active: app.isActive)))
            } else {
              reply(.error(error?.localizedDescription ?? "failed to launch \(bundleID)"))
            }
          }
        }
      }
    case .runningAll:
      scope.enqueue(on: .main) { [weak self] in
        let flashPID = ProcessInfo.processInfo.processIdentifier
        let frontmostPID = self?.onNormalModeTargetRequested?()?.pid
        let apps = NSWorkspace.shared.runningApplications.compactMap {
          app -> ProtocolV1.HostRunningAppEntry? in
          guard !app.isTerminated, app.processIdentifier > 0 else { return nil }
          return ProtocolV1.HostRunningAppEntry(
            pid: app.processIdentifier,
            bundleID: app.bundleIdentifier,
            localizedName: app.localizedName,
            isHidden: app.isHidden)
        }
        reply(
          Self.okOutcome(
            ProtocolV1.HostAppRunningAllReply(
              flashPID: flashPID, frontmostPID: frontmostPID, apps: apps)))
      }
    case .hide(let pid):
      guard !PluginSensitiveTarget.isBlocked(pid: pid) else {
        reply(.error("host.app hide refused for protected application"))
        return
      }
      scope.enqueue(on: .main) {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
          reply(.error("no running app for pid"))
          return
        }
        app.hide()
        reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
      }
    case .unhide(let pid, let allWindows):
      guard !PluginSensitiveTarget.isBlocked(pid: pid) else {
        reply(.error("host.app unhide refused for protected application"))
        return
      }
      scope.enqueue(on: .main) { [weak self] in
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
          reply(.error("no running app for pid"))
          return
        }
        if app.isHidden { app.unhide() }
        let options: NSApplication.ActivationOptions = allWindows ? [.activateAllWindows] : []
        RunningApplicationActivation.activate(
          app, options: options, restoringMinimizedWindows: true)
        self?.onPendingAppActivation?(app, "plugin_unhide")
        reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
      }
    case .launchQuery(let query):
      scope.enqueue(on: .main) { [weak self] in
        guard let url = HostWindows.resolveApplicationURL(for: query) else {
          reply(Self.okOutcome(ProtocolV1.HostAppLookupReply()))
          return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        cfg.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { app, error in
          scope.enqueue(on: .main) {
            if let app, app.processIdentifier > 0 {
              self?.onPendingAppActivation?(app, "plugin_launch_query")
              reply(
                Self.okOutcome(
                  ProtocolV1.HostAppLookupReply(
                    pid: app.processIdentifier,
                    bundleID: app.bundleIdentifier,
                    active: app.isActive)))
            } else {
              reply(.error(error?.localizedDescription ?? "failed to launch \(query)"))
            }
          }
        }
      }
    }
  }

  private func hostWifi(
    requestAuthorization: Bool,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    guard let wifiInfoProvider else {
      reply(Self.okOutcome(ProtocolV1.HostWifiReply(authorized: false)))
      return
    }
    let allowPrompt = requestAuthorization && scope.servesUser()
    scope.enqueue(on: .main) {
      wifiInfoProvider.fetchInfo(requestAuthorization: allowPrompt) { info in
        reply(Self.okOutcome(info))
      }
    }
  }

  private func hostPower(
    _ op: ProtocolV1.HostPowerParams,
    pluginID: String,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    guard scope.isCurrent() else { return }
    switch op {
    case .acquire(let seconds):
      switch powerAssertions.acquire(pluginID: pluginID, seconds: seconds) {
      case .success(let ids):
        reply(Self.okOutcome(ProtocolV1.HostPowerAcquireReply(ids: ids)))
      case .failure(let error):
        let hex = String(format: "0x%08x", UInt32(bitPattern: error.status))
        reply(.error("power assertion failed (\(hex))"))
      }
    case .release(let ids):
      powerAssertions.release(pluginID: pluginID, ids: ids)
      reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
    }
  }

  private func hostProcessTable(
    _ op: ProtocolV1.HostProcessTableParams,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    guard let table = processTable else {
      reply(.error("process table unavailable"))
      return
    }
    scope.enqueue(on: table.queue) {
      switch op {
      case .parents:
        let pairs = table.parents()
        reply(
          Self.okOutcome(
            ProtocolV1.HostProcessParentsReply(
              pids: pairs.map(\.pid), ppids: pairs.map(\.ppid))))
      case .list(let pids, let includeNames):
        let snap = table.list(pids: pids, includeNames: includeNames ?? false)
        reply(Self.okOutcome(Self.wireProcessSnapshot(snap, includeBundleInfo: false)))
      case .tree(let root):
        let snap = table.tree(root: root)
        reply(Self.okOutcome(Self.wireProcessSnapshot(snap, includeBundleInfo: true)))
      }
    }
  }

  private static func wireProcessSnapshot(
    _ snap: HostProcessTable.Snapshot,
    includeBundleInfo: Bool
  ) -> ProtocolV1.HostProcessSnapshotReply {
    let entries = snap.processes.map { proc in
      ProtocolV1.HostProcessEntry(
        pid: proc.pid,
        cpuNs: proc.usage.cpuNs,
        residentBytes: proc.usage.residentBytes,
        diskReadBytes: proc.usage.diskReadBytes,
        diskWriteBytes: proc.usage.diskWriteBytes,
        startAbstime: proc.usage.startAbstime,
        name: proc.name,
        threads: proc.detail.map { Int32($0.threads) },
        sockets: proc.detail.map { Int32($0.sockets) })
    }
    var bundlePath: String?
    var bundleID: String?
    var bundleVersion: String?
    if includeBundleInfo, let execPath = snap.path, !execPath.isEmpty {
      let parent = (execPath as NSString).deletingLastPathComponent
      let suffix = "/Contents/MacOS"
      if parent.hasSuffix(suffix) {
        let candidate = String(parent.dropLast(suffix.count))
        if !candidate.isEmpty {
          bundlePath = candidate
          let url = URL(fileURLWithPath: candidate) as CFURL
          if let info = CFBundleCopyInfoDictionaryInDirectory(url) as? [String: Any] {
            let identifier = (info["CFBundleIdentifier"] as? String ?? "").trimmed
            if !identifier.isEmpty { bundleID = identifier }
            let version = (info["CFBundleShortVersionString"] as? String ?? "").trimmed
            let build = (info["CFBundleVersion"] as? String ?? "").trimmed
            if version.isEmpty {
              if !build.isEmpty { bundleVersion = build }
            } else if build.isEmpty || build == version {
              bundleVersion = version
            } else {
              bundleVersion = "\(version) (\(build))"
            }
          }
        }
      }
    }
    return ProtocolV1.HostProcessSnapshotReply(
      atNs: snap.at,
      processes: entries,
      path: snap.path,
      startedAt: snap.startedAt.map(Int64.init),
      truncated: snap.truncated,
      totalMemoryBytes: includeBundleInfo ? ProcessInfo.processInfo.physicalMemory : nil,
      bundlePath: bundlePath,
      bundleID: bundleID,
      bundleVersion: bundleVersion)
  }

  private func hostHardware(
    _ op: ProtocolV1.HostHardwareParams,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    let metrics = hardwareMetrics
    scope.enqueue(on: metrics.queue) {
      switch op {
      case .cpu:
        switch metrics.provider.cpu() {
        case .success(let value): reply(Self.okOutcome(value))
        case .failure(let error): reply(.error(error.message))
        }
      case .gpu:
        switch metrics.provider.gpu() {
        case .success(let value): reply(Self.okOutcome(value))
        case .failure(let error): reply(.error(error.message))
        }
      case .memory:
        switch metrics.provider.memory() {
        case .success(let value): reply(Self.okOutcome(value))
        case .failure(let error): reply(.error(error.message))
        }
      case .storage(let includeVolumes):
        switch metrics.provider.storage(includeVolumes: includeVolumes ?? false) {
        case .success(let value): reply(Self.okOutcome(value))
        case .failure(let error): reply(.error(error.message))
        }
      case .interfaces:
        switch metrics.provider.interfaces() {
        case .success(let value): reply(Self.okOutcome(value))
        case .failure(let error): reply(.error(error.message))
        }
      case .routes(let family):
        switch metrics.provider.routes(family: family) {
        case .success(let value): reply(Self.okOutcome(value))
        case .failure(let error): reply(.error(error.message))
        }
      case .power(let includeSmartBattery):
        switch metrics.provider.power(includeSmartBattery: includeSmartBattery ?? false) {
        case .success(let value): reply(Self.okOutcome(value))
        case .failure(let error): reply(.error(error.message))
        }
      }
    }
  }

  // MARK: - System actions, audio, app items, calendar, process signals

  private func hostSystem(
    _ action: HostSystemAction,
    pluginID: String,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    guard let performer = systemActions else {
      reply(.error("system actions unavailable"))
      return
    }
    if action.isDestructive, !scope.claimConfirmedPerform() {
      FlashLog.warn(
        "[plugin] host.system refused: no confirmed perform in flight",
        fields: ["plugin": pluginID, "action": action.rawValue])
      reply(.error(PluginProtocol.confirmationRequiredError))
      return
    }
    let execution = action.execution
    let targetQueue = HostSystemActions.queue(for: execution)
    nonisolated(unsafe) let systemPerformer = performer
    scope.enqueue(on: targetQueue) {
      if let failure = systemPerformer.perform(execution) {
        FlashLog.warn(
          "[plugin] system action failed: \(failure)",
          fields: ["plugin": pluginID, "action": action.rawValue])
        reply(.error(failure))
      } else {
        FlashLog.info(
          "[plugin] system action",
          fields: ["plugin": pluginID, "action": action.rawValue])
        reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
      }
    }
  }

  private func hostAudio(
    _ params: ProtocolV1.HostAudioParams,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    nonisolated(unsafe) let devices = audioDevices
    scope.enqueue(on: audioQueue) {
      do {
        switch params {
        case .stepVolume(let ticks):
          let percent = try devices.stepOutputVolume(ticks: Int(ticks))
          reply(
            Self.okOutcome(ProtocolV1.HostAudioVolumeReply(percent: Int32(percent), muted: false)))
        case .toggleMute:
          let muted = try devices.toggleOutputMute()
          reply(Self.okOutcome(ProtocolV1.HostAudioVolumeReply(percent: 0, muted: muted)))
        case .outputVolume:
          let vol = try devices.outputVolume()
          reply(
            Self.okOutcome(
              ProtocolV1.HostAudioVolumeReply(percent: Int32(vol.percent), muted: vol.muted)))
        case .list(let rawDirection):
          guard let direction = AudioDeviceDirection(rawValue: rawDirection) else {
            reply(.error("host.audio direction must be input or output"))
            return
          }
          let list = try devices.list(direction: direction)
          let wire = list.map {
            ProtocolV1.HostAudioDevice(uid: $0.uid, name: $0.name, isDefault: $0.isDefault)
          }
          reply(Self.okOutcome(ProtocolV1.HostAudioDevicesReply(devices: wire)))
        case .select(let rawDirection, let uid):
          guard let direction = AudioDeviceDirection(rawValue: rawDirection) else {
            reply(.error("host.audio direction must be input or output"))
            return
          }
          try devices.select(uid: uid, direction: direction)
          reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
        }
      } catch {
        reply(.error(error.localizedDescription))
      }
    }
  }

  private func hostAppItems(
    _ params: ProtocolV1.HostAppItemsParams,
    allowedKinds: [HostAppItemKind],
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    let rawKind: String
    switch params {
    case .access(let k), .requestAccess(let k), .list(let k), .show(let k, _):
      rawKind = k
    }
    guard let kind = HostAppItemKind(rawValue: rawKind) else {
      reply(.error("unknown host.app_items kind: \(rawKind)"))
      return
    }
    guard allowedKinds.contains(kind) else {
      reply(.error("host.app_items kind \(kind.rawValue) is outside app_items_kinds"))
      return
    }
    guard let store = appItems[kind] else {
      reply(.error("\(kind.rawValue) store unavailable"))
      return
    }
    switch params {
    case .access:
      scope.enqueue(on: store.queue) {
        let access = store.access()
        let canRequest = store.canRequestAccess()
        reply(
          Self.okOutcome(
            ProtocolV1.HostAppItemsAccessReply(access: access.wireName, canRequest: canRequest)))
      }
    case .requestAccess:
      guard scope.servesUser() else {
        reply(.error("host.app_items request_access requires an active user action"))
        return
      }
      scope.enqueue(on: store.queue) {
        let canRequest = store.canRequestAccess()
        store.requestAccess { access in
          guard scope.isCurrent() else { return }
          reply(
            Self.okOutcome(
              ProtocolV1.HostAppItemsAccessReply(access: access.wireName, canRequest: canRequest)))
        }
      }
    case .list:
      scope.enqueue(on: store.queue) {
        switch store.list() {
        case .items(let items, let truncated):
          let rows = items.map { item in
            ProtocolV1.HostAppItemRow(
              id: item.id,
              title: item.title,
              list: item.list,
              listIndex: item.listIndex.map(Int32.init),
              createdUnix: item.created?.timeIntervalSince1970,
              searchAliases: item.searchAliases)
          }
          reply(
            Self.okOutcome(
              ProtocolV1.HostAppItemsListReply(
                access: GrantAccess.granted.wireName, items: rows, truncated: truncated)))
        case .noAccess(let access):
          reply(
            Self.okOutcome(
              ProtocolV1.HostAppItemsListReply(
                access: access.wireName, items: nil, truncated: nil)))
        case .failed(let message):
          reply(.error(message))
        }
      }
    case .show(_, let id):
      store.show(id: id) { failure in
        guard scope.isCurrent() else { return }
        if let failure {
          reply(.error(failure))
        } else {
          reply(Self.okOutcome(ProtocolV1.OkReply(ok: true)))
        }
      }
    }
  }

  private func hostCalendar(
    _ params: ProtocolV1.HostCalendarParams,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    guard let events = calendarEvents else {
      reply(.error("calendar store unavailable"))
      return
    }
    switch params {
    case .access:
      scope.enqueue(on: events.queue) {
        reply(Self.okOutcome(ProtocolV1.HostCalendarAccessReply(access: events.access().wireName)))
      }
    case .requestAccess:
      scope.enqueue(on: events.queue) {
        events.requestAccess { access in
          guard scope.isCurrent() else { return }
          reply(Self.okOutcome(ProtocolV1.HostCalendarAccessReply(access: access.wireName)))
        }
      }
    case .list(let fromUnix, let toUnix, let calendars):
      scope.enqueue(on: events.queue) {
        let start = Date(timeIntervalSince1970: fromUnix)
        let end = Date(timeIntervalSince1970: toUnix)
        switch events.list(from: start, to: end, calendars: calendars) {
        case .events(let list, let truncated):
          let rows = list.map { ev in
            let url = ev.url.flatMap { $0.utf8.count <= PluginProtocol.maxURLBytes ? $0 : nil }
            let location = ev.location.flatMap {
              $0.utf8.count <= PluginProtocol.maxURLBytes ? $0 : nil
            }
            return ProtocolV1.HostCalendarEventRow(
              id: ev.id,
              title: HostCalendarEvents.cut(ev.title, toBytes: PluginProtocol.maxTitleBytes),
              startUnix: ev.start.timeIntervalSince1970,
              endUnix: ev.end.timeIntervalSince1970,
              isAllDay: ev.isAllDay,
              calendar: ev.calendar,
              declined: ev.declined,
              canceled: ev.canceled,
              url: url,
              location: location,
              notesLinks: HostCalendarEvents.linkRuns(in: ev.notes ?? ""))
          }
          reply(
            Self.okOutcome(
              ProtocolV1.HostCalendarListReply(
                access: GrantAccess.granted.wireName, events: rows, truncated: truncated)))
        case .noAccess(let access):
          reply(
            Self.okOutcome(
              ProtocolV1.HostCalendarListReply(
                access: access.wireName, events: nil, truncated: nil)))
        case .failed(let message):
          reply(.error(message))
        }
      }
    }
  }

  private func hostProcessSignal(
    signal: HostProcessSignal,
    targets: [ProtocolV1.HostProcessSignalTarget],
    pluginID: String,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    guard let signals = processSignals else {
      reply(.error("process signalling unavailable"))
      return
    }
    guard scope.claimConfirmedPerform() else {
      FlashLog.warn(
        "[plugin] host.process_signal refused: no confirmed perform in flight",
        fields: ["plugin": pluginID, "signal": signal.rawValue])
      reply(.error(PluginProtocol.confirmationRequiredError))
      return
    }
    nonisolated(unsafe) let signaller = signals
    let table = processTable
    scope.enqueue(on: HostProcessSignals.queue) {
      let ownPID = getpid()
      let verifyPids = targets.compactMap { $0.expectedStartAbstime != nil ? $0.pid : nil }
      var liveStarts: [pid_t: UInt64] = [:]
      if !verifyPids.isEmpty, let table {
        let snap = table.queue.sync { table.list(pids: verifyPids, includeNames: false) }
        for proc in snap.processes {
          liveStarts[proc.pid] = proc.usage.startAbstime
        }
      }
      var results: [ProtocolV1.HostProcessSignalResult] = []
      results.reserveCapacity(targets.count)
      for target in targets {
        if let refusal = HostProcessSignals.refusal(of: target.pid, own: ownPID) {
          results.append(
            ProtocolV1.HostProcessSignalResult(
              pid: target.pid, ok: false, notFound: false, error: refusal))
          continue
        }
        if let expected = target.expectedStartAbstime {
          guard liveStarts[target.pid] == expected else {
            results.append(
              ProtocolV1.HostProcessSignalResult(
                pid: target.pid, ok: false, notFound: true,
                error: "no process with pid \(target.pid)"))
            continue
          }
        }
        if let failure = signaller.send(signal, to: target.pid) {
          let isNotFound = failure.lowercased().contains("no such process")
          results.append(
            ProtocolV1.HostProcessSignalResult(
              pid: target.pid, ok: false, notFound: isNotFound,
              error: isNotFound ? "no process with pid \(target.pid)" : failure))
        } else {
          results.append(
            ProtocolV1.HostProcessSignalResult(
              pid: target.pid, ok: true, notFound: false, error: nil))
        }
      }
      reply(Self.okOutcome(ProtocolV1.HostProcessSignalReply(results: results)))
    }
  }
}

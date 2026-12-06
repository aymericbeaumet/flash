import FlashCore
import Foundation

enum PluginHostAppleScript {
  private static let workQueue = DispatchQueue(
    label: "flash.plugin.applescript.work", qos: .userInitiated, attributes: .concurrent)
  private static let gateQueue = DispatchQueue(
    label: "flash.plugin.applescript.gate", qos: .userInitiated)

  /// Non-blocking per-plugin concurrency gate: queues excess requests in memory
  /// with deadline timers instead of blocking GCD worker threads on a semaphore.
  private final class PluginSlotGate {
    struct Waiter {
      let id: UInt64
      let deadline: DispatchTime
      let run: (Double) -> Void
      let onTimeout: () -> Void
      var timer: DispatchWorkItem?
    }
    var inFlight = 0
    var nextWaiterID: UInt64 = 0
    var waiters: [Waiter] = []
  }

  private static var gatesByPlugin: [String: PluginSlotGate] = [:]

  /// Release per-plugin AppleScript gate state when a plugin stops or unloads.
  static func pluginStopped(pluginID: String) {
    gateQueue.async {
      guard let gate = gatesByPlugin.removeValue(forKey: pluginID) else { return }
      for waiter in gate.waiters {
        waiter.timer?.cancel()
      }
      gate.waiters.removeAll()
    }
  }

  private static func acquireSlot(
    pluginID: String,
    deadline: DispatchTime,
    scope: PluginHostRequestScope,
    onTimeout: @escaping () -> Void,
    run: @escaping (Double) -> Void
  ) {
    gateQueue.async {
      let gate =
        gatesByPlugin[pluginID]
        ?? {
          let g = PluginSlotGate()
          gatesByPlugin[pluginID] = g
          return g
        }()
      let now = DispatchTime.now().uptimeNanoseconds
      guard now < deadline.uptimeNanoseconds else {
        if scope.isCurrent() { onTimeout() }
        return
      }
      if gate.inFlight < PluginProtocol.appleScriptConcurrency {
        gate.inFlight += 1
        let remaining = Double(deadline.uptimeNanoseconds - now) / 1_000_000_000
        run(max(0.001, remaining))
        return
      }
      gate.nextWaiterID &+= 1
      let waiterID = gate.nextWaiterID
      let timer = DispatchWorkItem {
        guard let g = gatesByPlugin[pluginID],
          let idx = g.waiters.firstIndex(where: { $0.id == waiterID })
        else { return }
        let expired = g.waiters.remove(at: idx)
        if scope.isCurrent() { expired.onTimeout() }
      }
      gate.waiters.append(
        PluginSlotGate.Waiter(
          id: waiterID, deadline: deadline, run: run, onTimeout: onTimeout, timer: timer))
      gateQueue.asyncAfter(deadline: deadline, execute: timer)
    }
  }

  private static func releaseSlot(pluginID: String) {
    gateQueue.async {
      guard let gate = gatesByPlugin[pluginID] else { return }
      gate.inFlight = max(0, gate.inFlight - 1)
      while gate.inFlight < PluginProtocol.appleScriptConcurrency, !gate.waiters.isEmpty {
        let next = gate.waiters.removeFirst()
        next.timer?.cancel()
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < next.deadline.uptimeNanoseconds else {
          next.onTimeout()
          continue
        }
        gate.inFlight += 1
        let remaining = Double(next.deadline.uptimeNanoseconds - now) / 1_000_000_000
        next.run(max(0.001, remaining))
      }
    }
  }

  private static func requestedTimeoutMs(in params: ProtocolV1.HostAeParams) -> UInt32? {
    switch params {
    case .browserTabs(_, let t),
      .browserSelect(_, _, _, _, _, let t),
      .browserTabIndex(_, _, let t),
      .browserTabMove(_, _, let t),
      .shortcutsList(let t),
      .shortcutRun(_, let t),
      .chatSubmit(_, let t),
      .mediaNowPlaying(_, _, let t):
      return t
    }
  }

  static func handle(
    _ params: ProtocolV1.HostAeParams,
    targets: [String],
    browsers: BrowserEngineTable,
    pluginID: String,
    scope: PluginHostRequestScope,
    runner: @escaping (String, TimeInterval) -> AppleScriptOutput = AppleScriptRunner.run,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    var timeoutMs = PluginProtocol.appleScriptDefaultTimeoutMs
    if let requested = requestedTimeoutMs(in: params) {
      let value = Int(requested)
      guard value >= 1, value <= PluginProtocol.appleScriptMaxTimeoutMs else {
        reply(
          .error(
            "host.ae timeout_ms must be an integer 1-\(PluginProtocol.appleScriptMaxTimeoutMs)"))
        return
      }
      timeoutMs = value
    }
    let script: String
    switch PluginAppleScriptOperation.script(params, targets: targets, browsers: browsers) {
    case .success(let value): script = value
    case .failure(let refusal):
      reply(.error(refusal.message))
      return
    }
    guard script.utf8.count <= PluginProtocol.maxAppleScriptScriptBytes else {
      reply(.error("operation exceeds the host.ae source cap"))
      return
    }
    let startedAt = DispatchTime.now()
    let deadline = startedAt + .milliseconds(timeoutMs)
    let timedOut = ProtocolV1.ReplyOutcome.error("applescript timed out timeout_ms=\(timeoutMs)")
    acquireSlot(
      pluginID: pluginID,
      deadline: deadline,
      scope: scope,
      onTimeout: {
        if scope.isCurrent() { reply(timedOut) }
      },
      run: { remaining in
        workQueue.async {
          defer { releaseSlot(pluginID: pluginID) }
          guard scope.isCurrent() else { return }
          let output = runner(script, remaining)
          guard scope.isCurrent() else { return }
          let elapsedMs = Int(
            Double(DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000)
          reply(result(of: output, timedOut: timedOut, pluginID: pluginID, elapsedMs: elapsedMs))
        }
      })
  }

  private static func result(
    of output: AppleScriptOutput,
    timedOut: ProtocolV1.ReplyOutcome,
    pluginID: String,
    elapsedMs: Int
  ) -> ProtocolV1.ReplyOutcome {
    let oversized = ProtocolV1.ReplyOutcome.error(
      "result exceeds the \(PluginProtocol.maxAppleScriptResultBytes) byte host.ae cap")
    if output.ok {
      var bytes = Array(output.stdout.utf8)
      if bytes.last == 0x0A { bytes.removeLast() }
      guard bytes.count <= PluginProtocol.maxAppleScriptResultBytes else {
        FlashLog.debug(
          "[plugin] host.ae result oversized bytes=\(bytes.count) elapsed_ms=\(elapsedMs)",
          fields: ["plugin": pluginID, "bytes": "\(bytes.count)", "elapsed_ms": "\(elapsedMs)"])
        return oversized
      }
      FlashLog.debug(
        "[plugin] host.ae ok elapsed_ms=\(elapsedMs)",
        fields: ["plugin": pluginID, "bytes": "\(bytes.count)", "elapsed_ms": "\(elapsedMs)"])
      let text = String(decoding: bytes, as: UTF8.self)
      return .ok(ProtocolV1.HostAeReply(result: text).encodeBinary())
    }
    switch output.status {
    case AppleScriptOutput.timeoutStatus:
      FlashLog.debug(
        "[plugin] host.ae timed out elapsed_ms=\(elapsedMs)",
        fields: ["plugin": pluginID, "elapsed_ms": "\(elapsedMs)"])
      return timedOut
    case AppleScriptOutput.outputLimitStatus:
      return oversized
    default:
      let line = output.stderr.split(separator: "\n").first.map { String($0).trimmed } ?? ""
      let code = AppleScriptOutput.errorNumber(in: line).map(String.init) ?? ""
      FlashLog.debug(
        "[plugin] host.ae failed status=\(output.status) error_code=\(code) elapsed_ms=\(elapsedMs)",
        fields: [
          "plugin": pluginID, "status": "\(output.status)", "error_code": code,
          "elapsed_ms": "\(elapsedMs)",
        ])
      return .error(line.isEmpty ? "applescript failed" : line)
    }
  }
}

extension AppleScriptOutput {
  /// The number osascript's error line ends with: `… (-1743)`.
  static func errorNumber(in line: String) -> Int? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasSuffix(")"), let open = trimmed.lastIndex(of: "(") else { return nil }
    return Int(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
  }
}

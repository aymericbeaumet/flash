import AppKit
import CoreGraphics
import FlashCore
import Foundation

/// Wires `HostWindows` (`host.windows` + `host.navigate` + `tiling.v1` routing)
/// between `PluginManager`, `WindowLayoutManager`, and `SourceRegistry`.
extension AppDelegate {
  func wireHostWindowsBridge() {
    let hostWindows = pluginManager.hostRPC.hostWindows
    windowLayoutManager.hostWindows = hostWindows
    windowLayoutManager.hasWindowEventListener = { [weak self] event in
      self?.pluginManager.hasListener(for: event) ?? false
    }
    windowLayoutManager.onEmitWindowEvent = { [weak self] event in
      DispatchQueue.main.async { [weak self] in
        self?.emitHostEvent(event)
      }
    }
    hostWindows.onUnparkWindows = { [weak self] parked in
      self?.windowLayoutManager.unparkHostWindows(parked)
    }
    hostWindows.onUnparkWindowsSync = { [weak self] parked in
      self?.windowLayoutManager.unparkHostWindows(parked, synchronousTimeout: 2)
    }

    windowLayoutManager.onRouteTilingWindowMove = { [weak self] windowID, position, fallback in
      guard let self,
        let payload = try? JSONSerialization.data(
          withJSONObject: ["window_id": windowID, "position": position])
      else {
        fallback()
        return
      }
      self.pluginManager.invokeServiceFromHost(
        service: "tiling.v1",
        method: "route_window_move",
        payload: payload,
        timeoutMs: 500
      ) { outcome in
        if Self.tilingServiceHandled(outcome) { return }
        fallback()
      }
    }

    windowLayoutManager.onRouteTilingFocusDirectional = {
      [weak self] windowID, direction, fallback in
      guard let self,
        let payload = try? JSONSerialization.data(
          withJSONObject: ["window_id": windowID, "direction": direction.rawValue])
      else {
        fallback()
        return
      }
      self.pluginManager.invokeServiceFromHost(
        service: "tiling.v1",
        method: "focus_directional",
        payload: payload,
        timeoutMs: 500
      ) { outcome in
        if Self.tilingServiceHandled(outcome) { return }
        fallback()
      }
    }

    pluginManager.hostRPC.onPendingAppActivation = { [weak self] app, reason in
      self?.preparePendingApplicationActivation(app, reason: reason)
    }

    pluginManager.hostRPC.onHostNavigate = { [weak self] url, scope, completion in
      scope.enqueue(on: .main) {
        guard let self, let registry = self.registry, registry.canRestoreNavigation(to: url) else {
          completion(false)
          return
        }
        registry.restoreNavigation(to: url) { _ in
          completion(true)
        }
      }
    }

    pluginManager.hostRPC.onHostWindowsRequest = {
      [weak self] pluginID, params, scope, reply in
      guard let self else {
        reply(.error(PluginProtocol.hostClosedError))
        return
      }
      self.handleHostWindowsRequest(
        pluginID: pluginID, params: params, scope: scope, reply: reply)
    }
  }

  private static func tilingServiceHandled(_ outcome: ProtocolV1.ReplyOutcome) -> Bool {
    guard case .ok(let raw) = outcome,
      let reply = try? ProtocolV1.ServiceCallReply.decodeBinary(raw),
      let json = try? JSONSerialization.jsonObject(with: reply.payload) as? [String: Any],
      json["handled"] as? Bool == true
    else { return false }
    return true
  }

  private func currentActiveScreenIdentity(in screens: [WindowScreenLayout]) -> String? {
    let pointer = NSEvent.mouseLocation
    let overlay = self.overlay
    let focusedFrame =
      overlay.flatMap { panel in MainActor.assumeIsolated { panel.activeWindowBorderFrame } }
      ?? lastFocusedApplicationPID.flatMap { activeWindowBorder.frames[$0] }
    let active =
      focusedFrame.flatMap { WindowMover.screenOwning(frame: $0, screens: screens) }
      ?? screens.first(where: { $0.frame.contains(pointer) })
      ?? screens.first(where: { $0.frame.origin == .zero })
      ?? screens.first
    return active?.identity
  }

  private func handleHostWindowsRequest(
    pluginID: String,
    params: ProtocolV1.HostWindowsParams,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    let hostWindows = pluginManager.hostRPC.hostWindows
    switch params {
    case .screens:
      scope.enqueue(on: .main) { [weak self] in
        guard let self else {
          reply(.error(PluginProtocol.hostClosedError))
          return
        }
        let screens = WindowMover.screenLayouts(
          statusBarReservesSpace: self.statusBarVisible,
          statusBarMonitor: self.config.statusBar.monitor)
        let activeID = self.currentActiveScreenIdentity(in: screens)
        let wire = screens.map { HostWindows.wireScreen($0, activeIdentity: activeID) }
        reply(.ok(ProtocolV1.HostWindowsScreensReply(screens: wire).encodeBinary()))
      }

    case .list:
      windowLayoutManager.listHostWindows(hostWindows: hostWindows) { entries, focusedID in
        guard scope.isCurrent() else { return }
        reply(
          .ok(
            ProtocolV1.HostWindowsListReply(windows: entries, focusedWindowID: focusedID)
              .encodeBinary()))
      }

    case .focused:
      scope.enqueue(on: .main) { [weak self] in
        guard let self else {
          reply(.error(PluginProtocol.hostClosedError))
          return
        }
        guard let context = self.normalModeDispatchContext() else {
          reply(.ok(ProtocolV1.HostWindowsFocusedReply().encodeBinary()))
          return
        }
        let windowInfo = self.windowLayoutManager.focusedWindowInfo(for: context.processID)
        let windowNumber =
          windowInfo?.windowNumber
          ?? HintWindowSnapshot.current(
            pid: context.processID, primaryHeight: ScreenSpace.primaryHeight)?.number
        let windowTitle = windowInfo.flatMap { $0.title.isEmpty ? nil : $0.title }
        let windowID = windowInfo.map { hostWindows.windowID(for: $0.key) }
        let extra = HostWindows.extractMovementContext(
          from: self.movementHistory.current, pid: context.processID)
        let wire = ProtocolV1.HostWindowsFocusedReply(
          pid: context.processID,
          bundleID: context.bundleIdentifier,
          windowID: windowID,
          windowNumber: windowNumber,
          windowTitle: windowTitle,
          tabURL: extra.tabURL,
          tmuxTarget: extra.tmuxTarget)
        reply(.ok(wire.encodeBinary()))
      }

    case .applyBatch(let ops):
      windowLayoutManager.applyHostWindowBatch(
        pluginID: pluginID, ops: ops, hostWindows: hostWindows
      ) { ok in
        guard scope.isCurrent() else { return }
        reply(.ok(ProtocolV1.OkReply(ok: ok).encodeBinary()))
      }

    case .raise(let windowID, let switcher):
      windowLayoutManager.raiseHostWindow(
        windowID: windowID, switcher: switcher ?? false, hostWindows: hostWindows
      ) { ok in
        guard scope.isCurrent() else { return }
        reply(.ok(ProtocolV1.OkReply(ok: ok).encodeBinary()))
      }

    case .placeAppWindow(let pid, let wireFrame, let screenIdentity):
      scope.enqueue(on: .main) { [weak self] in
        guard let self else {
          reply(.error(PluginProtocol.hostClosedError))
          return
        }
        let screens = WindowMover.screenLayouts(
          statusBarReservesSpace: self.statusBarVisible,
          statusBarMonitor: self.config.statusBar.monitor)
        guard
          let screen = screens.first(where: { $0.identity == screenIdentity })
            ?? screens.first(where: { $0.frame.origin == .zero })
            ?? screens.first
        else {
          reply(.ok(ProtocolV1.HostWindowsPlaceReply(placed: false, window: nil).encodeBinary()))
          return
        }
        let frame = HostWindows.cgRect(wireFrame)
        self.windowLayoutManager.placeHostAppWindow(
          pid: pid, frame: frame, screen: screen, screens: screens, hostWindows: hostWindows
        ) { placed, entry in
          guard scope.isCurrent() else { return }
          reply(.ok(ProtocolV1.HostWindowsPlaceReply(placed: placed, window: entry).encodeBinary()))
        }
      }

    case .setManaged(let active, let windowIDs):
      hostWindows.setManaged(pluginID: pluginID, active: active, windowIDs: windowIDs)
      reply(.ok(ProtocolV1.OkReply(ok: true).encodeBinary()))

    case .windowRules:
      windowLayoutManager.windowRulesSnapshot { rules in
        guard scope.isCurrent() else { return }
        reply(.ok(ProtocolV1.HostWindowsRulesReply(rules: rules).encodeBinary()))
      }
    }
  }
}

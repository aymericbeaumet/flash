import AppKit
import FlashCore
import Foundation

/// One-time host-side migration moving existing clipboard history and images
/// from `~/Library/Application Support/Flash/clipboard/` (or legacy
/// `Plugins/clipboard/share/`) into the sandboxed `clipboard` plugin's
/// writable data directory (`Plugins/clipboard/`) before the plugin spawns.
enum ClipboardHistoryMigration {
  static func defaultCoreDirectory() -> URL {
    applicationSupportDirectory().appendingPathComponent("clipboard", isDirectory: true)
  }

  static func legacyShareDirectory() -> URL {
    applicationSupportDirectory().appendingPathComponent(
      "Plugins/clipboard/share", isDirectory: true)
  }

  private static func applicationSupportDirectory() -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Flash", isDirectory: true)
  }

  static func migrateIfNeeded(
    into pluginDataDir: URL,
    from sources: [URL] = [defaultCoreDirectory(), legacyShareDirectory()]
  ) {
    let fm = FileManager.default
    let dstHistory = pluginDataDir.appendingPathComponent("history.json")
    guard !fm.fileExists(atPath: dstHistory.path) else { return }

    guard
      let sourceDir = sources.first(where: {
        fm.fileExists(atPath: $0.appendingPathComponent("history.json").path)
      })
    else { return }

    do {
      try fm.createDirectory(at: pluginDataDir, withIntermediateDirectories: true)
      try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pluginDataDir.path)

      let srcImages = sourceDir.appendingPathComponent("images", isDirectory: true)
      let dstImages = pluginDataDir.appendingPathComponent("images", isDirectory: true)
      if fm.fileExists(atPath: srcImages.path), !fm.fileExists(atPath: dstImages.path) {
        try fm.copyItem(at: srcImages, to: dstImages)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dstImages.path)
        if let files = try? fm.contentsOfDirectory(at: dstImages, includingPropertiesForKeys: nil) {
          for file in files {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
          }
        }
      }

      let data = try Data(contentsOf: sourceDir.appendingPathComponent("history.json"))
      try PrivateFile.write(data, to: dstHistory)
      FlashLog.info(
        "[clipboard] migrated history into plugin data dir",
        fields: ["from": sourceDir.path, "to": pluginDataDir.path])
    } catch {
      FlashLog.error("[clipboard] history migration failed: \(error)")
    }
  }
}

/// Thin host adapter over the sandboxed `clipboard` plugin's internal
/// `clipboard.history.v1` service: backs `clipboard show|delete|pin|unpin|restore`
/// CLI verbs, `/api/clipboard/*` Inspector routes, `host.clipboard` writes,
/// and core register row delivery.
enum ClipboardHistoryPinResult: Equatable, Sendable {
  case changed
  case unchanged
  case missing
  case full(capacity: Int)
  case failed
}

extension AppDelegate {
  static let clipboardMaxCapacity = 10_000
  private static let clipboardService = "clipboard.history.v1"

  static func clipboardPinsFullMessage(_ capacity: Int) -> String {
    "Pins may fill \(capacity - 1) of the \(capacity) clipboard history entries: "
      + "unpin one, or raise [plugins.clipboard] history_size"
  }

  /// Stage any image bytes into the clipboard plugin's data directory and
  /// emit a `core:clipboard.changed` `record` event (called on the monitor's
  /// utility queue).
  func emitClipboardRecordEvent(_ item: ClipboardCapture.Item, dataDir: URL) {
    let id = ClipboardCapture.makeID()
    guard var payload = ClipboardImageStore.storedPayload(for: item, dataDir: dataDir, id: id)
    else { return }
    payload["op"] = "record"
    if payload["mime"] != nil, let image = item.image,
      let size = ClipboardCapture.pixelSize(of: image)
    {
      payload["width"] = size.width
      payload["height"] = size.height
    }
    emitHostEvent(PluginEvent(.clipboardChanged, payload: payload))
    DispatchQueue.main.async { [weak self] in self?.debugStateDidChange() }
  }

  /// Host handler for `host.clipboard` (`clipboard_write` capability).
  /// Loads image bytes safely from the calling plugin's data directory, writes
  /// to `NSPasteboard.general`, and optionally pastes into `targetPID` or the
  /// focused app.
  func handleHostClipboardWrite(
    pluginID: String,
    params: ProtocolV1.HostClipboardParams,
    scope: PluginHostRequestScope,
    completion: @escaping (Bool) -> Void
  ) {
    switch params {
    case .write(
      let id, let kind, let text, let html, let files, let mime, let plain, let paste,
      let targetPID):
      let dataDir = pluginManager.dataDir(for: pluginID)
      let needsImage = mime != nil && !(plain && !text.isEmpty)
      nonisolated(unsafe) let completion = completion
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        guard scope.isCurrent() else { return }
        var imageData: Data?
        if needsImage, let mime,
          let url = ClipboardImageStore.fileURL(dataDir: dataDir, id: id, mime: mime)
        {
          imageData = try? Data(contentsOf: url)
        }
        if kind == "image", imageData?.isEmpty != false {
          DispatchQueue.main.async { completion(false) }
          return
        }
        let entry = ClipboardEntryPayload(
          id: id, kind: kind, text: text, html: html, files: files ?? [],
          mime: imageData == nil ? nil : mime, image: imageData)
        DispatchQueue.main.async { [weak self] in
          guard let self, scope.isCurrent() else { return }
          guard paste else {
            let written = ClipboardRestore.write(entry, plain: plain)
            if let targetPID {
              self.returnToCommandTarget(targetPID) { _, _ in }
            }
            completion(written)
            return
          }
          if let targetPID {
            self.returnToCommandTarget(targetPID) { [weak self] pid, target in
              guard let self, scope.isCurrent() else { return }
              guard !target.isTerminated, target.isActive,
                !PluginSensitiveTarget.isBlocked(pid: pid),
                ClipboardRestore.write(entry, plain: plain)
              else {
                completion(false)
                return
              }
              self.pasteFromClipboard(into: target, pid: pid)
              completion(true)
            }
          } else {
            guard ClipboardRestore.write(entry, plain: plain) else {
              completion(false)
              return
            }
            self.performMappedCommand(.clipboardPaste) { outcome in
              completion(outcome == .performed || outcome == .chordSent)
            }
          }
        }
      }
    }
  }

  /// Query one page of clipboard history from `clipboard.history.v1`.
  func queryClipboardHistoryPage(
    offset: Int, completion: @escaping (ClipboardHistoryPage?) -> Void
  ) {
    guard (0...Self.clipboardMaxCapacity).contains(offset),
      let body = try? JSONSerialization.data(withJSONObject: ["offset": offset])
    else {
      DispatchQueue.main.async { completion(nil) }
      return
    }
    nonisolated(unsafe) let completion = completion
    pluginManager.invokeServiceFromHost(
      service: Self.clipboardService, method: "page", payload: body, timeoutMs: 3_000
    ) { outcome in
      let page: ClipboardHistoryPage? = {
        guard case .ok(let data) = outcome,
          let wireReply = try? ProtocolV1.ServiceCallReply.decodeBinary(data),
          let decoded = try? JSONDecoder().decode(
            ClipboardHistoryPage.self, from: wireReply.payload)
        else { return nil }
        return decoded
      }()
      DispatchQueue.main.async { completion(page) }
    }
  }

  /// Delete one clipboard history entry via `clipboard.history.v1`.
  func deleteClipboardHistoryID(_ id: String, completion: @escaping (Bool) -> Void) {
    guard ClipboardCapture.isEntryID(id),
      let body = try? JSONSerialization.data(withJSONObject: ["id": id])
    else {
      DispatchQueue.main.async { completion(false) }
      return
    }
    nonisolated(unsafe) let completion = completion
    pluginManager.invokeServiceFromHost(
      service: Self.clipboardService, method: "delete", payload: body, timeoutMs: 3_000
    ) { outcome in
      let ok: Bool = {
        guard case .ok(let data) = outcome,
          let wireReply = try? ProtocolV1.ServiceCallReply.decodeBinary(data),
          let json = try? JSONSerialization.jsonObject(with: wireReply.payload) as? [String: Any]
        else { return false }
        return json["ok"] as? Bool == true
      }()
      DispatchQueue.main.async { completion(ok) }
    }
  }

  /// Pin or unpin one clipboard history entry via `clipboard.history.v1`.
  func setClipboardHistoryPinned(
    id: String, _ pinned: Bool, completion: @escaping (ClipboardHistoryPinResult) -> Void
  ) {
    guard ClipboardCapture.isEntryID(id),
      let body = try? JSONSerialization.data(withJSONObject: ["id": id, "pinned": pinned])
    else {
      DispatchQueue.main.async { completion(.missing) }
      return
    }
    nonisolated(unsafe) let completion = completion
    pluginManager.invokeServiceFromHost(
      service: Self.clipboardService, method: "pin", payload: body, timeoutMs: 3_000
    ) { outcome in
      let result: ClipboardHistoryPinResult = {
        guard case .ok(let data) = outcome,
          let wireReply = try? ProtocolV1.ServiceCallReply.decodeBinary(data),
          let json = try? JSONSerialization.jsonObject(with: wireReply.payload) as? [String: Any],
          let status = json["status"] as? String
        else { return .failed }
        switch status {
        case "changed": return .changed
        case "unchanged": return .unchanged
        case "missing": return .missing
        case "full": return .full(capacity: json["capacity"] as? Int ?? 1_000)
        default: return .failed
        }
      }()
      DispatchQueue.main.async { completion(result) }
    }
  }

  /// Handle the resident clipboard history commands: `show`, `delete`, `pin`, `unpin`.
  func performClipboardHistoryCommand(
    subcommand: String, args: [String],
    completion: @escaping (_ ok: Bool, _ output: String?) -> Void
  ) -> Bool {
    switch subcommand.lowercased() {
    case "show":
      let offset: Int
      switch args {
      case []: offset = 0
      case _ where args.count == 1:
        let arg = args[0]
        guard let raw = arg.lowercased().hasPrefix("offset=") ? String(arg.dropFirst(7)) : nil,
          !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
          let parsed = Int(raw), (0...Self.clipboardMaxCapacity).contains(parsed)
        else {
          completion(false, nil)
          return true
        }
        offset = parsed
      default:
        completion(false, nil)
        return true
      }
      queryClipboardHistoryPage(offset: offset) { page in
        guard let page, let data = try? JSONEncoder().encode(page),
          let json = String(data: data, encoding: .utf8)
        else {
          completion(false, nil)
          return
        }
        completion(true, json)
      }
      return true
    case "delete":
      guard let id = Self.clipboardEntryID(args) else {
        completion(false, nil)
        return true
      }
      deleteClipboardHistoryID(id) { deleted in completion(deleted, nil) }
      return true
    case "pin", "unpin":
      guard let id = Self.clipboardEntryID(args) else {
        completion(false, nil)
        return true
      }
      setClipboardHistoryPinned(id: id, subcommand.lowercased() == "pin") { result in
        switch result {
        case .changed, .unchanged: completion(true, nil)
        case .full(let capacity): completion(false, Self.clipboardPinsFullMessage(capacity))
        case .missing, .failed: completion(false, nil)
        }
      }
      return true
    default: return false
    }
  }

  private static func clipboardEntryID(_ args: [String]) -> String? {
    guard args.count == 1 else { return nil }
    let id = args[0].hasPrefix("id=") ? String(args[0].dropFirst(3)) : args[0]
    return ClipboardCapture.isEntryID(id) ? id : nil
  }

  /// Clear clipboard history entries (`keepPinned: true` keeps pinned rows) via `clipboard.history.v1`.
  func clearClipboardHistory(keepPinned: Bool, completion: @escaping (Bool) -> Void) {
    guard let body = try? JSONSerialization.data(withJSONObject: ["keep_pinned": keepPinned]) else {
      DispatchQueue.main.async { completion(false) }
      return
    }
    nonisolated(unsafe) let completion = completion
    pluginManager.invokeServiceFromHost(
      service: Self.clipboardService, method: "clear", payload: body, timeoutMs: 3_000
    ) { outcome in
      let ok: Bool = {
        guard case .ok(let data) = outcome,
          let wireReply = try? ProtocolV1.ServiceCallReply.decodeBinary(data),
          let json = try? JSONSerialization.jsonObject(with: wireReply.payload) as? [String: Any],
          let flag = json["ok"] as? Bool
        else { return false }
        return flag
      }()
      DispatchQueue.main.async { completion(ok) }
    }
  }

  /// `clipboard restore --id=<id> [--paste] [--plain]` routed to `clipboard.history.v1`.
  func restoreClipboardEntry(
    id: String, paste: Bool, plain: Bool, completion: @escaping (Bool) -> Void
  ) {
    guard ClipboardCapture.isEntryID(id),
      let body = try? JSONSerialization.data(
        withJSONObject: ["id": id, "paste": paste, "plain": plain])
    else {
      completion(false)
      return
    }
    nonisolated(unsafe) let completion = completion
    pluginManager.invokeServiceFromHost(
      service: Self.clipboardService, method: "restore", payload: body, timeoutMs: 5_000
    ) { outcome in
      let ok: Bool = {
        guard case .ok(let data) = outcome,
          let wireReply = try? ProtocolV1.ServiceCallReply.decodeBinary(data),
          let json = try? JSONSerialization.jsonObject(with: wireReply.payload) as? [String: Any]
        else { return false }
        return json["ok"] as? Bool == true
      }()
      DispatchQueue.main.async { completion(ok) }
    }
  }

  /// Deliver a selected Vim named register row from `RegisterFlashlightSource`.
  func deliverRegisterRow(
    _ row: Candidate, _ delivery: ClipboardRowDelivery, targetPID: pid_t?
  ) {
    let payload = row.sourcePayload ?? ""
    let text = registers.read(register: payload) ?? ""
    switch delivery {
    case .copy:
      if !text.isEmpty { NormalModeDispatcher.copy(text) }
      returnToCommandTarget(targetPID) { _, _ in }
    case .paste, .pastePlain:
      guard !text.isEmpty else { return returnToCommandTarget(targetPID) { _, _ in } }
      returnToCommandTarget(targetPID) { [weak self] pid, target in
        guard let self, let giveBack = self.borrowPasteboard(for: text) else { return }
        self.pasteFromClipboard(into: target, pid: pid)
        giveBack()
      }
    }
  }
}

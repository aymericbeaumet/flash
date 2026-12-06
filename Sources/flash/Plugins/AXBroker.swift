import AppKit
import ApplicationServices
import FlashCore
import Foundation

/// CoreFoundation equality for AX elements is stable across independently
/// created handles for the same accessibility object.
struct AXElementIdentitySet {
  private var identities: Set<AnyHashable> = []

  mutating func insert(_ element: AXUIElement) -> Bool {
    identities.insert(AnyHashable(element)).inserted
  }
}

/// Host-side Accessibility broker. Owns the single TCC grant and every live
/// `AXUIElement` handle. Serves columnar `ProtocolV1.AxColumnarSnapshot` walks
/// (windows and menu_bar) and handle mutations (`perform`, `set`,
/// `select_child`) with owner- and tree-scoped handle lifetimes and single-lock
/// batch registration.
final class AXBroker {
  static let snapshotTimeoutMs = ProtocolV1.AxSnapshot.timeoutMs
  static let defaultMaxNodes = ProtocolV1.AxSnapshot.defaultMaxNodes

  private enum SnapshotFailure: String, Error {
    case timedOut = "accessibility snapshot timed out"
    case failed = "accessibility snapshot failed"
    case cancelled = "accessibility snapshot cancelled"
  }

  private enum Tree {
    case windows
    case menuBar
  }

  private struct Entry {
    let owner: String
    let pid: pid_t
    let tree: Tree
    let element: AXUIElement
  }

  private let queue = DispatchQueue(label: "flash.ax.broker", qos: .userInitiated)
  private let menuBarQueue = DispatchQueue(label: "flash.ax.broker.menubar", qos: .userInitiated)
  private let registryLock = NSLock()
  private var entries: [UInt64: Entry] = [:]
  private var nextHandle: UInt64 = 0
  private var terminated: Set<pid_t> = []
  private let roots: (AXUIElement) -> [AXUIElement]
  private let menuBarOwner: () -> pid_t?
  private let menuBar: (AXUIElement) -> AXUIElement?
  private let extrasMenuBars: (AXUIElement) -> [AXUIElement]
  private let now: () -> DispatchTime
  private let readAttributes: (AXUIElement, [String]) -> (AXError, CFArray?)
  private let performAction: (AXUIElement, String) -> AXError
  private let primaryScreenHeight: () -> CGFloat

  init(
    roots: @escaping (AXUIElement) -> [AXUIElement] = AXBroker.windows(of:),
    menuBarOwner: @escaping () -> pid_t? = AXBroker.menuBarOwner,
    menuBar: ((AXUIElement) -> AXUIElement?)? = nil,
    extrasMenuBars: ((AXUIElement) -> [AXUIElement])? = nil,
    now: @escaping () -> DispatchTime = DispatchTime.now,
    readAttributes: @escaping (AXUIElement, [String]) -> (AXError, CFArray?) = AXBroker
      .readAttributes,
    performAction: @escaping (AXUIElement, String) -> AXError = AXBroker.performAction,
    primaryScreenHeight: @escaping () -> CGFloat = { ScreenSpace.primaryHeight }
  ) {
    self.roots = roots
    self.menuBarOwner = menuBarOwner
    if menuBar == nil && extrasMenuBars == nil {
      self.menuBar = AXMenuBar.element(of:)
      self.extrasMenuBars = AXMenuBar.systemExtrasElements(for:)
    } else {
      self.menuBar = menuBar ?? AXMenuBar.element(of:)
      self.extrasMenuBars = extrasMenuBars ?? { _ in [] }
    }
    self.now = now
    self.readAttributes = readAttributes
    self.performAction = performAction
    self.primaryScreenHeight = primaryScreenHeight
  }

  static func windows(of app: AXUIElement) -> [AXUIElement] {
    elementArray(app, kAXWindowsAttribute as String)
  }

  static func menuBarOwner() -> pid_t? {
    (NSWorkspace.shared.menuBarOwningApplication ?? NSWorkspace.shared.frontmostApplication)?
      .processIdentifier
  }

  static func performAction(_ element: AXUIElement, _ action: String) -> AXError {
    AXUIElementPerformAction(element, action as CFString)
  }

  private static let defaultFollow = [
    kAXChildrenAttribute as String,
    "AXChildrenInNavigationOrder",
  ]

  private static let standardAttributes: [String] = [
    kAXRoleAttribute as String,
    kAXTitleAttribute as String,
    kAXPositionAttribute as String,
    kAXSizeAttribute as String,
    kAXEnabledAttribute as String,
  ]
  private static let standardAttributeSet: Set<String> = Set(standardAttributes)

  // MARK: - Protocol v1 host.ax dispatch

  func handle(
    _ request: PluginHostRequest.AX,
    pluginID: String,
    scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    switch request {
    case .snapshot(let root, let pid, let follow, let collect, let pruneRoles, let maxNodes):
      let walk = Walk(
        follow: follow.isEmpty ? Self.defaultFollow : follow,
        collect: collect,
        pruneRoles: pruneRoles,
        maxNodes: min(maxNodes ?? Self.defaultMaxNodes, PluginHostRequest.maxAxNodes),
        owner: pluginID,
        deadline: now() + .milliseconds(Self.snapshotTimeoutMs))
      switch root {
      case .windows:
        guard let pid else {
          reply(.error("host.ax snapshot root=windows requires pid"))
          return
        }
        guard !PluginSensitiveTarget.isBlocked(pid: pid) else {
          reply(.error("host.ax snapshot refused for protected application"))
          return
        }
        scope.enqueue(on: queue) { [weak self] in
          guard let self else {
            reply(.error("broker released"))
            return
          }
          self.snapshotColumnar(pid: pid, tree: .windows, walk: walk, scope: scope, reply: reply)
        }
      case .menuBar:
        if let pid {
          guard !PluginSensitiveTarget.isBlocked(pid: pid) else {
            reply(.error("host.ax snapshot refused for protected application"))
            return
          }
          scope.enqueue(on: menuBarQueue) { [weak self] in
            guard let self else {
              reply(.error("broker released"))
              return
            }
            self.snapshotColumnar(
              pid: pid, tree: .menuBar, walk: walk, scope: scope, reply: reply)
          }
        } else {
          scope.enqueue(on: .main) { [weak self] in
            guard let self else {
              reply(.error("broker released"))
              return
            }
            guard let ownerPID = self.menuBarOwner(),
              !PluginSensitiveTarget.isBlocked(pid: ownerPID)
            else {
              let empty = ProtocolV1.AxColumnarSnapshot(
                pid: nil, handles: [], roles: [], titles: [], frames: [], parents: [], enabled: [],
                extra: nil)
              reply(.ok(empty.encodeBinary()))
              return
            }
            scope.enqueue(on: self.menuBarQueue) { [weak self] in
              guard let self else {
                reply(.error("broker released"))
                return
              }
              self.snapshotColumnar(
                pid: ownerPID, tree: .menuBar, walk: walk, scope: scope, reply: reply)
            }
          }
        }
      }
    case .perform(let handle, let action):
      perform(
        handle: handle, action: action ?? (kAXPressAction as String),
        owner: pluginID, scope: scope, reply: reply)
    case .set(let handle, let attribute, let value):
      setAttribute(
        handle: handle, attribute: attribute, flag: value,
        owner: pluginID, scope: scope, reply: reply)
    case .selectChild(let parent, let child):
      selectChild(
        parentHandle: parent, childHandle: child, owner: pluginID, scope: scope, reply: reply)
    }
  }

  // MARK: - Columnar snapshot walk

  private struct Walk {
    let follow: [String]
    let collect: [String]
    let pruneRoles: Set<String>
    let maxNodes: Int
    let owner: String
    let deadline: DispatchTime
  }

  private func snapshotColumnar(
    pid: pid_t, tree: Tree, walk: Walk, scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    let owner = walk.owner
    purge(owner: owner, pid: pid, tree: tree)
    let checkCurrent = {
      guard scope.isCurrent() else { throw SnapshotFailure.cancelled }
      guard self.now() < walk.deadline else { throw SnapshotFailure.timedOut }
    }
    let extraKeys: [String] = {
      var seen = Set<String>()
      var out: [String] = []
      for attr in walk.collect where !Self.standardAttributeSet.contains(attr) {
        if seen.insert(attr).inserted { out.append(attr) }
      }
      return out
    }()
    let primaryHeight = primaryScreenHeight()

    do {
      try checkCurrent()
      let app = AXApp.make(pid: pid)
      let snapshot = try withAccessibilityTree(pid: pid, tree: tree, app: app) {
        app -> ProtocolV1.AxColumnarSnapshot in
        try checkCurrent()
        var elements: [AXUIElement] = []
        var roles: [String] = []
        var titles: [String?] = []
        var frames: [ProtocolV1.Rect?] = []
        var parents: [Int32] = []
        var enabled: [Bool?] = []
        var extraColumns: [String: [ProtocolV1Value?]] = [:]
        for key in extraKeys { extraColumns[key] = [] }

        var seen = AXElementIdentitySet()
        let rootElements: [AXUIElement]
        switch tree {
        case .windows: rootElements = self.roots(app)
        case .menuBar:
          var roots: [AXUIElement] = []
          if let bar = self.menuBar(app) { roots.append(bar) }
          roots.append(contentsOf: self.extrasMenuBars(app))
          rootElements = roots
        }
        try checkCurrent()
        for root in rootElements {
          var bfs: [(element: AXUIElement, parentIndex: Int32)] = [(root, -1)]
          var index = 0
          while index < bfs.count, elements.count < walk.maxNodes {
            try checkCurrent()
            let item = bfs[index]
            index += 1
            guard seen.insert(item.element) else { continue }
            let node = try self.readColumnarNode(
              item.element,
              extraKeys: extraKeys,
              follow: walk.follow,
              primaryHeight: primaryHeight,
              checkCurrent: checkCurrent)
            let nodeIndex = Int32(elements.count)
            elements.append(item.element)
            roles.append(node.role)
            titles.append(node.title)
            frames.append(node.frame)
            parents.append(item.parentIndex)
            enabled.append(node.enabled)
            for key in extraKeys {
              extraColumns[key, default: []].append(node.extra[key])
            }
            if !node.role.isEmpty, walk.pruneRoles.contains(node.role) {
              continue
            }
            bfs.append(contentsOf: node.children.map { ($0, nodeIndex) })
          }
        }
        try checkCurrent()
        let handles = self.registerBatch(owner: owner, pid: pid, tree: tree, elements: elements)
        return ProtocolV1.AxColumnarSnapshot(
          pid: pid,
          handles: handles,
          roles: roles,
          titles: titles,
          frames: frames,
          parents: parents,
          enabled: enabled,
          extra: extraKeys.isEmpty ? nil : extraColumns)
      }
      reply(.ok(snapshot.encodeBinary()))
    } catch {
      purge(owner: owner, pid: pid, tree: tree)
      let failure = error as? SnapshotFailure ?? .failed
      reply(.error(failure.rawValue))
    }
  }

  // MARK: - Actions

  private static func okOutcome() -> ProtocolV1.ReplyOutcome {
    .ok(ProtocolV1.OkReply(ok: true).encodeBinary())
  }

  private func perform(
    handle: UInt64, action: String, owner: String, scope: PluginHostRequestScope,
    reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    scope.enqueue(on: queue(of: handle, owner: owner)) { [weak self] in
      guard let self, let entry = self.entry(handle, owner: owner) else {
        reply(.error("stale ax handle"))
        return
      }
      let status = self.withAccessibilityTree(pid: entry.pid, tree: entry.tree) { _ in
        self.performAction(entry.element, action)
      }
      reply(status == .success ? Self.okOutcome() : .error("ax action failed"))
    }
  }

  private func setAttribute(
    handle: UInt64, attribute: String, flag: Bool, owner: String,
    scope: PluginHostRequestScope, reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    scope.enqueue(on: queue(of: handle, owner: owner)) { [weak self] in
      guard let self, let entry = self.entry(handle, owner: owner) else {
        reply(.error("stale ax handle"))
        return
      }
      let cfValue: CFTypeRef = flag ? kCFBooleanTrue : kCFBooleanFalse
      let status = self.withAccessibilityTree(pid: entry.pid, tree: entry.tree) { _ in
        AXUIElementSetAttributeValue(entry.element, attribute as CFString, cfValue)
      }
      reply(status == .success ? Self.okOutcome() : .error("ax set failed"))
    }
  }

  private func selectChild(
    parentHandle: UInt64, childHandle: UInt64, owner: String,
    scope: PluginHostRequestScope, reply: @escaping (ProtocolV1.ReplyOutcome) -> Void
  ) {
    scope.enqueue(on: queue(of: parentHandle, owner: owner)) { [weak self] in
      guard let self,
        let parentEntry = self.entry(parentHandle, owner: owner),
        let childEntry = self.entry(childHandle, owner: owner)
      else {
        reply(.error("stale ax handle"))
        return
      }
      guard parentEntry.pid == childEntry.pid else {
        reply(.error("ax handles belong to different processes"))
        return
      }
      let status = self.withAccessibilityTree(pid: parentEntry.pid, tree: parentEntry.tree) { _ in
        let value = [childEntry.element] as CFArray
        return AXUIElementSetAttributeValue(
          parentEntry.element, kAXSelectedChildrenAttribute as CFString, value)
      }
      reply(status == .success ? Self.okOutcome() : .error("ax select failed"))
    }
  }

  // MARK: - Registry

  private func withAccessibilityTree<T>(
    pid: pid_t,
    tree: Tree,
    app: AXUIElement? = nil,
    _ operation: (AXUIElement) throws -> T
  ) rethrows -> T {
    guard tree == .windows else { return try operation(app ?? AXApp.make(pid: pid)) }
    return try GeckoAccessibility.withTree(
      pid: pid,
      bundleIdentifier: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
      app: app,
      operation)
  }

  /// Register all snapshot elements under a single `registryLock` acquisition.
  private func registerBatch(
    owner: String, pid: pid_t, tree: Tree, elements: [AXUIElement]
  ) -> [UInt64] {
    guard !elements.isEmpty else { return [] }
    registryLock.lock()
    defer { registryLock.unlock() }
    var handles: [UInt64] = []
    handles.reserveCapacity(elements.count)
    for element in elements {
      nextHandle += 1
      let handle = nextHandle
      entries[handle] = Entry(owner: owner, pid: pid, tree: tree, element: element)
      handles.append(handle)
    }
    return handles
  }

  private func entry(_ handle: UInt64, owner: String) -> Entry? {
    registryLock.lock()
    defer { registryLock.unlock() }
    dropTerminatedApps()
    guard let entry = entries[handle], entry.owner == owner else { return nil }
    return entry
  }

  private func queue(of handle: UInt64, owner: String) -> DispatchQueue {
    entry(handle, owner: owner)?.tree == .menuBar ? menuBarQueue : queue
  }

  func appTerminated(pid: pid_t) {
    registryLock.lock()
    terminated.insert(pid)
    registryLock.unlock()
  }

  /// Drops every AX handle owned by a stopped or unloaded plugin so handles
  /// never leak across plugin restarts.
  func pluginStopped(owner: String) {
    registryLock.lock()
    entries = entries.filter { $0.value.owner != owner }
    registryLock.unlock()
  }

  private func dropTerminatedApps() {
    guard !terminated.isEmpty else { return }
    let pids = terminated
    terminated.removeAll()
    entries = entries.filter { !pids.contains($0.value.pid) }
  }

  /// Drops only handles superseded by a fresh snapshot of `(owner, pid, tree)`:
  /// - `.windows` purges only `.windows` handles for `(owner, pid)` (preserving `.menuBar`).
  /// - `.menuBar` purges only `.menuBar` handles for `owner` (preserving `.windows`).
  private func purge(owner: String, pid: pid_t, tree: Tree) {
    registryLock.lock()
    defer { registryLock.unlock() }
    dropTerminatedApps()
    entries = entries.filter { _, entry in
      guard entry.owner == owner else { return true }
      switch tree {
      case .menuBar:
        return entry.tree != .menuBar
      case .windows:
        return !(entry.tree == .windows && entry.pid == pid)
      }
    }
  }

  // MARK: - AX reads

  private struct ColumnarNode {
    var role: String
    var title: String?
    var frame: ProtocolV1.Rect?
    var enabled: Bool?
    var extra: [String: ProtocolV1Value]
    var children: [AXUIElement]
  }

  private func readColumnarNode(
    _ element: AXUIElement,
    extraKeys: [String],
    follow: [String],
    primaryHeight: CGFloat,
    checkCurrent: () throws -> Void
  ) throws -> ColumnarNode {
    let attrNames = Self.standardAttributes + extraKeys
    let allNames = attrNames + follow
    let (status, raw) = readAttributes(element, allNames)
    try checkCurrent()
    guard status != .cannotComplete else { throw SnapshotFailure.failed }

    let values: [Any]
    if status == .success, let batch = raw as? [Any], batch.count == allNames.count {
      values = batch
    } else {
      var fallback: [Any] = []
      fallback.reserveCapacity(allNames.count)
      for name in attrNames {
        try checkCurrent()
        var v: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, name as CFString, &v) == .success, let v {
          fallback.append(v)
        } else {
          fallback.append(NSNull())
        }
      }
      for name in follow {
        try checkCurrent()
        fallback.append(Self.elementArray(element, name))
      }
      values = fallback
    }

    let role = coerceString(values[0]) ?? ""
    let title = coerceString(values[1])
    let pos = coercePoint(values[2])
    let size = coerceSize(values[3])
    let frame: ProtocolV1.Rect?
    if let pos, let size, size.width > 0, size.height > 0 {
      let ns = ScreenRect<AXSpace>(CGRect(origin: pos, size: size))
        .toNS(primaryHeight: primaryHeight).cgRect
      frame = PluginWireCodec.wireRect(ns)
    } else {
      frame = nil
    }
    let enabled = coerceBool(values[4])

    var extra: [String: ProtocolV1Value] = [:]
    let extraBase = Self.standardAttributes.count
    for (offset, key) in extraKeys.enumerated() {
      if let text = coerceString(values[extraBase + offset]) {
        extra[key] = .string(text)
      }
    }

    var children: [AXUIElement] = []
    let followBase = attrNames.count
    for offset in follow.indices {
      if let elems = values[followBase + offset] as? [AXUIElement] {
        children.append(contentsOf: elems)
      }
    }
    return ColumnarNode(
      role: role, title: title, frame: frame, enabled: enabled, extra: extra, children: children)
  }

  private static func elementArray(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
      let values = raw as? [AXUIElement]
    else { return [] }
    return values
  }

  static func readAttributes(_ element: AXUIElement, _ names: [String]) -> (AXError, CFArray?) {
    var raw: CFArray?
    let status = AXUIElementCopyMultipleAttributeValues(
      element, names as CFArray, AXCopyMultipleAttributeOptions(), &raw)
    return (status, raw)
  }

  private func attributeString(_ element: AXUIElement, _ name: String) -> String? {
    var raw: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
      let value = raw
    else { return nil }
    return coerceString(value)
  }

  private func coerceString(_ value: Any) -> String? {
    if let text = value as? String { return text }
    if let url = value as? URL { return url.absoluteString }
    if let number = value as? NSNumber {
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        return number.boolValue ? "1" : "0"
      }
      return number.stringValue
    }
    return nil
  }

  private func coerceBool(_ value: Any) -> Bool? {
    if let flag = value as? Bool { return flag }
    if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
      return number.boolValue
    }
    if let text = value as? String {
      switch text.lowercased() {
      case "true", "1": return true
      case "false", "0": return false
      default: return nil
      }
    }
    return nil
  }

  private func coercePoint(_ value: Any) -> CGPoint? {
    if let point = value as? CGPoint { return point }
    let cf = value as AnyObject
    guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
    let axVal = cf as! AXValue
    guard AXValueGetType(axVal) == .cgPoint else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(axVal, .cgPoint, &point) ? point : nil
  }

  private func coerceSize(_ value: Any) -> CGSize? {
    if let size = value as? CGSize { return size }
    let cf = value as AnyObject
    guard CFGetTypeID(cf) == AXValueGetTypeID() else { return nil }
    let axVal = cf as! AXValue
    guard AXValueGetType(axVal) == .cgSize else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(axVal, .cgSize, &size) ? size : nil
  }
}

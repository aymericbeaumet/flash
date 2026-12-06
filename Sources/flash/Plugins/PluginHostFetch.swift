import FlashCore
import Foundation

/// The bounds of one `host.fetch` response.
struct PluginFetchLimits: Equatable, Sendable {
  var maxBytes: Int
  var timeoutMs: Int

  static let standard = PluginFetchLimits(
    maxBytes: PluginProtocol.maxFetchResponseBytes, timeoutMs: PluginProtocol.fetchTimeoutMs)

  /// Clamp an optional per-call request against the plugin's manifest limits.
  func clamped(requestedMaxBytes: UInt32?, requestedTimeoutMs: UInt32?) -> PluginFetchLimits {
    var effective = self
    if let requested = requestedMaxBytes, requested >= 1 {
      effective.maxBytes = min(effective.maxBytes, Int(requested))
    }
    if let requested = requestedTimeoutMs, requested >= 1 {
      effective.timeoutMs = min(effective.timeoutMs, Int(requested))
    }
    return effective
  }
}

/// A manifest's `fetch_limits`: the bounds it sets, each under the host's
/// ceiling. One it leaves out keeps the standard bound.
struct PluginFetchLimitsDeclaration: Codable, Equatable, Sendable {
  var maxBytes: Int?
  var timeoutMs: Int?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case maxBytes = "max_bytes"
    case timeoutMs = "timeout_ms"
  }

  var limits: PluginFetchLimits {
    PluginFetchLimits(
      maxBytes: maxBytes ?? PluginFetchLimits.standard.maxBytes,
      timeoutMs: timeoutMs ?? PluginFetchLimits.standard.timeoutMs)
  }

  var validationError: String? {
    if maxBytes == nil, timeoutMs == nil { return "fetch_limits must set max_bytes or timeout_ms" }
    if let maxBytes, !(1...PluginProtocol.fetchResponseBytesCeiling).contains(maxBytes) {
      return "fetch_limits.max_bytes must be 1 to \(PluginProtocol.fetchResponseBytesCeiling)"
    }
    if let timeoutMs, !(1...PluginProtocol.fetchTimeoutMsCeiling).contains(timeoutMs) {
      return "fetch_limits.timeout_ms must be 1 to \(PluginProtocol.fetchTimeoutMsCeiling)"
    }
    return nil
  }
}

/// Per-plugin pool of ephemeral `URLSession` instances for `host.fetch`.
/// Reuses TLS sessions and HTTP/2 connections across requests from the same
/// plugin while keeping cookies, credentials, and disk cache completely disabled.
/// Invalidated when a plugin stops or unloads.
final class PluginFetchSessionPool: @unchecked Sendable {
  private let lock = NSLock()
  private var clients: [String: PooledClient] = [:]

  @discardableResult
  func start(
    pluginID: String,
    request: URLRequest,
    allowlist: [String],
    allowLoopback: Bool = false,
    blockedLoopbackPorts: Set<Int> = [],
    limits: PluginFetchLimits,
    configuration: URLSessionConfiguration,
    completion: @escaping (Result<PluginHostFetch.Payload, PluginHostFetch.Failure>) -> Void
  ) -> URLSessionDataTask {
    let client = client(for: pluginID, configuration: configuration)
    return client.start(
      request: request, allowlist: allowlist, allowLoopback: allowLoopback,
      blockedLoopbackPorts: blockedLoopbackPorts, limits: limits, completion: completion)
  }

  /// Close and cancel the pooled session for `pluginID` (on stop/unload).
  func invalidate(pluginID: String) {
    lock.lock()
    let removed = clients.removeValue(forKey: pluginID)
    lock.unlock()
    removed?.invalidate()
  }

  /// Close and cancel every pooled session (on manager shutdown).
  func invalidateAll() {
    lock.lock()
    let all = Array(clients.values)
    clients.removeAll()
    lock.unlock()
    for client in all { client.invalidate() }
  }

  private func client(
    for pluginID: String, configuration: URLSessionConfiguration
  ) -> PooledClient {
    lock.lock()
    defer { lock.unlock() }
    if let existing = clients[pluginID], existing.matches(configuration) {
      return existing
    }
    let old = clients.removeValue(forKey: pluginID)
    old?.invalidate()
    let created = PooledClient(pluginID: pluginID, configuration: configuration)
    clients[pluginID] = created
    return created
  }

  /// One ephemeral `URLSession` + serial delegate queue serving concurrent
  /// `host.fetch` tasks for a single plugin.
  private final class PooledClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct InFlight {
      let allowlist: [String]
      let allowLoopback: Bool
      let blockedLoopbackPorts: Set<Int>
      let limits: PluginFetchLimits
      var response: HTTPURLResponse?
      var body = Data()
      var completion: (Result<PluginHostFetch.Payload, PluginHostFetch.Failure>) -> Void
    }

    private let protocolClassCount: Int
    private let firstProtocolClassID: ObjectIdentifier?
    private let delegateQueue: OperationQueue
    private var session: URLSession?
    private var inFlight: [Int: InFlight] = [:]
    private var invalidated = false

    init(pluginID: String, configuration: URLSessionConfiguration) {
      self.protocolClassCount = configuration.protocolClasses?.count ?? 0
      self.firstProtocolClassID = configuration.protocolClasses?.first.map(ObjectIdentifier.init)
      let queue = OperationQueue()
      queue.name = "flash.plugin.host_fetch.\(pluginID)"
      queue.maxConcurrentOperationCount = 1
      queue.qualityOfService = .userInitiated
      self.delegateQueue = queue
      super.init()
      let isolated = configuration.copy() as! URLSessionConfiguration
      isolated.timeoutIntervalForResource = Double(PluginProtocol.fetchTimeoutMsCeiling) / 1_000
      isolated.httpCookieStorage = nil
      isolated.urlCredentialStorage = nil
      isolated.urlCache = nil
      self.session = URLSession(configuration: isolated, delegate: self, delegateQueue: queue)
    }

    func matches(_ configuration: URLSessionConfiguration) -> Bool {
      let count = configuration.protocolClasses?.count ?? 0
      let firstID = configuration.protocolClasses?.first.map(ObjectIdentifier.init)
      return count == protocolClassCount && firstID == firstProtocolClassID
    }

    private static let maxConcurrentFetches = 4

    func start(
      request: URLRequest,
      allowlist: [String],
      allowLoopback: Bool,
      blockedLoopbackPorts: Set<Int>,
      limits: PluginFetchLimits,
      completion: @escaping (Result<PluginHostFetch.Payload, PluginHostFetch.Failure>) -> Void
    ) -> URLSessionDataTask {
      var bounded = request
      bounded.timeoutInterval = Double(limits.timeoutMs) / 1_000
      let task = session!.dataTask(with: bounded)
      let taskID = task.taskIdentifier
      // Runs on `delegateQueue` alone; the caller never mutates `completion` after starting.
      nonisolated(unsafe) let completion = completion
      delegateQueue.addOperation { [weak self] in
        guard let self, !self.invalidated else {
          completion(.failure(.transport(URLError(.cancelled))))
          return
        }
        guard
          Self.isAllowed(
            request.url, allowlist: allowlist, allowLoopback: allowLoopback,
            blockedLoopbackPorts: blockedLoopbackPorts)
        else {
          completion(.failure(.disallowedURL))
          return
        }
        guard self.inFlight.count < Self.maxConcurrentFetches else {
          completion(.failure(.tooManyRequests))
          return
        }
        self.inFlight[taskID] = InFlight(
          allowlist: allowlist, allowLoopback: allowLoopback,
          blockedLoopbackPorts: blockedLoopbackPorts, limits: limits, completion: completion)
        task.resume()
      }
      return task
    }

    func invalidate() {
      delegateQueue.addOperation { [weak self] in
        guard let self, !self.invalidated else { return }
        self.invalidated = true
        let pending = self.inFlight
        self.inFlight.removeAll()
        self.session?.invalidateAndCancel()
        self.session = nil
        for (_, item) in pending {
          item.completion(.failure(.transport(URLError(.cancelled))))
        }
      }
    }

    private static func isAllowed(
      _ url: URL?, allowlist: [String], allowLoopback: Bool, blockedLoopbackPorts: Set<Int>
    ) -> Bool {
      guard let url else { return false }
      return allowlist.contains {
        PluginHostFetch.urlIsAllowed(
          url.absoluteString, byPrefix: $0, allowLoopback: allowLoopback,
          blockedLoopbackPorts: blockedLoopbackPorts)
      }
    }

    private func finish(
      taskID: Int, task: URLSessionTask? = nil,
      result: Result<PluginHostFetch.Payload, PluginHostFetch.Failure>
    ) {
      guard let item = inFlight.removeValue(forKey: taskID) else { return }
      task?.cancel()
      item.completion(result)
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void
    ) {
      let id = task.taskIdentifier
      guard let item = inFlight[id] else { return completionHandler(nil) }
      guard
        Self.isAllowed(
          request.url, allowlist: item.allowlist, allowLoopback: item.allowLoopback,
          blockedLoopbackPorts: item.blockedLoopbackPorts)
      else {
        completionHandler(nil)
        finish(taskID: id, task: task, result: .failure(.disallowedRedirect))
        return
      }
      completionHandler(request)
    }

    func urlSession(
      _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
      completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
      let id = dataTask.taskIdentifier
      guard var item = inFlight[id] else { return completionHandler(.cancel) }
      guard let http = response as? HTTPURLResponse else {
        completionHandler(.cancel)
        finish(taskID: id, result: .failure(.invalidResponse))
        return
      }
      guard http.expectedContentLength <= Int64(item.limits.maxBytes) else {
        completionHandler(.cancel)
        finish(taskID: id, result: .failure(.oversized))
        return
      }
      item.response = http
      inFlight[id] = item
      completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      let id = dataTask.taskIdentifier
      guard var item = inFlight[id] else { return }
      guard data.count <= item.limits.maxBytes - item.body.count else {
        finish(taskID: id, task: dataTask, result: .failure(.oversized))
        return
      }
      item.body.append(data)
      inFlight[id] = item
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?)
    {
      let id = task.taskIdentifier
      guard let item = inFlight[id] else { return }
      if let error {
        finish(taskID: id, result: .failure(.transport(error)))
      } else if let response = item.response {
        let contentType = response.value(forHTTPHeaderField: "Content-Type")
        finish(
          taskID: id,
          result: .success(
            PluginHostFetch.Payload(
              status: response.statusCode, data: item.body, contentType: contentType)))
      } else {
        finish(taskID: id, result: .failure(.invalidResponse))
      }
    }
  }
}

enum PluginHostFetch {
  struct Payload: Equatable, Sendable {
    let status: Int
    let data: Data
    let contentType: String?
  }

  enum Failure: Error {
    case transport(Error)
    case oversized
    case disallowedURL
    case disallowedRedirect
    case invalidResponse
    case tooManyRequests

    var message: String {
      switch self {
      case .transport(let error): return String(describing: error)
      case .oversized: return "response exceeds the host.fetch byte cap"
      case .disallowedURL: return "url not in the fetch allowlist"
      case .disallowedRedirect: return "redirect not in the fetch allowlist"
      case .invalidResponse: return "host.fetch requires an HTTP response"
      case .tooManyRequests: return "too many concurrent host.fetch requests"
      }
    }
  }

  /// One-shot transfer helper (used directly by unit tests; `PluginHostRPC`
  /// uses a per-plugin `PluginFetchSessionPool` for connection reuse).
  @discardableResult
  static func start(
    request: URLRequest,
    allowlist: [String],
    allowLoopback: Bool = false,
    blockedLoopbackPorts: Set<Int> = [],
    limits: PluginFetchLimits = .standard,
    configuration: URLSessionConfiguration,
    completion: @escaping (Result<Payload, Failure>) -> Void
  ) -> URLSessionDataTask {
    let pool = PluginFetchSessionPool()
    return pool.start(
      pluginID: "oneshot", request: request, allowlist: allowlist, allowLoopback: allowLoopback,
      blockedLoopbackPorts: blockedLoopbackPorts, limits: limits, configuration: configuration
    ) { result in
      pool.invalidateAll()
      completion(result)
    }
  }

  /// Whether `text` is a URL the host fetches: HTTPS on non-blocked hosts, or
  /// loopback HTTP(S) when `allowLoopback` is true and the port is not in
  /// `blockedLoopbackPorts`, with a host and no credentials.
  static func isFetchable(
    _ text: String, allowLoopback: Bool = false, blockedLoopbackPorts: Set<Int> = []
  ) -> Bool {
    canonicalURL(
      text, allowLoopback: allowLoopback, blockedLoopbackPorts: blockedLoopbackPorts) != nil
  }

  static func urlIsAllowed(
    _ text: String, byPrefix prefix: String, allowLoopback: Bool = false,
    blockedLoopbackPorts: Set<Int> = []
  ) -> Bool {
    guard
      let url = canonicalURL(
        text, allowLoopback: allowLoopback, blockedLoopbackPorts: blockedLoopbackPorts),
      let allowed = canonicalURL(
        prefix, allowLoopback: allowLoopback, blockedLoopbackPorts: blockedLoopbackPorts),
      url.hasPrefix(allowed)
    else { return false }
    if url.count == allowed.count || allowed.hasSuffix("/") { return true }
    let next = url[url.index(url.startIndex, offsetBy: allowed.count)]
    return next == "/" || next == "?" || next == "#"
  }

  /// True when `rawHost` targets the local loopback interface (`localhost`,
  /// `127.0.0.0/8`, `::1`, or IPv4-mapped loopback).
  static func isLoopbackHost(_ rawHost: String) -> Bool {
    let stripped = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if stripped == "localhost" { return true }
    var ipv4 = in_addr()
    if inet_pton(AF_INET, stripped, &ipv4) == 1 {
      let hostOrder = UInt32(bigEndian: ipv4.s_addr)
      return ((hostOrder >> 24) & 0xFF) == 127
    }
    var ipv6 = in6_addr()
    if inet_pton(AF_INET6, stripped, &ipv6) == 1 {
      let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
      guard bytes.count == 16 else { return false }
      if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
      let isIPv4Mapped =
        bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
      if isIPv4Mapped {
        return bytes[12] == 127
      }
    }
    return false
  }

  /// Rejects loopback, RFC1918 private, link-local, cloud-metadata, and
  /// multicast IP literals or `.localhost`/`.local` hostnames to prevent SSRF.
  static func isBlockedHost(_ rawHost: String) -> Bool {
    let stripped = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if stripped.isEmpty || stripped == "localhost" || stripped.hasSuffix(".localhost")
      || stripped.hasSuffix(".local")
    {
      return true
    }
    var ipv4 = in_addr()
    if inet_pton(AF_INET, stripped, &ipv4) == 1 {
      let hostOrder = UInt32(bigEndian: ipv4.s_addr)
      let a = (hostOrder >> 24) & 0xFF
      let b = (hostOrder >> 16) & 0xFF
      if a == 0 || a == 10 || a == 127 { return true }
      if a == 100 && (b >= 64 && b <= 127) { return true }  // CGNAT 100.64.0.0/10
      if a == 169 && b == 254 { return true }  // link-local & cloud metadata
      if a == 172 && (b >= 16 && b <= 31) { return true }
      if a == 192 && b == 168 { return true }
      if a >= 224 { return true }  // multicast / reserved
      return false
    }
    var ipv6 = in6_addr()
    if inet_pton(AF_INET6, stripped, &ipv6) == 1 {
      let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
      guard bytes.count == 16 else { return true }
      let isZero = bytes.allSatisfy { $0 == 0 }
      let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
      let isULA = (bytes[0] & 0xFE) == 0xFC  // fc00::/7
      let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80  // fe80::/10
      let isMulticast = bytes[0] == 0xFF
      let isIPv4Mapped =
        bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
      if isZero || isLoopback || isULA || isLinkLocal || isMulticast { return true }
      if isIPv4Mapped {
        let mapped = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
        return isBlockedHost(mapped)
      }
      return false
    }
    return false
  }

  private static func canonicalURL(
    _ text: String, allowLoopback: Bool = false, blockedLoopbackPorts: Set<Int> = []
  ) -> String? {
    guard var components = URLParsing.components(text),
      let scheme = components.scheme?.lowercased(),
      scheme == "https" || scheme == "http",
      let host = components.host, !host.isEmpty,
      components.user == nil, components.password == nil,
      components.path.isEmpty || components.path.hasPrefix("/")
    else { return nil }
    let loopback = isLoopbackHost(host)
    if loopback {
      guard allowLoopback else { return nil }
      let effectivePort = components.port ?? (scheme == "https" ? 443 : 80)
      if blockedLoopbackPorts.contains(effectivePort) { return nil }
    } else {
      guard scheme == "https", !isBlockedHost(host) else { return nil }
    }
    components.scheme = scheme
    components.host = host.lowercased()
    if (scheme == "https" && components.port == 443) || (scheme == "http" && components.port == 80)
    {
      components.port = nil
    }
    let parts = components.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
    var path: [Substring] = []
    for part in parts {
      switch part {
      case ".": continue
      case "..": _ = path.popLast()
      default: path.append(part)
      }
    }
    components.path = "/" + path.joined(separator: "/")
    if let last = parts.last, last == "." || last == "..", !components.path.hasSuffix("/") {
      components.path += "/"
    }
    return components.url?.absoluteString
  }
}

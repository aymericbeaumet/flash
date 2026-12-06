import FlashCore
import Foundation

/// Unified first-class flashlight bang registry combining Core bangs, exact
/// plugin bangs, user `[flashlight.bangs]` templates, and wildcard `*` plugin
/// bang handlers.
///
/// Guarantees deterministic precedence with zero manually-maintained blocklists:
/// 1. Core bangs (`!f`, `!clip`)
/// 2. Exact plugin bangs (validated conflict-free by `NamespaceLedger`)
/// 3. User bangs (`[flashlight.bangs]`)
/// 4. Wildcard `*` plugin bangs — automatically excluding every exact token
///    claimed by layers 1–3 from both dispatch and completion rows!
struct BangRegistry: Sendable {
  enum Owner: Equatable, Sendable {
    case core(CoreBang)
    case plugin(pluginID: String, registration: PluginBangRegistration)
    case user(Config.Flashlight.Bang)
    case wildcard(pluginIDs: [String])
  }

  let coreBangs: [String: CoreBang]
  let pluginExactBangs: [String: (pluginID: String, registration: PluginBangRegistration)]
  let userBangs: [String: Config.Flashlight.Bang]
  let wildcardPluginIDs: [String]

  /// Complete set of exact bang tokens owned by Core, Plugins, or User config.
  /// Any wildcard `*` provider's catalog rows or dispatch for these tokens is
  /// excluded automatically.
  let exactTokens: Set<String>

  init(
    core: [CoreBang] = CoreBangs.all,
    pluginExact: [(pluginID: String, registration: PluginBangRegistration)] = [],
    user: [String: Config.Flashlight.Bang] = [:],
    wildcardPluginIDs: [String] = []
  ) {
    var coreMap: [String: CoreBang] = [:]
    for bang in core {
      coreMap[bang.token.lowercased()] = bang
    }
    var pluginMap: [String: (pluginID: String, registration: PluginBangRegistration)] = [:]
    for entry in pluginExact {
      let token = entry.registration.token.lowercased()
      guard token != "*", coreMap[token] == nil else { continue }
      if pluginMap[token] == nil {
        pluginMap[token] = entry
      }
    }
    var userMap: [String: Config.Flashlight.Bang] = [:]
    for (rawToken, bang) in user {
      let token = rawToken.lowercased()
      guard coreMap[token] == nil, pluginMap[token] == nil else { continue }
      userMap[token] = bang
    }

    self.coreBangs = coreMap
    self.pluginExactBangs = pluginMap
    self.userBangs = userMap
    self.wildcardPluginIDs = wildcardPluginIDs
    self.exactTokens = Set(coreMap.keys).union(pluginMap.keys).union(userMap.keys)
  }

  /// Resolves the single authoritative owner for `token`.
  func resolve(_ rawToken: String) -> Owner? {
    let token = rawToken.trimmed.lowercased()
    guard !token.isEmpty else { return nil }
    if let core = coreBangs[token] { return .core(core) }
    if let plugin = pluginExactBangs[token] {
      return .plugin(pluginID: plugin.pluginID, registration: plugin.registration)
    }
    if let user = userBangs[token] { return .user(user) }
    if !wildcardPluginIDs.isEmpty { return .wildcard(pluginIDs: wildcardPluginIDs) }
    return nil
  }

  /// Filters out wildcard catalog rows whose token is already claimed by an
  /// exact Core, Plugin, or User bang so completion never shows duplicates.
  func filterWildcardRows(_ rows: [Candidate]) -> [Candidate] {
    guard !exactTokens.isEmpty else { return rows }
    return rows.filter { row in
      let raw = row.title.hasPrefix("!") ? String(row.title.dropFirst()) : row.title
      let token = raw.trimmed.lowercased()
      return !exactTokens.contains(token)
    }
  }
}

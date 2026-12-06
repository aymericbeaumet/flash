import Foundation

/// Declarative system-audit predicate stored in a plugin's static metadata.
///
/// Evaluated without TCC prompts or network I/O by `SystemPluginAuditor` when
/// seeding starter `flash.toml` or running `flash plugins audit [--write]`.
///
/// JSON forms:
/// - `"universal"`
/// - `"opt_in"` (never auto-enabled by system audit; user opts in via `[plugins] enabled`)
/// - `{ "bundle": "com.anthropic.claudefordesktop" }`
/// - `{ "cli": "tmux" }`
/// - `{ "file": "~/.config/wezterm/wezterm.lua" }`
/// - `{ "any": [ ... ] }`
/// - `{ "all": [ ... ] }`
indirect enum PluginDetectSpec: Codable, Equatable, Hashable, Sendable {
  case universal
  case optIn
  case bundle(String)
  case cli(String)
  case file(String)
  case any([PluginDetectSpec])
  case all([PluginDetectSpec])

  enum CodingKeys: String, CodingKey, CaseIterable {
    case bundle
    case cli
    case file
    case any
    case all
  }

  init(from decoder: Decoder) throws {
    if let single = try? decoder.singleValueContainer(),
      let literal = try? single.decode(String.self)
    {
      switch literal {
      case "universal":
        self = .universal
        return
      case "opt_in":
        self = .optIn
        return
      default:
        throw PluginError.failure(
          "manifest.json detect string must be \"universal\" or \"opt_in\", got \"\(literal)\"")
      }
    }
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let presentKeys = container.allKeys
    guard presentKeys.count == 1, let key = presentKeys.first else {
      throw PluginError.failure(
        "manifest.json detect object must contain exactly one of bundle, cli, file, any, all")
    }
    switch key {
    case .bundle:
      let id = try container.decode(String.self, forKey: .bundle).trimmed
      guard !id.isEmpty else {
        throw PluginError.failure("manifest.json detect.bundle must not be empty")
      }
      self = .bundle(id)
    case .cli:
      let name = try container.decode(String.self, forKey: .cli).trimmed
      guard !name.isEmpty, !name.contains("/"), !name.contains(where: \.isWhitespace) else {
        throw PluginError.failure("manifest.json detect.cli must be a bare executable name")
      }
      self = .cli(name)
    case .file:
      let path = try container.decode(String.self, forKey: .file).trimmed
      guard !path.isEmpty else {
        throw PluginError.failure("manifest.json detect.file must not be empty")
      }
      self = .file(path)
    case .any:
      let children = try container.decode([PluginDetectSpec].self, forKey: .any)
      guard !children.isEmpty else {
        throw PluginError.failure("manifest.json detect.any must not be empty")
      }
      self = .any(children)
    case .all:
      let children = try container.decode([PluginDetectSpec].self, forKey: .all)
      guard !children.isEmpty else {
        throw PluginError.failure("manifest.json detect.all must not be empty")
      }
      self = .all(children)
    }
  }

  func encode(to encoder: Encoder) throws {
    switch self {
    case .universal:
      var single = encoder.singleValueContainer()
      try single.encode("universal")
    case .optIn:
      var single = encoder.singleValueContainer()
      try single.encode("opt_in")
    case .bundle(let id):
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(id, forKey: .bundle)
    case .cli(let name):
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(name, forKey: .cli)
    case .file(let path):
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(path, forKey: .file)
    case .any(let children):
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(children, forKey: .any)
    case .all(let children):
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(children, forKey: .all)
    }
  }
}

/// Optional sub-module demand & idle-eviction unit inside a plugin manifest.
struct PluginModuleDeclaration: Codable, Equatable, Hashable, Sendable {
  var id: String
  var onBang: [String]
  var onStatus: [String]
  var onCommand: [String]
  var onSource: [String]
  var onEvent: [String]
  var onService: [String]
  var idleTTLMs: Int?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case id
    case onBang = "on_bang"
    case onStatus = "on_status"
    case onCommand = "on_command"
    case onSource = "on_source"
    case onEvent = "on_event"
    case onService = "on_service"
    case idleTTLMs = "idle_ttl_ms"
  }

  init(
    id: String,
    onBang: [String] = [],
    onStatus: [String] = [],
    onCommand: [String] = [],
    onSource: [String] = [],
    onEvent: [String] = [],
    onService: [String] = [],
    idleTTLMs: Int? = nil
  ) {
    self.id = id
    self.onBang = onBang
    self.onStatus = onStatus
    self.onCommand = onCommand
    self.onSource = onSource
    self.onEvent = onEvent
    self.onService = onService
    self.idleTTLMs = idleTTLMs
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try c.decode(String.self, forKey: .id)
    self.onBang = try c.decodeIfPresent([String].self, forKey: .onBang) ?? []
    self.onStatus = try c.decodeIfPresent([String].self, forKey: .onStatus) ?? []
    self.onCommand = try c.decodeIfPresent([String].self, forKey: .onCommand) ?? []
    self.onSource = try c.decodeIfPresent([String].self, forKey: .onSource) ?? []
    self.onEvent = try c.decodeIfPresent([String].self, forKey: .onEvent) ?? []
    self.onService = try c.decodeIfPresent([String].self, forKey: .onService) ?? []
    self.idleTTLMs = try c.decodeIfPresent(Int.self, forKey: .idleTTLMs)
  }
}

/// Plugin-declared popup preset usable interchangeably with user `[popup.<name>]`.
struct PluginPopupPreset: Codable, Equatable, Hashable, Sendable {
  var text: String?
  var command: [String]?
  var size: [Int]?
  var persistent: Bool?
  var pauseHidden: Bool?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case text
    case command
    case size
    case persistent
    case pauseHidden = "pause_hidden"
  }
}

/// Plugin-declared desktop widget preset usable interchangeably with `[widgets.<name>]`.
struct PluginWidgetPreset: Codable, Equatable, Hashable, Sendable {
  var lines: [String]
  var anchor: String?
  var width: Int?
  var fontSize: Double?
  var opacity: Double?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case lines
    case anchor
    case width
    case fontSize = "font_size"
    case opacity
  }
}

/// Plugin-declared monitor preset usable interchangeably with `[monitors.<name>]`.
struct PluginMonitorPreset: Codable, Equatable, Hashable, Sendable {
  var value: String?
  var message: String?
  var detail: String?
  var above: Double?
  var below: Double?
  var interval: Int?
  var notify: Bool?
  var alert: Bool?
  var event: String?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case value
    case message
    case detail
    case above
    case below
    case interval
    case notify
    case alert
    case event
  }
}

/// Plugin-declared service interface exposed for host-mediated `service.call`.
struct PluginServiceDeclaration: Codable, Equatable, Hashable, Sendable {
  enum Effect: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case readOnly = "read_only"
    case localWrite = "local_write"
    case external
    case destructive
  }

  enum Visibility: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case `public`
    case `internal`
  }

  var interface: String
  var effect: Effect
  var visibility: Visibility
  var description: String?
  var confirm: String?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case interface
    case effect
    case visibility
    case description
    case confirm
  }

  init(
    interface: String,
    effect: Effect = .readOnly,
    visibility: Visibility = .public,
    description: String? = nil,
    confirm: String? = nil
  ) {
    self.interface = interface
    self.effect = effect
    self.visibility = visibility
    self.description = description
    self.confirm = confirm
  }

  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.interface = try c.decode(String.self, forKey: .interface)
    self.effect = try c.decodeIfPresent(Effect.self, forKey: .effect) ?? .readOnly
    self.visibility = try c.decodeIfPresent(Visibility.self, forKey: .visibility) ?? .public
    self.description = try c.decodeIfPresent(String.self, forKey: .description)
    self.confirm = try c.decodeIfPresent(String.self, forKey: .confirm)
  }
}

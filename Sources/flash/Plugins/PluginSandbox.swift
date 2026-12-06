import FlashCore
import FlashTerminal
import Foundation
import os

/// Seatbelt profile generation and executable resolution for standalone plugin
/// processes. Profiles are pure — built from the manifest + config settings
/// before spawn; `PluginProcess` wraps the result in `sandbox-exec -p`.
/// Executable resolution is remembered in `executableResolutions`.
enum PluginSandbox {

  static let sandboxExecPath = "/usr/bin/sandbox-exec"

  /// Seatbelt string literals: expand ~, escape backslashes and double quotes,
  /// and strip control characters (`\n`, `\r`, `\0`) so untrusted manifest
  /// strings can never break out of a quoted SBPL literal.
  static func q(_ path: String) -> String {
    let expanded = NSString(string: path).expandingTildeInPath
    var out = "\""
    out.reserveCapacity(expanded.count + 2)
    for scalar in expanded.unicodeScalars {
      switch scalar {
      case "\"", "\\":
        out.append("\\")
        out.append(Character(scalar))
      case "\n", "\r", "\0":
        continue
      default:
        out.append(Character(scalar))
      }
    }
    out.append("\"")
    return out
  }

  /// Validates a Seatbelt `mach-lookup` global service name: strictly
  /// `[A-Za-z0-9._-]+`, non-empty, <= 128 chars, no leading/trailing `.` or `..`.
  static func isValidMachServiceName(_ name: String) -> Bool {
    guard !name.isEmpty, name.count <= 128, !name.hasPrefix("."), !name.hasSuffix("."),
      !name.contains("..")
    else { return false }
    return name.unicodeScalars.allSatisfy { scalar in
      (scalar >= "a" && scalar <= "z")
        || (scalar >= "A" && scalar <= "Z")
        || (scalar >= "0" && scalar <= "9")
        || scalar == "." || scalar == "_" || scalar == "-"
    }
  }

  /// Validates a declarative `sandbox.fs_read` path: absolute or `~/`-prefixed,
  /// no `..` traversal, no control characters, and never pointing at a hardcoded
  /// secret root.
  static func isValidFSReadPath(_ path: String) -> Bool {
    guard !path.isEmpty, path.count <= 512,
      path.hasPrefix("~/") || path.hasPrefix("/"),
      !path.contains("\0"), !path.contains("\n"), !path.contains("\r")
    else { return false }
    let components = path.split(separator: "/")
    guard !components.contains("..") else { return false }
    let expanded = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
      .standardizedFileURL.path
    for secret in hardcodedSecretPaths {
      let canonicalSecret = URL(fileURLWithPath: NSString(string: secret).expandingTildeInPath)
        .standardizedFileURL.path
      if expanded == canonicalSecret || expanded.hasPrefix(canonicalSecret + "/") {
        return false
      }
    }
    return true
  }

  /// Paths that NO sandboxed plugin may ever read, even if a manifest or user
  /// setting attempts to carve them out via `fs_read` / `fs_read_settings`.
  static let hardcodedSecretPaths: [String] = [
    "~/.ssh",
    "~/.aws",
    "~/.config/gh",
    "~/.gnupg",
    "~/.kube",
    "~/.docker",
    "~/.netrc",
    "~/.npmrc",
    "~/.pypirc",
    "~/.claude",
    "~/.grok",
    "~/.codex",
    "~/Library/Keychains",
    "~/.config/flash/flash.toml",
  ]

  /// True filesystem canonical path using `Darwin.realpath`. Unlike
  /// `URL.resolvingSymlinksInPath()`, `realpath` preserves `/private/var` and
  /// `/private/tmp`, which macOS Seatbelt matches kernel-side. If the leaf does
  /// not yet exist, walks up to the nearest existing ancestor and re-appends
  /// the non-existent tail.
  static func canonicalPath(_ path: String) -> String {
    if let resolved = Darwin.realpath(path, nil) {
      defer { free(resolved) }
      return String(cString: resolved)
    }
    var url = URL(fileURLWithPath: path).standardizedFileURL
    var tail: [String] = []
    while url.path != "/" && !url.path.isEmpty {
      tail.append(url.lastPathComponent)
      url.deleteLastPathComponent()
      if let resolved = Darwin.realpath(url.path, nil) {
        defer { free(resolved) }
        var base = URL(fileURLWithPath: String(cString: resolved))
        for component in tail.reversed() {
          base.appendPathComponent(component)
        }
        return base.path
      }
    }
    return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
  }

  /// Resolve `sandbox.fs_read` and `sandbox.fs_read_settings` entries for a
  /// plugin into canonical deduplicated read-allow paths.
  static func allowedFSReadPaths(
    for manifest: PluginManifest,
    settings: [String: PluginConfigValue] = [:]
  ) -> [String] {
    guard let spec = manifest.sandboxSpec else { return [] }
    var paths: [String] = []
    for raw in spec.fsRead where isValidFSReadPath(raw) {
      let expanded = NSString(string: raw).expandingTildeInPath
      paths.append(expanded)
      let resolved = canonicalPath(expanded)
      if resolved != expanded { paths.append(resolved) }
    }
    for key in spec.fsReadSettings {
      let raw: String?
      if case .string(let value) = settings[key] {
        raw = value
      } else if case .string(let fallback) = manifest.settings[key]?.defaultValue {
        raw = fallback
      } else {
        raw = nil
      }
      if let raw, isValidFSReadPath(raw) {
        let expanded = NSString(string: raw).expandingTildeInPath
        paths.append(expanded)
        let resolved = canonicalPath(expanded)
        if resolved != expanded { paths.append(resolved) }
      }
    }
    return Array(Set(paths)).sorted()
  }

  /// Default-deny reads across the user's home directory, carving out only the
  /// plugin's own roots, data dirs, and explicitly declared `fs_read` paths.
  /// System paths outside `$HOME` remain readable so macOS `dyld` works across
  /// OS releases without brittle cache-path allowlists.
  private static func homeReadDeny(allowedSubpaths: [String]) -> String {
    let home = NSString(string: "~").expandingTildeInPath
    let canonicalHome = canonicalPath(home)
    let homes = canonicalHome == home ? [home] : [home, canonicalHome]
    let uniqueAllowed = Array(Set(allowedSubpaths)).sorted()
    let carveOuts = uniqueAllowed.map { "(require-not (subpath \(q($0))))" }.joined(separator: " ")
    return homes.map { h in
      if carveOuts.isEmpty {
        return "(deny file-read* (subpath \(q(h))))"
      }
      return "(deny file-read* (require-all (subpath \(q(h))) \(carveOuts)))"
    }.joined(separator: "\n")
  }

  /// Un-reopenable secret read denies written AFTER `homeReadDeny`: even if a
  /// misconfigured `fs_read` or setting path overlaps a secret tree, these last
  /// matching Seatbelt denies always win. Also blocks all of Flash's own
  /// Application Support tree (`help-token`, `clipboard`, `manifests.cache`,
  /// sibling plugin data) except the plugin's own carved-out `allowedDataDirs`.
  private static func secretsReadDeny(baseDataDir: URL, allowedDataDirs: [URL] = []) -> String {
    var allowedSet = Set<String>()
    for dir in allowedDataDirs {
      allowedSet.insert(dir.path)
      allowedSet.insert(canonicalPath(dir.path))
    }
    let sortedAllowed = allowedSet.sorted()
    let carveOuts = sortedAllowed.map { "(require-not (subpath \(q($0))))" }.joined(separator: " ")

    func carvedSubpath(_ path: String) -> String {
      if carveOuts.isEmpty {
        return "(subpath \(q(path)))"
      }
      return "(require-all (subpath \(q(path))) \(carveOuts))"
    }

    var clauses: [String] = hardcodedSecretPaths.map { "(subpath \(q($0)))" }

    let flashSupport = NSString(string: "~/Library/Application Support/Flash").expandingTildeInPath
    let canonicalFlashSupport = canonicalPath(flashSupport)
    clauses.append(carvedSubpath(flashSupport))
    if canonicalFlashSupport != flashSupport {
      clauses.append(carvedSubpath(canonicalFlashSupport))
    }

    let basePath = baseDataDir.path
    let canonicalBase = canonicalPath(basePath)
    clauses.append(carvedSubpath(basePath))
    if canonicalBase != basePath {
      clauses.append(carvedSubpath(canonicalBase))
    }

    return "(deny file-read* \(clauses.joined(separator: " ")))"
  }

  /// Blocks TCP/UDP loopback connections (`127.0.0.1`, `::1`, `localhost`) so
  /// sandboxed network plugins cannot reach Flash's local `DebugServer` or
  /// `OTLPReceiver` listeners.
  static let loopbackDeny = "(deny network-outbound (remote ip \"localhost:*\"))"

  /// The resident's socket directory, which no sandboxed process may
  /// connect into: the socket runs any command, `:!` shell lines included,
  /// outside the sandbox. A rule after every allow, so no allow reopens it.
  static func residentSocketDeny(_ directories: [String]) -> String {
    directories.map { "(deny network-outbound (remote unix-socket (subpath \(q($0)))))" }
      .joined(separator: "\n")
  }

  /// The `process-info*` operations that name another process:
  /// `proc_pidinfo` (which also serves `proc_pidpath` and, by macOS's own
  /// rule, the `sysctl` nodes of one process: `sysctlRules`), the descriptor
  /// list (`PROC_PIDLISTFDS` is checked as `pidfdinfo`), `proc_pid_rusage`,
  /// file ports, the two control operations, the code signature and the
  /// ledger.
  static let processInfoOperations = [
    "process-info-pidinfo", "process-info-pidfdinfo", "process-info-rusage",
    "process-info-pidfileportinfo", "process-info-setcontrol", "process-info-dirtycontrol",
    "process-info-codesignature", "process-info-ledger",
  ]

  /// What a plugin process may ask the kernel about processes: its own, and
  /// nothing of any other. `(deny default)` does not reach the
  /// `process-info*` family (measured on macOS 26: a profile with no rule
  /// for it reads every process), so the denial is written out. Each deny
  /// names exactly what it denies, by target or by operation, and no allow
  /// reopens one: no capability and no manifest key does. The wildcard does
  /// not reach every operation either (measured: under it alone `csops`
  /// still read another process's code signature), so each one is denied by
  /// name as well. A plugin that shows processes asks the host
  /// (`host.process_table`). A third-party install step is no plugin
  /// process and runs under `installSandboxProfile`, which leaves these
  /// reads open to the toolchain it runs.
  static let processInfoRules = [
    "(deny process-info* (target others))",
    "(deny \(processInfoOperations.joined(separator: " ")) (target others))",
    "(deny process-info-listpids)",
    "(allow process-info* (target self))",
  ]

  /// The `sysctl` nodes a sandboxed plugin reads, by exact name: the kernel's
  /// description of the system, and nothing about a process. First the names
  /// Apple's own `container.sb` opens to every containerized process, which
  /// is what the system libraries may expect on any macOS release or
  /// architecture; then what the bundled plugins and the system libraries
  /// were measured reading beyond them (macOS 26, arm64): the lockdown-mode
  /// state libsystem asks at every start, and `sysinfo`'s swap usage,
  /// file-system types, `getifaddrs`, interface counters and IPv4 and IPv6
  /// routing tables (a routing node's name is its MIB).
  static let sysctlNames = [
    "kern.boottime", "kern.clockrate", "kern.hostid", "kern.hostname", "kern.hv_vmm_present",
    "kern.iossupportversion", "kern.maxfilesperproc", "kern.maxproc", "kern.maxvnodes",
    "kern.memorystatus_level", "kern.monotoniclock_offset_usecs", "kern.ngroups",
    "kern.osproductversion", "kern.osrelease", "kern.ostype", "kern.osvariant_status",
    "kern.osversion", "kern.safeboot", "kern.saved_ids", "kern.secure_kernel",
    "kern.system_version_compat", "kern.usrstack64", "kern.version", "kern.waketime",
    "machdep.ptrauth_enabled", "machdep.virtual_address_size", "security.mac.sandbox.sentinel",
    "sysctl.name2oid", "sysctl.proc_native", "vm.loadavg",
    "security.mac.lockdown_mode_state", "vm.swapusage", "vfs.generic.maxtypenum",
    "net.routetable.0.0.3.0", "net.routetable.0.0.6.0", "net.routetable.0.2.7.0",
    "net.routetable.0.30.7.0",
  ]
  /// The subtrees read whole: the hardware description (`container.sb` names
  /// nearly all of `hw.`), its two other prefixes, the CPU's description
  /// (Node and Python read `machdep.cpu.brand_string`) and `sysinfo`'s
  /// file-system type table, one node per type.
  static let sysctlNamePrefixes = [
    "hw.", "kern.monotonicclock", "sysctl.oidfmt.", "machdep.cpu.", "vfs.generic.conf.",
  ]
  /// The process subtrees: `kern.proc.*` is the process list and
  /// `kern.procargs*` every same-user process's arguments and environment.
  static let deniedSysctlPrefix = "kern.proc"

  /// What a plugin may read through `sysctl`. `(deny default)` reaches
  /// sysctl, by name and by MIB (measured on macOS 26), so the allow-list is
  /// the rule: a node it does not name is refused. Seatbelt names a node
  /// with its numeric tail (`kern.procargs2.<pid>`), so only a prefix
  /// matches those; and among the filtered rules of one operation the last
  /// match decides, so the process deny is written after the allow, where a
  /// list widened to `kern.` could not reopen it.
  ///
  /// The nodes addressed by one pid (`kern.proc.pid`, `kern.procargs`,
  /// `kern.procargs2`) are macOS's exception: it also serves them to whoever
  /// may `proc_pidinfo` that process, whatever `sysctl-read` says, and no
  /// rule separates them from libproc. Closing them takes this list and
  /// `processInfoRules`' denial together, which is why a plugin's profile
  /// never opens `process-info-pidinfo` for another process.
  ///
  /// `kern.bootargs` is refused without a log line: libsystem asks at every
  /// start and runs without it, as in Apple's containers.
  static let sysctlRules: [String] = {
    let quoted = { (names: [String]) in names.map { "\"\($0)\"" }.joined(separator: " ") }
    return [
      "(allow sysctl-read (sysctl-name \(quoted(sysctlNames)))"
        + " (sysctl-name-prefix \(quoted(sysctlNamePrefixes))))",
      "(deny sysctl-read (sysctl-name-prefix \(quoted([deniedSysctlPrefix]))))",
      "(deny sysctl-read (with no-report) (sysctl-name \"kern.bootargs\"))",
    ]
  }()

  /// Deny-default profile generated from the manifest's `sandbox` spec plus
  /// capability composition: everything is denied except loading the binary
  /// (plugin root + system libraries, plus an interpreter outside the root),
  /// the plugin's own data dir, the system description `sysctlRules` lists,
  /// declared mach allowances, and network-outbound when the `network`
  /// capability is declared, never to the resident's own socket. Nothing
  /// opens another process (`processInfoRules`).
  static func denyDefaultSandboxProfile(
    for manifest: PluginManifest, spec: PluginSandboxSpec, root: URL, dataDir: URL,
    executablePath: String = "",
    handshakeSocketPath: String? = nil,
    settings: [String: PluginConfigValue] = [:],
    residentSocketDirectories: [String] = IPCEndpoint.standard.sandboxPaths
  ) -> String {
    let canonicalRoot = URL(fileURLWithPath: canonicalPath(root.path))
    let canonicalDataDir = URL(fileURLWithPath: canonicalPath(dataDir.path))
    let baseDataDir = canonicalDataDir.deletingLastPathComponent()
    let rootPaths = Array(Set([root.path, canonicalRoot.path])).sorted()
    let dataPaths = Array(Set([dataDir.path, canonicalDataDir.path])).sorted()
    let fsReadPaths = allowedFSReadPaths(for: manifest, settings: settings)
    var homeAllowed = rootPaths + dataPaths + fsReadPaths
    if !executablePath.isEmpty {
      let resolvedExec = canonicalPath(executablePath)
      homeAllowed.append(executablePath)
      homeAllowed.append(resolvedExec)
    }
    let rootSubpaths = rootPaths.map { "(subpath \(q($0)))" }.joined(separator: " ")
    let dataSubpaths = dataPaths.map { "(subpath \(q($0)))" }.joined(separator: " ")
    var lines = [
      "(version 1)",
      "(deny default)",
      "(allow process-exec \(rootSubpaths))",
      "(allow file-map-executable \(rootSubpaths) (subpath \"/usr/lib\")"
        + " (subpath \"/System\") (subpath \"/Library/Frameworks\")"
        + " (subpath \"/private/preboot/Cryptexes/OS\")"
        + " (subpath \"/System/Cryptexes/OS\"))",
      "(allow file-read*)",
      homeReadDeny(allowedSubpaths: homeAllowed),
      secretsReadDeny(baseDataDir: baseDataDir, allowedDataDirs: [dataDir, canonicalDataDir]),
      "(allow file* \(dataSubpaths))",
      "(allow file-write-data (literal \"/dev/null\") (literal \"/dev/dtracehelper\"))",
      "(allow file-read-metadata)",
      "(allow mach-lookup (global-name \"com.apple.logd\")"
        + " (global-name \"com.apple.diagnosticd\")"
        + " (global-name \"com.apple.system.notification_center\")"
        + " (global-name \"com.apple.system.logger\"))",
    ]
    lines.append(contentsOf: sysctlRules)
    lines.append(contentsOf: processInfoRules)
    if let sock = handshakeSocketPath, !sock.isEmpty {
      let sockURL = URL(fileURLWithPath: sock)
      let canonicalParent: String? = {
        let dir = sockURL.deletingLastPathComponent().path
        guard let resolved = Darwin.realpath(dir, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
      }()
      let realSock = canonicalParent.map {
        URL(fileURLWithPath: $0, isDirectory: true)
          .appendingPathComponent(sockURL.lastPathComponent).path
      }
      var sockPaths: [String] = [sock]
      if let realSock, realSock != sock {
        sockPaths.append(realSock)
      }
      lines.append("(allow system-socket (socket-domain AF_UNIX))")
      for sockPath in sockPaths {
        lines.append("(allow network-outbound (remote unix-socket (literal \(q(sockPath)))))")
      }
    }
    if manifest.capabilities.contains(.network) {
      lines.append("(allow network-outbound)")
      lines.append(residentSocketDeny(residentSocketDirectories))
      lines.append(loopbackDeny)
      lines.append("(allow system-socket)")
      lines.append("(allow mach-lookup (global-name \"com.apple.dnssd.service\"))")
      lines.append(
        "(allow file-read* (literal \"/etc/hosts\") (literal \"/etc/resolv.conf\")"
          + " (subpath \"/private/etc\"))")
    }
    if manifest.capabilities.contains(.networkListen), let portKey = spec.loopbackListenPortSetting
    {
      let listenEnabled: Bool = {
        guard let enabledKey = spec.loopbackListenEnabledSetting else { return true }
        if case .bool(let flag) = settings[enabledKey] { return flag }
        if case .bool(let fallback) = manifest.settings[enabledKey]?.defaultValue {
          return fallback
        }
        return false
      }()
      let listenPort: Int? = {
        if case .int(let value) = settings[portKey] { return value }
        if case .int(let fallback) = manifest.settings[portKey]?.defaultValue { return fallback }
        return nil
      }()
      if listenEnabled, let listenPort, (0...65535).contains(listenPort) {
        let portSpec = listenPort == 0 ? "*" : String(listenPort)
        lines.append("(allow system-socket (socket-domain AF_INET))")
        lines.append("(allow network-bind (local ip \"localhost:\(portSpec)\"))")
        lines.append("(allow network-inbound (local ip \"localhost:\(portSpec)\"))")
      }
    }
    if !executablePath.isEmpty && !executablePath.hasPrefix(root.path)
      && !executablePath.hasPrefix(canonicalRoot.path)
    {
      let resolved = canonicalPath(executablePath)
      let paths = resolved == executablePath ? [executablePath] : [executablePath, resolved]
      let literals = paths.map { "(literal \(q($0)))" }.joined(separator: " ")
      lines.append("(allow process-exec \(literals))")
      lines.append("(allow file-map-executable \(literals))")
    }
    let validMach = spec.mach.filter(isValidMachServiceName)
    if !validMach.isEmpty {
      let names = validMach.map { "(global-name \(q($0)))" }.joined(separator: " ")
      lines.append("(allow mach-lookup \(names))")
    }
    return lines.joined(separator: "\n")
  }

  /// Every bare-name resolution for the life of the resident. A `mise which`
  /// spawn can stall for seconds while `syspolicyd` is busy, and plugin
  /// launches and the tmux bigram capture used to pay one on every call. Callers stay off the main thread: a miss still
  /// spawns `mise`.
  static let executableResolutions = ExecutableResolutionCache()

  /// Resolve a bare tool name to an absolute path. mise is the toolchain
  /// authority (the repo mise.toml pins interpreter versions) and its
  /// activation is interactive-shell-only — the login-shell PATH never
  /// carries it — so ask `mise which` first (cwd-aware, so plugin roots
  /// under the checkout pick up the repo pins) and only then fall back to
  /// a login-PATH walk for non-mise tools. A remembered answer is served
  /// while it is still an executable file.
  static func resolveExecutable(named name: String, from directory: URL? = nil) -> String? {
    let path =
      FlashProcessEnvironment.shared.environment["PATH"] ?? FlashProcessEnvironment.fallbackPath
    let key = ExecutableResolutionCache.Key(name: name, directory: directory, searchPath: path)
    return executableResolutions.resolve(key) {
      resolveExecutableUncached(named: name, from: directory, searchPath: path)
    }
  }

  private static func resolveExecutableUncached(
    named name: String, from directory: URL?, searchPath path: String
  ) -> String? {
    if let resolved = miseWhich(name, from: directory) {
      return resolved
    }
    // The same search a terminal popup's command gets.
    return name.contains("/") ? nil : TerminalExecutable.resolve(name, path: path)
  }

  private static func miseWhich(_ name: String, from directory: URL?) -> String? {
    let candidates = [
      "\(NSHomeDirectory())/.local/bin/mise",
      "/opt/homebrew/bin/mise",
      "/usr/local/bin/mise",
    ]
    guard let mise = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    else { return nil }
    // Bound a wedged mise the same way installIfNeeded bounds installers —
    // this runs on the plugin's serial queue.
    let result = BoundedCommand.run(
      [mise, "which", name], environment: ProcessInfo.processInfo.environment,
      directory: directory?.path, timeout: 10)
    let path = result.text.trimmed
    guard result.succeeded, !path.isEmpty, FileManager.default.isExecutableFile(atPath: path)
    else { return nil }
    return path
  }

  /// Which profile a plugin launches under, in order: the per-plugin
  /// `[plugins.<id>] sandbox = false` kill switch (fail-open, logged loudly by
  /// the caller), a manifest's `"sandbox": false`, else the deny-default
  /// profile built from the manifest's spec (absent: the empty spec).
  /// Third-party install steps run under `installSandboxProfile` either way.
  static func resolvedSandboxProfile(
    manifest: PluginManifest, settings: [String: PluginConfigValue], root: URL, dataDir: URL,
    executablePath: String = "",
    handshakeSocketPath: String? = nil
  ) -> (profile: String?, mode: String) {
    if case .bool(false) = settings["sandbox"] {
      return (nil, "disabled_by_config")
    }
    guard let spec = manifest.sandboxSpec else {
      return (nil, "disabled_by_manifest")
    }
    return (
      denyDefaultSandboxProfile(
        for: manifest, spec: spec, root: root, dataDir: dataDir,
        executablePath: executablePath, handshakeSocketPath: handshakeSocketPath,
        settings: settings),
      "deny_default"
    )
  }
}

/// Remembered bare-name executable resolutions, keyed by everything one
/// reads: the name, the directory `mise which` runs in (its pins are
/// cwd-aware) and the login `PATH` the fallback walk searches. A hit is
/// served only while it is still an executable file; otherwise it is
/// dropped and resolved afresh. A failed resolution is never remembered, so
/// a miss — a tool installed later included — behaves as an uncached lookup.
final class ExecutableResolutionCache: @unchecked Sendable {
  struct Key: Hashable {
    let name: String
    let directory: String?
    let searchPath: String

    init(name: String, directory: URL?, searchPath: String) {
      self.name = name
      self.directory = directory?.standardizedFileURL.path
      self.searchPath = searchPath
    }
  }

  private let entries = OSAllocatedUnfairLock(initialState: [Key: String]())
  private let isExecutable: (String) -> Bool

  init(
    isExecutable: @escaping (String) -> Bool = {
      FileManager.default.isExecutableFile(atPath: $0)
    }
  ) {
    self.isExecutable = isExecutable
  }

  /// The remembered path for `key` while it is still executable, else
  /// `resolve()`'s answer, remembered when there is one. `resolve` runs
  /// outside the lock: concurrent misses for one key each resolve, and the
  /// last answer is kept.
  func resolve(_ key: Key, _ resolve: () -> String?) -> String? {
    if let hit = entries.withLock({ $0[key] }) {
      if isExecutable(hit) { return hit }
      entries.withLock { entries in
        if entries[key] == hit { entries[key] = nil }
      }
    }
    guard let resolved = resolve() else { return nil }
    entries.withLock { $0[key] = resolved }
    return resolved
  }
}

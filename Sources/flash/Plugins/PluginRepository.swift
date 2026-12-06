import FlashCore
import Foundation

struct PluginCommandPair: Hashable {
  var command: String
  var subcommand: String
}

/// Third-party plugin materialization (commit-pinned GitHub checkouts) and
/// on-disk plugin-root discovery. Owns nothing but `baseDataDir`; every git
/// child is argv-exec'd (no shell) with a kill-timer bound.
struct PluginRepository {
  let baseDataDir: URL

  /// Builds the git remote URL for a `github:` ref. Testability seam — the
  /// production value IS github.com; the manager reload tests point it at a
  /// local bare-repo fixture so the commit-pin fetch/checkout/verify pipeline
  /// runs without the network. `var` + internal on purpose (mirrors the
  /// PluginProcess lifecycle seams); tests must restore it.
  static var remoteURLBuilder: (_ owner: String, _ repository: String) -> String = {
    owner, repository in
    "https://github.com/\(owner)/\(repository).git"
  }

  func materialize(_ ref: PluginReference) -> (root: URL, origin: PluginOrigin)? {
    switch ref.kind {
    case .file(let path):
      return (URL(fileURLWithPath: path), .file(ref.raw))
    case .github(let owner, let repository, let commit):
      let root = baseDataDir.appendingPathComponent("github/\(owner)-\(repository)-\(commit)")
      let url = Self.remoteURLBuilder(owner, repository)
      do {
        try FileManager.default.createDirectory(
          at: root.deletingLastPathComponent(),
          withIntermediateDirectories: true)
        // The directory name embeds the commit, so a populated root means we
        // already checked that exact SHA out — skip any network round trip.
        // This also means a previously vetted plugin keeps working offline.
        let head = root.appendingPathComponent(".git/HEAD")
        if FileManager.default.fileExists(atPath: head.path),
          verifyGitCommit(root: root, commit: commit)
        {
          return (root, .github(ref.raw))
        }
        // Fresh fetch: init an empty repo, fetch *exactly* the requested
        // commit, then check it out and verify HEAD matches. We never run
        // `git pull` on an existing tree — that would let a moving upstream
        // ref silently slide the worktree forward.
        if FileManager.default.fileExists(atPath: root.path) {
          try FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard runGit(["init", "--quiet"], in: root, remoteURL: url),
          runGit(["remote", "add", "origin", url], in: root, remoteURL: url),
          runGit(
            ["fetch", "--depth", "1", "--no-tags", "origin", commit], in: root, remoteURL: url),
          runGit(
            ["checkout", "--quiet", "--no-recurse-submodules", commit], in: root, remoteURL: url),
          verifyGitCommit(root: root, commit: commit)
        else {
          FlashLog.warn(
            "[plugins] github checkout did not match pinned commit \(commit)",
            fields: ["ref": ref.raw, "root": root.path, "commit": commit])
          return nil
        }
        return (root, .github(ref.raw))
      } catch {
        FlashLog.warn(
          "[plugins] failed to materialize \(ref.raw): \(error)",
          fields: ["ref": ref.raw, "root": root.path, "error": String(describing: error)])
        return nil
      }
    }
  }

  /// True iff `git rev-parse HEAD` inside `root` returns exactly `commit` AND
  /// the working tree has zero modifications or untracked files — ensuring an
  /// install step or tampering cannot persist silently in a cached checkout.
  private func verifyGitCommit(root: URL, commit: String) -> Bool {
    guard let head = runGitCapture(["rev-parse", "HEAD"], in: root),
      head.trimmed.lowercased() == commit,
      let status = runGitCapture(["status", "--porcelain", "--untracked-files=normal"], in: root),
      status.trimmed.isEmpty
    else { return false }
    return true
  }

  /// Hardened git config flags + sanitized environment preventing global
  /// hooks, fsmonitor, LFS/smudge filters, submodule recursion, and (for
  /// https remotes) local file-protocol redirects during checkout.
  private static func hardenedGitArguments(_ arguments: [String], remoteURL: String? = nil)
    -> [String]
  {
    var prefix = [
      "/usr/bin/env", "git",
      "-c", "core.hooksPath=/dev/null",
      "-c", "core.fsmonitor=false",
      "-c", "submodule.recurse=false",
      "-c", "filter.lfs.smudge=",
      "-c", "filter.lfs.process=",
      "-c", "filter.lfs.required=false",
    ]
    if let remoteURL, remoteURL.hasPrefix("https://") {
      prefix.append(contentsOf: ["-c", "protocol.file.allow=never"])
    }
    return prefix + arguments
  }

  private static func sanitizedGitEnvironment() -> [String: String] {
    let base = FlashProcessEnvironment.shared.environment
    var env: [String: String] = [
      "PATH": base["PATH"] ?? FlashProcessEnvironment.fallbackPath,
      "HOME": NSTemporaryDirectory(),
      "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_GLOBAL": "/dev/null",
      "GIT_TERMINAL_PROMPT": "0",
      "GIT_ASKPASS": "/usr/bin/false",
    ]
    for key in ["TMPDIR", "LANG", "LC_ALL", "SSL_CERT_FILE", "SSL_CERT_DIR"] {
      if let value = base[key] { env[key] = value }
    }
    return env
  }

  /// Run a `git` subcommand using an explicit argv (no shell). Returns true on
  /// exit status 0. 60s timeout protects config reload from a network-stalled
  /// `git fetch` — without it a stuck child would hang the whole reload; the
  /// timeout ends git's helpers too (`BoundedCommand`).
  private func runGit(
    _ arguments: [String],
    in root: URL,
    remoteURL: String? = nil,
    timeoutSeconds: TimeInterval = 60
  ) -> Bool {
    BoundedCommand.run(
      Self.hardenedGitArguments(arguments, remoteURL: remoteURL),
      environment: Self.sanitizedGitEnvironment(),
      directory: root.path, timeout: timeoutSeconds, capture: .none
    ).succeeded
  }

  /// Run a `git` subcommand and return its stdout on success. Used to read
  /// `git rev-parse HEAD` and `git status` for commit-pin verification.
  private func runGitCapture(
    _ arguments: [String],
    in root: URL,
    timeoutSeconds: TimeInterval = 30
  ) -> String? {
    let result = BoundedCommand.run(
      Self.hardenedGitArguments(arguments),
      environment: Self.sanitizedGitEnvironment(),
      directory: root.path, timeout: timeoutSeconds, capture: .stdout)
    return result.succeeded ? result.text : nil
  }

  static func manifestRoots(in candidates: [URL], fileManager fm: FileManager = .default) -> [URL] {
    var roots: [URL] = []
    var seenBases = Set<String>()
    var seenRoots = Set<String>()
    for candidate in candidates {
      let bases = [candidate, candidate.resolvingSymlinksInPath()]
      for base in bases where seenBases.insert(base.path).inserted {
        guard
          let children = try? fm.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])
        else { continue }
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
          let root = child.resolvingSymlinksInPath()
          guard fm.fileExists(atPath: root.appendingPathComponent("manifest.json").path) else {
            continue
          }
          guard seenRoots.insert(root.path).inserted else { continue }
          roots.append(root)
        }
      }
    }
    return roots
  }

  /// Every bundled official plugin identifier discovered under `officialPluginRoots`.
  static func officialPluginIDs(roots: [URL] = officialPluginRoots()) -> Set<String> {
    var ids = Set<String>()
    for root in roots {
      if let manifest = try? PluginManifest.load(from: root) {
        ids.insert(manifest.id)
      }
    }
    return ids
  }

  /// The bundled plugins' own commands by `(command, subcommand)`, with the
  /// arguments each declares; `subcommand` is `*` for a wildcard. Config and
  /// the CLI accept `flash <command> <subcommand>` for these, the same shape
  /// as `:command subcommand`, and hold their arguments to the declaration.
  static let declaredCommands: [PluginCommandPair: PluginCommandRegistration] = {
    struct Commands: Decodable {
      var commands: [PluginCommandRegistration]?
    }
    var declared: [PluginCommandPair: PluginCommandRegistration] = [:]
    func register(_ commands: [PluginCommandRegistration]) {
      for var command in commands {
        command.command = command.command.trimmed.lowercased()
        command.subcommand = command.subcommand.trimmed.lowercased()
        // An entry under one of Flash's topics is a core command the plugin
        // performs, never a plugin command the CLI could name.
        guard !command.command.isEmpty, !command.isCoreCommand else { continue }
        let pair = PluginCommandPair(command: command.command, subcommand: command.subcommand)
        if declared[pair] == nil { declared[pair] = command }
      }
    }
    for root in manifestRoots(in: officialPluginRoots() + [sourceTreePluginsDirectory]) {
      let url = root.appendingPathComponent("manifest.json")
      guard let data = try? Data(contentsOf: url),
        let manifest = try? JSONDecoder().decode(Commands.self, from: data)
      else { continue }
      register(manifest.commands ?? [])
    }
    return declared
  }()

  /// The bundled registration `flash <command> <subcommand>` names: that
  /// pair, else the `*` wildcard of the same command.
  static func declaredCommand(_ command: String, subcommand: String)
    -> PluginCommandRegistration?
  {
    let command = command.lowercased()
    return declaredCommands[
      PluginCommandPair(command: command, subcommand: subcommand.lowercased())]
      ?? declaredCommands[PluginCommandPair(command: command, subcommand: "*")]
  }

  /// Lowercased bang token → the bundled plugin whose manifest declares it,
  /// the `*` catch-all left out. `[flashlight.bangs]` may not take one.
  static let declaredBangOwners: [String: String] = {
    var owners: [String: String] = [:]
    for root in manifestRoots(in: officialPluginRoots() + [sourceTreePluginsDirectory]) {
      let url = root.appendingPathComponent("manifest.json")
      guard let data = try? Data(contentsOf: url),
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let id = json["id"] as? String, let bangs = json["bangs"] as? [[String: Any]]
      else { continue }
      for bang in bangs {
        guard let token = bang["token"] as? String else { continue }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "*", owners[trimmed] == nil else { continue }
        owners[trimmed] = id
      }
    }
    return owners
  }()

  /// `Plugins/` of the checkout this binary was built from, where a
  /// development run finds the bundled manifests.
  private static let sourceTreePluginsDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // Plugins
    .deletingLastPathComponent()  // flash
    .deletingLastPathComponent()  // Sources
    .deletingLastPathComponent()  // repo root
    .appendingPathComponent("Plugins")

  static func officialPluginRoots(
    bundleURL: URL = Bundle.main.bundleURL,
    resourceURL: URL? = Bundle.main.resourceURL,
    workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
  ) -> [URL] {
    // An installed resident trusts its signed bundle only. Its launch
    // directory may be a downloaded repository containing arbitrary Plugins.
    if bundleURL.pathExtension.lowercased() == "app" {
      return manifestRoots(in: resourceURL.map { [$0.appendingPathComponent("Plugins")] } ?? [])
    }
    let candidates = [
      resourceURL?.appendingPathComponent("Plugins"),
      workingDirectory.appendingPathComponent("Plugins"),
    ].compactMap { $0 }
    return manifestRoots(in: candidates)
  }

  /// Resolve the absolute executable URL for a standalone plugin manifest,
  /// refusing any symlink whose resolved target escapes `root`.
  static func binaryURL(for manifest: PluginManifest, root: URL) -> URL? {
    guard let filename = manifest.binary else { return nil }
    let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
    let candidate = root.appendingPathComponent(filename).resolvingSymlinksInPath()
      .standardizedFileURL
    let rootPrefix =
      canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
    guard candidate.path.hasPrefix(rootPrefix) else { return nil }
    return candidate
  }

  static func defaultDataDir() -> URL {
    // The test runner gets a directory of its own: a test that boots the
    // resident's manager never writes into the user's plugin data.
    guard NSClassFromString("XCTestCase") == nil else { return testDataDir }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/Flash/Plugins")
  }

  private static let testDataDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("flash-plugin-data-\(ProcessInfo.processInfo.processIdentifier)")
}

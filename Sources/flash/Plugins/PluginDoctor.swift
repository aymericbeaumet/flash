import Foundation

/// The plugin half of `flash resident doctor` / `:doctor` — turns "a plugin doesn't
/// work" into a self-service diagnosis instead of a support thread. Pure
/// over the runtime statuses plus on-disk state; every check reports a
/// line, problems are prefixed `!!` and counted. Runs off-main (profile
/// compilation execs sandbox-exec per sandboxed plugin).
enum PluginDoctor {

  struct Report {
    var lines: [String]
    var issues: Int
  }

  /// Appended to a generated profile so sandbox-exec can run /usr/bin/true
  /// as the compile oracle — append-only rules can only widen, so the real
  /// profile text is still what must compile. Exit codes, pinned
  /// empirically: 65 = compile error, 71 = exec denied, 0 = ran.
  private static let trueAllowance = """

    (allow process-exec (literal "/usr/bin/true"))
    (allow file-map-executable (literal "/usr/bin/true"))
    (allow file-read* (literal "/usr/bin/true"))
    """

  static func run(
    statuses: [PluginStatus],
    doctorReplies: [String: ProtocolV1.DoctorCheckReply] = [:]
  ) -> Report {
    var lines: [String] = []
    var issues = 0
    lines.append("protocol v\(PluginProtocol.version); \(statuses.count) plugin(s)")
    for status in statuses.sorted(by: { $0.id < $1.id }) {
      var problems: [String] = []
      var notes: [String] = ["state=\(status.state)", "activation=\(status.activation)"]
      if status.state == "failed" {
        problems.append("parked failed\(status.lastError.map { ": \($0)" } ?? "")")
      } else if let error = status.lastError {
        notes.append("last_error=\(error)")
      }
      if status.restartCount > 0 {
        notes.append("restarts=\(status.restartCount)")
      }

      if status.root.isEmpty {
        notes.append("sandbox=in_process")
      } else {
        let root = URL(fileURLWithPath: status.root)
        let manifest: PluginManifest?
        do {
          manifest = try PluginManifest.load(from: root)
        } catch {
          manifest = nil
          problems.append("manifest: \(error)")
        }

        if let manifest {
          if manifest.isDataPack {
            notes.append("sandbox=data_pack")
          } else {
            if let issue = execIssue(manifest: manifest, root: root) {
              problems.append(issue)
            }
            let dataDir = PluginRepository.defaultDataDir().appendingPathComponent(manifest.id)
            let resolved = PluginSandbox.resolvedSandboxProfile(
              manifest: manifest, settings: [:], root: root, dataDir: dataDir)
            notes.append("sandbox=\(resolved.mode)")
            if let profile = resolved.profile, let issue = profileIssue(profile) {
              problems.append(issue)
            }
          }
        }
      }

      if let reply = doctorReplies[status.id] {
        for entry in reply.checks {
          let label = entry.detail.map { "\(entry.name): \($0)" } ?? entry.name
          switch entry.status {
          case .ok:
            notes.append("check \(label)=ok")
          case .warn:
            notes.append("warn: \(label)")
          case .error:
            problems.append("check \(label)")
          }
        }
        if reply.status == .error && !reply.checks.contains(where: { $0.status == .error }) {
          problems.append("doctor.check reported error")
        }
      }

      let marker = problems.isEmpty ? "ok" : "!!"
      issues += problems.isEmpty ? 0 : 1
      let detail = (problems + notes).joined(separator: "; ")
      lines.append("\(marker) \(status.id): \(detail)")
    }
    return Report(lines: lines, issues: issues)
  }

  /// Mirrors launch binary resolution so the diagnosis matches what spawn
  /// would actually do.
  private static func execIssue(manifest: PluginManifest, root: URL) -> String? {
    guard let binary = manifest.binary else { return nil }
    guard let url = PluginRepository.binaryURL(for: manifest, root: root),
      FileManager.default.isExecutableFile(atPath: url.path)
    else {
      return "binary: \(binary) missing — run `mise run build:plugins`"
    }
    return nil
  }

  private static func profileIssue(_ profile: String) -> String? {
    let result = BoundedCommand.run(
      [PluginSandbox.sandboxExecPath, "-p", profile + trueAllowance, "/usr/bin/true"],
      environment: ProcessInfo.processInfo.environment, timeout: 10, capture: .stderr)
    if let failure = result.launchFailure {
      return "sandbox: cannot run sandbox-exec (\(failure))"
    }
    if result.succeeded { return nil }
    if result.timedOut { return "sandbox: profile check timed out" }
    return "sandbox: profile check failed (exit \(result.status ?? -1)) "
      + result.errorText.trimmed.prefix(160)
  }
}

import FlashCore
import Foundation

/// Compiles third-party Rust plugin crates from source (`Cargo.toml`) into
/// standalone executables, audits their Mach-O dynamic library dependencies
/// (`otool -L` — system libraries only), and pins their SHA-256 digest.
enum RustPluginBuilder {
  struct BuildResult: Equatable, Sendable {
    let binaryURL: URL
    let sha256: String
    let linkedLibraries: [String]
  }

  enum BuildError: Error, Equatable, CustomStringConvertible {
    case missingCargoManifest(String)
    case missingCargoLock(String)
    case cargoUnavailable
    case buildFailed(status: Int32, stderr: String)
    case binaryNotFound(String)
    case otoolFailed(status: Int32, stderr: String)
    case disallowedDynamicLibrary(String)
    case hashFailed(String)

    var description: String {
      switch self {
      case .missingCargoManifest(let path): return "Cargo.toml not found in \(path)"
      case .missingCargoLock(let path):
        return "Cargo.lock is required for reproducible --locked builds in \(path)"
      case .cargoUnavailable: return "cargo executable not found in PATH"
      case .buildFailed(let status, let stderr):
        return "cargo build failed (status \(status)): \(stderr)"
      case .binaryNotFound(let name): return "built plugin binary \(name) not found"
      case .otoolFailed(let status, let stderr):
        return "otool -L audit failed (status \(status)): \(stderr)"
      case .disallowedDynamicLibrary(let lib):
        return "plugin binary links disallowed non-system library: \(lib)"
      case .hashFailed(let detail): return "failed to hash plugin binary: \(detail)"
      }
    }
  }

  /// Allowed Mach-O dylib path prefixes for standalone plugin binaries.
  static let allowedLibraryPrefixes: [String] = [
    "/System/Library/",
    "/usr/lib/",
  ]

  static let otoolPath = "/usr/bin/otool"
  static let defaultBuildTimeout: TimeInterval = 300
  static let defaultAuditTimeout: TimeInterval = 10

  /// Parses `otool -L <binary>` stdout into referenced dylib paths (skipping
  /// the header line `<path>:` and any compatibility/current version suffixes).
  static func parseOtoolLibraries(_ stdout: String) -> [String] {
    var libraries: [String] = []
    for rawLine in stdout.split(separator: "\n", omittingEmptySubsequences: true) {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty || line.hasSuffix(":") { continue }
      let path: String
      if let paren = line.range(of: " (") {
        path = String(line[..<paren.lowerBound]).trimmingCharacters(in: .whitespaces)
      } else {
        path = line
      }
      if !path.isEmpty {
        libraries.append(path)
      }
    }
    return libraries
  }

  /// Verifies that every linked dylib in `libraries` belongs strictly to
  /// macOS system libraries (`/System/Library/` or `/usr/lib/`).
  static func validateLinkedLibraries(_ libraries: [String]) throws(BuildError) {
    for library in libraries {
      let allowed = allowedLibraryPrefixes.contains { library.hasPrefix($0) }
      guard allowed else {
        throw .disallowedDynamicLibrary(library)
      }
    }
  }

  /// Audits an existing standalone binary using `/usr/bin/otool -L` and returns
  /// its verified system library list and SHA-256 hex digest.
  static func auditBinary(
    at binaryURL: URL,
    timeout: TimeInterval = defaultAuditTimeout
  ) throws(BuildError) -> BuildResult {
    let fm = FileManager.default
    guard fm.isExecutableFile(atPath: binaryURL.path) else {
      throw .binaryNotFound(binaryURL.path)
    }
    let output = BoundedCommand.run(
      [otoolPath, "-L", binaryURL.path],
      environment: ["PATH": "/usr/bin:/bin"],
      timeout: timeout,
      capture: .separate,
      outputLimit: 256 * 1024)
    guard output.succeeded else {
      let detail = (output.launchFailure ?? output.errorText).trimmingCharacters(
        in: .whitespacesAndNewlines)
      throw .otoolFailed(status: output.status ?? -1, stderr: detail)
    }
    let libraries = parseOtoolLibraries(output.text)
    try validateLinkedLibraries(libraries)
    let hash: String
    do {
      hash = try BinaryMetadataReader.sha256Hex(ofFileAt: binaryURL)
    } catch {
      throw .hashFailed(error.description)
    }
    return BuildResult(binaryURL: binaryURL, sha256: hash, linkedLibraries: libraries)
  }

  /// Builds a Rust plugin crate in `sourceDirectory` with
  /// `cargo build --release --locked`, copies the resulting `binaryName` into
  /// `destinationDirectory`, audits its linked dylibs with `otool -L`, and
  /// returns its pinned SHA-256 digest.
  static func build(
    sourceDirectory: URL,
    binaryName: String,
    destinationDirectory: URL,
    cargoPath: String? = nil,
    targetDirectory: URL? = nil,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    timeout: TimeInterval = defaultBuildTimeout
  ) throws(BuildError) -> BuildResult {
    let fm = FileManager.default
    let cargoToml = sourceDirectory.appendingPathComponent("Cargo.toml")
    guard fm.fileExists(atPath: cargoToml.path) else {
      throw .missingCargoManifest(sourceDirectory.path)
    }
    let cargoLock = sourceDirectory.appendingPathComponent("Cargo.lock")
    guard fm.fileExists(atPath: cargoLock.path) else {
      throw .missingCargoLock(sourceDirectory.path)
    }
    guard let resolvedCargo = cargoPath ?? resolveCargo(environment: environment) else {
      throw .cargoUnavailable
    }

    let resolvedTarget =
      targetDirectory ?? sourceDirectory.appendingPathComponent("target", isDirectory: true)
    var args = [
      "build",
      "--release",
      "--locked",
      "--manifest-path", cargoToml.path,
      "--bin", binaryName,
      "--target-dir", resolvedTarget.path,
    ]
    if environment["FLASH_OFFLINE_BUILD"] == "1" {
      args.append("--offline")
    }

    var sanitizedEnv = PluginProcess.sanitizedPluginEnvironment(base: environment, overrides: [:])
    if let cargoHome = environment["CARGO_HOME"], !cargoHome.isEmpty {
      sanitizedEnv["CARGO_HOME"] = cargoHome
    }
    if let rustupHome = environment["RUSTUP_HOME"], !rustupHome.isEmpty {
      sanitizedEnv["RUSTUP_HOME"] = rustupHome
    }

    let buildOutput = BoundedCommand.run(
      [resolvedCargo] + args,
      environment: sanitizedEnv,
      directory: sourceDirectory.path,
      timeout: timeout,
      capture: .separate,
      outputLimit: 1024 * 1024)
    guard buildOutput.succeeded else {
      let detail = (buildOutput.launchFailure ?? buildOutput.errorText).trimmingCharacters(
        in: .whitespacesAndNewlines)
      throw .buildFailed(status: buildOutput.status ?? -1, stderr: detail)
    }

    let builtBinary = resolvedTarget.appendingPathComponent("release/\(binaryName)")
    guard fm.isExecutableFile(atPath: builtBinary.path) else {
      throw .binaryNotFound(builtBinary.path)
    }

    let audit = try auditBinary(at: builtBinary)

    let destinationBinary = destinationDirectory.appendingPathComponent(binaryName)
    if builtBinary.standardizedFileURL != destinationBinary.standardizedFileURL {
      do {
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationBinary.path) {
          try fm.removeItem(at: destinationBinary)
        }
        try fm.copyItem(at: builtBinary, to: destinationBinary)
      } catch {
        throw .hashFailed("failed to install built binary: \(error)")
      }
    }

    return BuildResult(
      binaryURL: destinationBinary,
      sha256: audit.sha256,
      linkedLibraries: audit.linkedLibraries)
  }

  private static func resolveCargo(environment: [String: String]) -> String? {
    let fm = FileManager.default
    let pathEntries = (environment["PATH"] ?? FlashProcessEnvironment.fallbackPath)
      .split(separator: ":")
      .map(String.init)
    var candidates = pathEntries.map { "\($0)/cargo" }
    if let home = environment["HOME"], !home.isEmpty {
      candidates.append("\(home)/.cargo/bin/cargo")
    }
    return candidates.first { fm.isExecutableFile(atPath: $0) }
  }
}

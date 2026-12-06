import Foundation
import XCTest

@testable import flash

final class PluginDistributionTests: XCTestCase {
  func testPackagedAppNeverDiscoversOfficialPluginsFromWorkingDirectory() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-discovery-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: temp) }
    let bundle = temp.appendingPathComponent("Flash.app")
    let resources = bundle.appendingPathComponent("Contents/Resources")
    let workingDirectory = temp.appendingPathComponent("untrusted")
    let bundled = resources.appendingPathComponent("Plugins/bundled")
    let injected = workingDirectory.appendingPathComponent("Plugins/injected")
    for root in [bundled, injected] {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try "{}".write(
        to: root.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    }
    XCTAssertEqual(
      PluginRepository.officialPluginRoots(
        bundleURL: bundle, resourceURL: resources, workingDirectory: workingDirectory
      ).map(\.path),
      [bundled.path])
    try FileManager.default.removeItem(at: resources.appendingPathComponent("Plugins"))
    XCTAssertTrue(
      PluginRepository.officialPluginRoots(
        bundleURL: bundle, resourceURL: resources, workingDirectory: workingDirectory
      ).isEmpty,
      "a broken bundle must never substitute plugins from its launch directory")
    XCTAssertEqual(
      PluginRepository.officialPluginRoots(
        bundleURL: temp.appendingPathComponent("flash"), resourceURL: nil,
        workingDirectory: workingDirectory
      ).map(\.path),
      [injected.path], "standalone development binaries can discover their source tree")
  }

  func testRequiredSandboxNeverFallsBackToUncontainedRuntime() throws {
    let id = "missing-sandbox-runtime"
    let fixture = try PluginFixtureKit.make(
      id: id,
      manifest: PluginFixtureKit.manifest(id: id, extra: #""status":["state"]"#, sandboxed: true),
      script: PluginFixtureKit.script())
    let missing = fixture.root.appendingPathComponent("missing-sandbox-exec").path
    let process = PluginProcess(
      root: fixture.root, manifest: try PluginManifest.load(from: fixture.root),
      origin: .file("file:\(fixture.root.path)"), baseDataDir: fixture.baseDataDir,
      watchFiles: false,
      sandboxExecPath: missing)
    defer {
      process.stopAndWait(reason: "test")
      fixture.cleanup()
    }
    process.start()
    waitUntilTrue("sandbox preflight settled") {
      process.statusSnapshot().lastError != nil || process.runtimeStateSnapshot() == .running
    }
    XCTAssertEqual(fixture.spawnCount(), 0, "a required sandbox must never fail open")
    XCTAssertTrue(process.statusSnapshot().lastError?.contains(missing) == true)
  }

  func testExplicitSandboxDisableDoesNotRequireTheSandboxExecutable() throws {
    // The user's `[plugins.<id>] sandbox = false` and a manifest's
    // `"sandbox": false` both run the child uncontained.
    let cases: [(id: String, sandboxed: Bool, settings: [String: PluginConfigValue])] = [
      ("sandbox-disabled-by-config", true, ["sandbox": .bool(false)]),
      ("sandbox-disabled-by-manifest", false, [:]),
    ]
    for (id, sandboxed, settings) in cases {
      let fixture = try PluginFixtureKit.make(
        id: id, manifest: PluginFixtureKit.manifest(id: id, sandboxed: sandboxed),
        script: PluginFixtureKit.script())
      let process = PluginProcess(
        root: fixture.root, manifest: try PluginManifest.load(from: fixture.root),
        origin: .file("file:\(fixture.root.path)"), baseDataDir: fixture.baseDataDir,
        watchFiles: false, settings: settings,
        sandboxExecPath: fixture.root.appendingPathComponent("missing-sandbox-exec").path,
        installLogDirectory: fixture.baseDataDir.appendingPathComponent("logs"))
      defer {
        process.stopAndWait(reason: "test")
        fixture.cleanup()
      }
      process.start()
      waitUntilTrue("\(id): explicitly uncontained child running") {
        process.runtimeStateSnapshot() == .running
      }
      XCTAssertEqual(fixture.spawnCount(), 1, id)
      XCTAssertNil(process.statusSnapshot().lastError, id)
    }
  }

  func testManifestRejectsIDsThatEscapeOrConfuseItsDataDirectory() throws {
    for id in [
      "../escape", "/tmp/escape", ".", "..", "nested/plugin", "nested\\plugin", "two words",
      "quote\"id", "line\nbreak", " leading", "trailing ", "MixedCase",
    ] {
      let data = try JSONSerialization.data(withJSONObject: [
        "id": id, "name": "Fixture", "version": "1.0.0", "description": "fixture",
      ])
      let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
      XCTAssertThrowsError(try manifest.validate(), "unsafe id accepted: \(id.debugDescription)")
    }
    for id in ["example", "2fa", "my-plugin", "my_plugin", "my.plugin"] {
      let data = try JSONSerialization.data(withJSONObject: [
        "id": id, "name": "Fixture", "version": "1.0.0", "description": "fixture",
      ])
      let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
      XCTAssertNoThrow(try manifest.validate(), id)
    }
  }
}

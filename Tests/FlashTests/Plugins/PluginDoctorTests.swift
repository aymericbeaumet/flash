import XCTest

@testable import flash

final class PluginDoctorTests: XCTestCase {
  private func status(id: String, root: String, state: String = "running") -> PluginStatus {
    PluginStatus(
      id: id, name: id, version: "0.1.0", description: "", origin: "official",
      root: root, state: state, activation: "resident", pid: nil, startedAtUnixMs: nil,
      sourceCount: 0, commandCount: 0, restartCount: 0, lastError: nil,
      lastLog: nil, cpuTimeMs: nil, memoryBytes: nil, onlyBundleIDs: [],
      priority: 25, commands: [], statusSegments: [:])
  }

  func testHealthyBundledPluginReportsOkWithSandboxMode() throws {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
      .appendingPathComponent("Plugins/answers")
    try XCTSkipUnless(
      FileManager.default.fileExists(atPath: root.appendingPathComponent("manifest.json").path),
      "run from the repo root")
    let report = PluginDoctor.run(statuses: [status(id: "answers", root: root.path)])
    XCTAssertEqual(report.issues, 0, report.lines.joined(separator: "\n"))
    let line = try XCTUnwrap(report.lines.first { $0.contains("answers") })
    XCTAssertTrue(line.hasPrefix("ok "), line)
    XCTAssertTrue(line.contains("sandbox="), line)
  }

  func testFailedStateAndMissingManifestAreIssues() {
    var parked = status(id: "ghost", root: "/nonexistent/ghost", state: "failed")
    parked.lastError = "boom"
    let report = PluginDoctor.run(statuses: [parked])
    XCTAssertEqual(report.issues, 1)
    let line = report.lines.joined(separator: "\n")
    XCTAssertTrue(line.contains("!! ghost"), line)
    XCTAssertTrue(line.contains("parked failed: boom"), line)
    XCTAssertTrue(line.contains("manifest:"), line)
  }

  func testNativeInProcessPluginReportsOkWithoutDiskManifest() throws {
    let report = PluginDoctor.run(statuses: [status(id: "system", root: "")])
    XCTAssertEqual(report.issues, 0, report.lines.joined(separator: "\n"))
    let line = try XCTUnwrap(report.lines.first { $0.contains("system") })
    XCTAssertTrue(line.hasPrefix("ok "), line)
    XCTAssertTrue(line.contains("sandbox=in_process"), line)
  }

  func testMissingBinaryArtifactIsFlaggedAsIssue() throws {
    let temp = FileManager.default.temporaryDirectory
      .appendingPathComponent("flash-doctor-binary-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    try """
    {
      "id": "missingbin",
      "name": "Missing",
      "version": "0.1.0",
      "description": "fixture",
      "binary": "flash-plugin-missingbin"
    }
    """.write(
      to: temp.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
    let report = PluginDoctor.run(statuses: [status(id: "missingbin", root: temp.path)])
    XCTAssertEqual(report.issues, 1)
    let line = try XCTUnwrap(report.lines.first { $0.contains("missingbin") })
    XCTAssertTrue(line.hasPrefix("!! "), line)
    XCTAssertTrue(line.contains("binary:"), line)
  }
}

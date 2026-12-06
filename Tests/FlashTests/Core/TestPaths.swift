import Foundation

/// Directory-depth-independent paths for tests in `Tests/FlashTests/**`.
enum TestPaths {
  /// Repository root (the nearest ancestor containing `Package.swift`).
  static let repoRoot: URL = {
    var cursor = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    while cursor.path != "/" {
      if FileManager.default.fileExists(
        atPath: cursor.appendingPathComponent("Package.swift").path)
      {
        return cursor
      }
      cursor = cursor.deletingLastPathComponent()
    }
    preconditionFailure("Could not locate repository root (Package.swift) from \(#filePath)")
  }()

  /// `<repo>/Tests` directory (contains shared fixtures like `StatusFormatFixtures/`).
  static let testsDir: URL = repoRoot.appendingPathComponent("Tests", isDirectory: true)
}

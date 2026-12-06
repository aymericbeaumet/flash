import FlashCore

@testable import flash

/// The bundled terminal emulator declarations, which production publishes
/// with every plugin snapshot. A test that exercises terminal rules declares
/// it itself: a plugin-manager test may have published another set.
enum TerminalEmulatorFixture {
  static let official: Set<String> = {
    var emulators = Set<String>()
    for root in PluginRepository.officialPluginRoots() {
      if let manifest = try? PluginManifest.load(from: root) {
        emulators.formUnion(manifest.terminalEmulators)
      }
    }
    return emulators
  }()

  static func declareOfficial() {
    TerminalEmulators.declared.declare(official)
  }
}

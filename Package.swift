// swift-tools-version: 5.10
import PackageDescription

// Project-wide swift compiler flags.
//
// - `-warnings-as-errors` forces fresh code to compile cleanly; we don't
//   want to ship master with a backlog of "soft" warnings that mask real
//   regressions when something genuinely starts misbehaving.
// - The upcoming-feature flags walk the codebase a few Swift-evolution
//   defaults early so the Swift-6 transition is a no-op: existential-any
//   syntax stays explicit, integer-literal narrowing is rejected at
//   compile time, and importing a module no longer re-exports its own
//   imports by accident.
let strictSwiftSettings: [SwiftSetting] = [
  .unsafeFlags(["-warnings-as-errors"]),
  .enableUpcomingFeature("ForwardTrailingClosures"),
  .enableUpcomingFeature("ConciseMagicFile"),
  .enableUpcomingFeature("BareSlashRegexLiterals"),
  .enableUpcomingFeature("DeprecateApplicationMain"),
  .enableUpcomingFeature("ImportObjcForwardDeclarations"),
  .enableUpcomingFeature("DisableOutwardActorInference"),
]

// The resident's own modules are optimized in the debug configuration too:
// `install:dev` and `swift test` both build it, and the dev resident is the
// one in daily use. Unoptimized, the 1 Hz status bar's evaluation and layout
// cost 3–4× as much CPU (`StatusBarCostBenchmarkTests`), and so does every
// other hot path. `-assert-config Debug` keeps `assert` live for tests, and
// sharing the debug build directory keeps `swift test` and the dev install
// from rebuilding each other's products.
let optimizedInDebug: [SwiftSetting] = [
  .unsafeFlags(["-O", "-assert-config", "Debug"], .when(configuration: .debug))
]

// Complete data-race checking, one module at a time from the leaves up. With
// `-warnings-as-errors` a module that carries it stays clean. `flash` is clean
// under targeted checking, which covers the code that names a `@Sendable`
// closure, an actor or `async`; its count under complete checking is held to a
// falling baseline (`mise run check:concurrency`).
let checkedConcurrency: [SwiftSetting] = [.enableExperimentalFeature("StrictConcurrency")]
let targetedConcurrency: [SwiftSetting] = [
  .enableExperimentalFeature("StrictConcurrency=targeted")
]

let package = Package(
  name: "Flash",
  platforms: [.macOS(.v13)],
  products: [
    .executable(name: "flash", targets: ["flash"]),
    .executable(name: "flash-vimium-oracle", targets: ["flash-vimium-oracle"]),
    .executable(name: "flash-native-fixture", targets: ["flash-native-fixture"]),
    .executable(name: "flash-native-oracle", targets: ["flash-native-oracle"]),
    .executable(name: "flash-electron-oracle", targets: ["flash-electron-oracle"]),
    .executable(name: "flash-sandbox-probe", targets: ["flash-sandbox-probe"]),
    .library(name: "FlashCore", targets: ["FlashCore"]),
    .library(name: "FlashProviders", targets: ["FlashProviders"]),
    .library(name: "FlashIntegrationTestSupport", targets: ["FlashIntegrationTestSupport"]),
    .library(name: "FlashBrowserTestSupport", targets: ["FlashBrowserTestSupport"]),
  ],
  dependencies: [
    .package(url: "https://github.com/LebJe/TOMLKit.git", from: "0.6.0")
  ],
  targets: [
    .binaryTarget(name: "GhosttyVt", path: "build/ghostty/ghostty-vt.xcframework"),
    // The terminal hot path (frame extraction, cell decoding, drawing) is
    // optimized in the dev build like the rest of the resident.
    .target(
      name: "CFlashTerminal", dependencies: ["GhosttyVt"], path: "Sources/CFlashTerminal",
      publicHeadersPath: "include",
      cSettings: [.unsafeFlags(["-O2"], .when(configuration: .debug))]),
    .target(
      name: "FlashTerminal", dependencies: ["CFlashTerminal", "FlashCore"],
      swiftSettings: strictSwiftSettings + optimizedInDebug + checkedConcurrency),
    .executableTarget(
      name: "flash",
      dependencies: [
        "FlashCore", "FlashProviders", "FlashTerminal",
        .product(name: "TOMLKit", package: "TOMLKit"),
      ],
      path: "Sources/flash",
      resources: [.copy("Resources/inspector.html")],
      swiftSettings: strictSwiftSettings + optimizedInDebug + targetedConcurrency,
      linkerSettings: [.linkedFramework("IOKit")]
    ),
    .executableTarget(
      name: "flash-vimium-oracle",
      dependencies: [
        "FlashCore", "FlashProviders", "FlashIntegrationTestSupport",
        "FlashBrowserTestSupport",
      ],
      path: "Sources/flash-vimium-oracle",
      swiftSettings: strictSwiftSettings
    ),
    .executableTarget(
      name: "flash-native-fixture",
      path: "Sources/flash-native-fixture",
      swiftSettings: strictSwiftSettings
    ),
    .executableTarget(
      name: "flash-native-oracle",
      dependencies: ["FlashCore", "FlashProviders", "FlashIntegrationTestSupport"],
      path: "Sources/flash-native-oracle",
      swiftSettings: strictSwiftSettings
    ),
    .executableTarget(
      name: "flash-electron-oracle",
      dependencies: ["FlashCore", "FlashProviders", "FlashIntegrationTestSupport"],
      path: "Sources/flash-electron-oracle",
      swiftSettings: strictSwiftSettings
    ),
    // What a process reads from the kernel under a plugin's Seatbelt profile.
    // `PluginSandboxExecTests` runs it; nothing ships it.
    .executableTarget(
      name: "flash-sandbox-probe",
      path: "Sources/flash-sandbox-probe",
      swiftSettings: strictSwiftSettings
    ),
    .target(
      name: "FlashCore",
      path: "Sources/FlashCore",
      swiftSettings: strictSwiftSettings + optimizedInDebug + checkedConcurrency
    ),
    .target(
      name: "FlashProviders",
      dependencies: ["FlashCore"],
      path: "Sources/FlashProviders",
      swiftSettings: strictSwiftSettings + optimizedInDebug + checkedConcurrency
    ),
    .target(
      name: "FlashIntegrationTestSupport",
      dependencies: ["FlashCore", "FlashProviders"],
      path: "Sources/FlashIntegrationTestSupport",
      swiftSettings: strictSwiftSettings
    ),
    .target(
      name: "FlashBrowserTestSupport",
      dependencies: ["FlashCore", "FlashProviders", "FlashIntegrationTestSupport"],
      path: "Sources/FlashBrowserTestSupport",
      swiftSettings: strictSwiftSettings
    ),
    .testTarget(
      name: "TerminalTests", dependencies: ["FlashTerminal", "CFlashTerminal"],
      swiftSettings: strictSwiftSettings),
    // Image constructor that registers FlashTests' suite-wide observers.
    .target(name: "FlashTestsBootstrap", path: "Tests/FlashTestsBootstrap"),
    .testTarget(
      name: "FlashTests",
      dependencies: [
        "flash", "FlashCore", "FlashProviders", "FlashTerminal",
        "FlashIntegrationTestSupport", "FlashBrowserTestSupport", "FlashTestsBootstrap",
      ],
      path: "Tests/FlashTests",
      swiftSettings: strictSwiftSettings
    ),
  ],
  swiftLanguageVersions: [.v5]
)
